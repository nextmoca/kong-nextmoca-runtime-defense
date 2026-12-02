local Common = require("kong.plugins.nextmoca-runtime-defense.adapters.common")

local Adapter = {
  name = "gemini_generate_content",
  OMITTED_CONTEXT_MARKER = "[Next Moca omitted nonessential context for this request.]",
}

local record_kinds = {
  user = "user_input",
  model = "llm_response",
  ["function"] = "tool_result",
}

local source_kinds = {
  user = "user",
  model = "unknown",
  ["function"] = "tool",
}

-- The Part `data` fields; a part carries exactly one of them.
local part_data_fields = {
  "text",
  "inlineData",
  "functionCall",
  "functionResponse",
  "fileData",
  "executableCode",
  "codeExecutionResult",
}

local function unsupported(reason)
  return { supported = false, reason = reason, adapter = Adapter }, nil
end

local function part_source(content_index, part_index)
  return "gemini.contents[" .. content_index .. "].parts[" .. part_index .. "]"
end

-- The model reads a functionResponse as its `response` object. When that
-- object's only field is a string `output`, the record is just that string;
-- otherwise the record is the JSON encoding of the whole object, so sibling
-- fields such as `error` are screened too.
local function function_response_record(content_index, part_index, function_response)
  local response = function_response.response
  if type(response) ~= "table" or Common.is_null(response) or Common.is_array(response) then
    return nil, "function_response_not_supported"
  end

  local record = {
    id = "content-" .. content_index .. "-part-" .. part_index,
    kind = "tool_result",
    source_kind = "tool",
  }
  local only_output = type(response.output) == "string" and next(response, next(response)) == nil
  if only_output then
    record.source = part_source(content_index, part_index) .. ".functionResponse.response.output"
    record.text = response.output
    record.path = { "contents", content_index, "parts", part_index, "functionResponse", "response", "output" }
    return record, nil
  end

  local encoded, encode_err = Common.encode(response)
  if not encoded then
    return nil, encode_err
  end
  record.source = part_source(content_index, part_index) .. ".functionResponse.response"
  record.text = encoded
  record.path = { "contents", content_index, "parts", part_index, "functionResponse" }
  record.whole_response = true
  return record, nil
end

-- Text parts, functionResponse parts and codeExecutionResult output become
-- records. Thought parts, functionCall, executableCode, inlineData, fileData
-- and other parts are left unchanged.
local function records_for_content(content_index, content)
  if type(content) ~= "table" or Common.is_null(content) or not record_kinds[content.role] then
    return nil, nil, "invalid_content_shape"
  end
  if type(content.parts) ~= "table" or Common.is_null(content.parts) then
    return nil, nil, "content_parts_not_supported"
  end

  local records = {}
  local task_fragments = {}
  for part_index, part in ipairs(content.parts) do
    if type(part) ~= "table" or Common.is_null(part) then
      return nil, nil, "invalid_content_part"
    end
    local data_fields = 0
    for _, field in ipairs(part_data_fields) do
      if not Common.is_null(part[field]) then
        data_fields = data_fields + 1
      end
    end
    if data_fields > 1 then
      return nil, nil, "invalid_content_part"
    end
    if type(part.text) == "string" and part.thought ~= true then
      records[#records + 1] = {
        id = "content-" .. content_index .. "-part-" .. part_index,
        kind = record_kinds[content.role],
        source = part_source(content_index, part_index),
        source_kind = source_kinds[content.role],
        text = part.text,
        path = { "contents", content_index, "parts", part_index, "text" },
        authored = true,
      }
      task_fragments[#task_fragments + 1] = part.text
    elseif not Common.is_null(part.functionResponse) then
      if type(part.functionResponse) ~= "table" then
        return nil, nil, "function_response_not_supported"
      end
      local record, record_err = function_response_record(content_index, part_index, part.functionResponse)
      if record_err then
        return nil, nil, record_err
      end
      records[#records + 1] = record
    elseif not Common.is_null(part.codeExecutionResult) then
      local result = part.codeExecutionResult
      if type(result) ~= "table" or Common.is_array(result)
        or not (Common.is_null(result.output) or type(result.output) == "string") then
        return nil, nil, "code_execution_result_not_supported"
      end
      if type(result.output) == "string" then
        records[#records + 1] = {
          id = "content-" .. content_index .. "-part-" .. part_index,
          kind = "tool_result",
          source = part_source(content_index, part_index) .. ".codeExecutionResult.output",
          source_kind = "tool",
          text = result.output,
          path = { "contents", content_index, "parts", part_index, "codeExecutionResult", "output" },
        }
      end
    end
  end
  return records, Common.join_text(task_fragments), nil
end

function Adapter.parse(raw)
  local body, decode_err = Common.decode_object(raw)
  if not body then
    return nil, decode_err
  end
  if type(body.contents) ~= "table" or Common.is_null(body.contents) then
    return unsupported("contents_not_supported")
  end

  local content_records = {}
  local task_index
  local task_prompt
  for content_index, content in ipairs(body.contents) do
    local records, content_text, content_err = records_for_content(content_index, content)
    if content_err then
      return unsupported(content_err)
    end
    content_records[content_index] = records
    -- A user turn that only carries functionResponse parts is not the task.
    if content.role == "user" and Common.has_text(content_text) then
      task_index = content_index
      task_prompt = content_text
    end
  end
  if not task_index then
    return unsupported("task_not_found")
  end

  local instructions = {}
  for _, key in ipairs({ "systemInstruction", "system_instruction" }) do
    if body[key] ~= nil then
      Common.add_system_text(instructions, "system", "gemini", { key }, body[key])
    end
  end
  Common.add_tool_descriptions(instructions, body, "gemini")
  -- Every text other than the task becomes a candidate record, including
  -- function responses that follow the task.
  local records = {}
  for content_index = 1, #content_records do
    for _, record in ipairs(content_records[content_index]) do
      if not (content_index == task_index and record.authored) then
        records[#records + 1] = record
      end
    end
  end

  return {
    supported = true,
    adapter = Adapter,
    body = body,
    task_prompt = task_prompt,
    task_index = task_index,
    records = records,
    instructions = instructions,
  }, nil
end

function Adapter.candidate_count(parsed)
  return #parsed.records
end

-- A whole-response record takes the replacement as the new `response` when
-- it is a JSON object, and otherwise wraps it as `{"output": replacement}`.
local function write_record(rewritten, record, replacement)
  if not record.whole_response then
    Common.set_path(rewritten, record.path, replacement)
    return
  end
  local function_response = rewritten
  for _, key in ipairs(record.path) do
    function_response = function_response[key]
  end
  function_response.response = Common.decode_json_object(replacement) or { output = replacement }
end

function Adapter.rewrite_selected(parsed, excerpts)
  if not parsed.supported then
    return nil, "unsupported_request"
  end
  if type(excerpts) ~= "table" then
    return nil, "invalid_excerpts"
  end
  return Common.rewrite_records(parsed, excerpts, Adapter.OMITTED_CONTEXT_MARKER, write_record)
end

function Adapter.rewrite_single_candidate(parsed, rendered_context)
  if not parsed.supported then
    return nil, "unsupported_request"
  end
  if #parsed.records ~= 1 then
    return nil, "sanitized_fallback_requires_record_mapping"
  end
  if not Common.has_text(rendered_context) then
    return nil, "empty_sanitized_fallback"
  end
  return Adapter.rewrite_selected(parsed, {
    [parsed.records[1].id] = rendered_context,
  })
end

return Adapter
