local Common = require("kong.plugins.nextmoca-runtime-defense.adapters.common")

local Adapter = {
  name = "anthropic_messages",
  OMITTED_CONTEXT_MARKER = "[Next Moca omitted nonessential context for this request.]",
}

local function unsupported(reason)
  return { supported = false, reason = reason, adapter = Adapter }, nil
end

local function message_kind(role)
  return role == "assistant" and "llm_response" or "user_input"
end

local function message_source_kind(role)
  return role == "assistant" and "unknown" or "user"
end

-- `authored` marks text the message author wrote (string content or a `text`
-- block). On the task message that text is the task itself, not a record.
local function text_record(id, source, path, text, role)
  return {
    id = id,
    kind = message_kind(role),
    source = source,
    source_kind = message_source_kind(role),
    text = text,
    path = path,
    authored = true,
  }
end

local function tool_record(id, source, path, text)
  return {
    id = id,
    kind = "tool_result",
    source = source,
    source_kind = "tool",
    text = text,
    path = path,
  }
end

-- tool_result content is a string or an array of content blocks. Only text
-- blocks become records; images and other blocks are left unchanged.
local function tool_result_records(records, message_index, block_index, block)
  local id = "message-" .. message_index .. "-block-" .. block_index
  local source = "anthropic.messages[" .. message_index .. "].content[" .. block_index .. "]"
  local content = block.content
  if type(content) == "string" then
    records[#records + 1] = tool_record(id, source, { "messages", message_index, "content", block_index, "content" }, content)
    return nil
  end
  if Common.is_null(content) then
    return nil
  end
  if not Common.is_array(content) then
    return "tool_result_content_not_supported"
  end
  for content_index, inner in ipairs(content) do
    if type(inner) ~= "table" or Common.is_null(inner) then
      return "invalid_content_block"
    end
    if inner.type == "text" and type(inner.text) == "string" then
      records[#records + 1] = tool_record(
        id .. "-content-" .. content_index,
        source .. ".content[" .. content_index .. "]",
        { "messages", message_index, "content", block_index, "content", content_index, "text" },
        inner.text
      )
    end
  end
  return nil
end

-- Text and tool_result blocks become records. tool_use, thinking, image,
-- document and other blocks are left unchanged.
local function analyze_blocks(blocks, message_index, role)
  local records = {}
  local task_fragments = {}
  for block_index, block in ipairs(blocks) do
    if type(block) ~= "table" or Common.is_null(block) then
      return nil, nil, "invalid_content_block"
    end
    if block.type == "text" and type(block.text) == "string" then
      records[#records + 1] = text_record(
        "message-" .. message_index .. "-block-" .. block_index,
        "anthropic.messages[" .. message_index .. "].content[" .. block_index .. "]",
        { "messages", message_index, "content", block_index, "text" },
        block.text,
        role
      )
      task_fragments[#task_fragments + 1] = block.text
    elseif block.type == "tool_result" then
      local tool_err = tool_result_records(records, message_index, block_index, block)
      if tool_err then
        return nil, nil, tool_err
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
  if type(body.messages) ~= "table" or Common.is_null(body.messages) then
    return unsupported("messages_not_supported")
  end

  local message_info = {}
  local task_index
  local task_prompt
  for message_index, message in ipairs(body.messages) do
    if type(message) ~= "table" or Common.is_null(message)
      or (message.role ~= "user" and message.role ~= "assistant") then
      return unsupported("invalid_message_shape")
    end

    local records
    local message_text
    local content = message.content
    if type(content) == "string" then
      records = {
        text_record(
          "message-" .. message_index,
          "anthropic.messages[" .. message_index .. "]",
          { "messages", message_index, "content" },
          content,
          message.role
        ),
      }
      message_text = content
    elseif Common.is_null(content) then
      records = {}
      message_text = ""
    elseif Common.is_array(content) then
      local block_err
      records, message_text, block_err = analyze_blocks(content, message_index, message.role)
      if block_err then
        return unsupported(block_err)
      end
    else
      return unsupported("message_content_not_supported")
    end

    message_info[message_index] = records
    -- A user message that only carries tool_result blocks is not the task.
    if message.role == "user" and Common.has_text(message_text) then
      task_index = message_index
      task_prompt = message_text
    end
  end
  if not task_index then
    return unsupported("task_not_found")
  end

  -- Every text other than the task becomes a candidate record, including
  -- tool results that follow the task and tool results inside the task
  -- message.
  local instructions = {}
  if body.system ~= nil then
    Common.add_system_text(instructions, "system", "anthropic_messages", { "system" }, body.system)
  end
  Common.add_tool_descriptions(instructions, body, "anthropic_messages")
  local records = {}
  for message_index = 1, #message_info do
    for _, record in ipairs(message_info[message_index]) do
      if not (message_index == task_index and record.authored) then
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

function Adapter.rewrite_selected(parsed, excerpts)
  if not parsed.supported then
    return nil, "unsupported_request"
  end
  if type(excerpts) ~= "table" then
    return nil, "invalid_excerpts"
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
