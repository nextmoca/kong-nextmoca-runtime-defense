local Common = require("kong.plugins.nextmoca-runtime-defense.adapters.common")

local Adapter = {
  name = "openai_responses",
  OMITTED_CONTEXT_MARKER = "[Next Moca omitted nonessential context for this request.]",
}

-- Tool-call structures and reasoning items are delivered unchanged.
local preserved_item_types = {
  function_call = true,
  custom_tool_call = true,
  reasoning = true,
}

-- Tool outputs whose `output` is a string or an array of input_text parts.
local tool_output_item_types = {
  function_call_output = true,
  custom_tool_call_output = true,
}

-- Text parts inside message content and tool output arrays.
local text_part_types = {
  input_text = true,
  output_text = true,
}

-- user and assistant text are records; system and developer messages are
-- delivered unchanged. Any other role is reported unsupported.
local message_roles = {
  user = true,
  assistant = true,
  system = true,
  developer = true,
}

local function unsupported(reason)
  return { supported = false, reason = reason, adapter = Adapter }, nil
end

-- Returns the text entries of a string or a part array stored at
-- body.input[index][field]. Non-text parts are left unchanged.
local function text_entries(index, field, value, invalid_reason)
  if type(value) == "string" then
    return {
      {
        id = "input-" .. index,
        source = "openai.input[" .. index .. "]",
        path = { "input", index, field },
        text = value,
      },
    }, nil
  end
  if Common.is_null(value) then
    return {}, nil
  end
  if not Common.is_array(value) then
    return nil, invalid_reason
  end

  local entries = {}
  for part_index, part in ipairs(value) do
    if type(part) ~= "table" or Common.is_null(part) then
      return nil, "invalid_content_part"
    end
    if text_part_types[part.type] and type(part.text) == "string" then
      entries[#entries + 1] = {
        id = "input-" .. index .. "-part-" .. part_index,
        source = "openai.input[" .. index .. "]." .. field .. "[" .. part_index .. "]",
        path = { "input", index, field, part_index, "text" },
        text = part.text,
      }
    end
  end
  return entries, nil
end

-- Classifies one input item and returns its text entries.
local function inspect_item(index, item)
  if type(item) ~= "table" or Common.is_null(item) then
    return nil, nil, "invalid_input_item"
  end
  if tool_output_item_types[item.type] then
    local entries, entries_err = text_entries(index, "output", item.output, "function_output_not_supported")
    if not entries then
      return "unsupported", nil, entries_err
    end
    return "tool_output", entries, nil
  end
  if preserved_item_types[item.type] then
    return "preserve", {}, nil
  end
  if item.type ~= nil and item.type ~= "message" then
    return "unsupported", nil, "unsupported_input_item_type"
  end
  if type(item.role) ~= "string" then
    return "unsupported", nil, "message_role_not_string"
  end
  if not message_roles[item.role] then
    return "unsupported", nil, "unsupported_message_role"
  end
  local entries, entries_err = text_entries(index, "content", item.content, "message_content_not_supported")
  if not entries then
    return "unsupported", nil, entries_err
  end
  return "message", entries, nil
end

local function record_for(entry, item_type, role)
  if item_type == "tool_output" then
    return {
      id = entry.id,
      kind = "tool_result",
      source = entry.source,
      source_kind = "tool",
      text = entry.text,
      path = entry.path,
    }
  end
  return {
    id = entry.id,
    kind = role == "assistant" and "llm_response" or "user_input",
    source = entry.source,
    source_kind = role == "assistant" and "unknown" or "user",
    text = entry.text,
    path = entry.path,
  }
end

function Adapter.parse(raw)
  local body, decode_err = Common.decode_object(raw)
  if not body then
    return nil, decode_err
  end
  if Common.is_null(body.input) then
    return unsupported("input_not_supported")
  end
  local instructions = {}
  if type(body.instructions) == "string" then
    Common.add_instruction(instructions, "system", "openai_responses", { "instructions" }, body.instructions)
  end
  Common.add_tool_descriptions(instructions, body, "openai_responses")
  if type(body.input) == "string" then
    if not Common.has_text(body.input) then
      return unsupported("task_not_found")
    end
    return {
      supported = true,
      adapter = Adapter,
      body = body,
      task_prompt = body.input,
      task_index = nil,
      records = {},
      instructions = instructions,
    }, nil
  end
  if type(body.input) ~= "table" then
    return unsupported("input_not_supported")
  end

  local item_types = {}
  local item_entries = {}
  local task_index
  local task_prompt
  for index, item in ipairs(body.input) do
    local item_type, entries, item_err = inspect_item(index, item)
    if item_type == nil then
      return nil, item_err
    end
    if item_type == "unsupported" then
      return unsupported(item_err)
    end
    item_types[index] = item_type
    item_entries[index] = entries
    if item_type == "message" and item.role == "user" then
      local fragments = {}
      for _, entry in ipairs(entries) do
        fragments[#fragments + 1] = entry.text
      end
      local text = Common.join_text(fragments)
      if Common.has_text(text) then
        task_index = index
        task_prompt = text
      end
    end
  end
  if not task_index then
    return unsupported("task_not_found")
  end

  -- Every user, assistant and tool output text other than the task becomes a
  -- candidate record, including function_call_output items after the task.
  -- System and developer messages are sent as instruction records.
  local records = {}
  for index, item in ipairs(body.input) do
    local item_type = item_types[index]
    if item_type == "message" and (item.role == "system" or item.role == "developer") then
      for _, entry in ipairs(item_entries[index]) do
        Common.add_instruction(instructions, item.role, "openai_responses", entry.path, entry.text)
      end
    end
    local eligible = item_type == "tool_output"
      or (item_type == "message" and index ~= task_index and (item.role == "user" or item.role == "assistant"))
    if eligible then
      for _, entry in ipairs(item_entries[index]) do
        records[#records + 1] = record_for(entry, item_type, item.role)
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

function Adapter.rewrite_selected(parsed, excerpts)
  if not parsed.supported then
    return nil, "unsupported_request"
  end
  if type(excerpts) ~= "table" then
    return nil, "invalid_excerpts"
  end
  if type(parsed.body.input) == "string" then
    return nil, "no_candidate_records"
  end
  return Common.rewrite_records(parsed, excerpts, Adapter.OMITTED_CONTEXT_MARKER)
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
