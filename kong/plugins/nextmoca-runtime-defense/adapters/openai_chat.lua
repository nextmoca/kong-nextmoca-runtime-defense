local Common = require("kong.plugins.nextmoca-runtime-defense.adapters.common")

local Adapter = {
  name = "openai_chat",
  OMITTED_CONTEXT_MARKER = "[Next Moca omitted nonessential context for this request.]",
}

-- System and developer messages are sent as instruction records instead.
local source_kinds = {
  user = "user",
  assistant = "unknown",
  tool = "tool",
  ["function"] = "tool",
}

local record_kinds = {
  user = "user_input",
  assistant = "llm_response",
  tool = "tool_result",
  ["function"] = "tool_result",
}

local instruction_roles = {
  system = true,
  developer = true,
}

local function unsupported(reason)
  return { supported = false, reason = reason, adapter = Adapter }, nil
end

-- Returns the text entries of one message: the string content itself, or each
-- `text` part of a content-part array. Null or absent content (an assistant
-- turn that only carries tool_calls) and non-text parts yield no entries and
-- are left unchanged.
local function text_entries(index, message)
  local content = message.content
  if type(content) == "string" then
    return {
      {
        id = "message-" .. index,
        source = "openai.messages[" .. index .. "]",
        path = { "messages", index, "content" },
        text = content,
      },
    }, nil
  end
  if Common.is_null(content) then
    return {}, nil
  end
  if not Common.is_array(content) then
    return nil, "message_content_not_supported"
  end

  local entries = {}
  for part_index, part in ipairs(content) do
    if type(part) ~= "table" or Common.is_null(part) then
      return nil, "invalid_content_part"
    end
    if part.type == "text" and type(part.text) == "string" then
      entries[#entries + 1] = {
        id = "message-" .. index .. "-part-" .. part_index,
        source = "openai.messages[" .. index .. "].content[" .. part_index .. "]",
        path = { "messages", index, "content", part_index, "text" },
        text = part.text,
      }
    end
  end
  return entries, nil
end

function Adapter.parse(raw)
  local body, decode_err = Common.decode_object(raw)
  if not body then
    return nil, decode_err
  end
  if type(body.messages) ~= "table" or Common.is_null(body.messages) then
    return unsupported("messages_not_supported")
  end

  local message_entries = {}
  local task_index
  local task_prompt
  for index, message in ipairs(body.messages) do
    if type(message) ~= "table" or Common.is_null(message) or type(message.role) ~= "string" then
      return unsupported("invalid_message_shape")
    end
    if not record_kinds[message.role] and not instruction_roles[message.role] then
      return unsupported("unsupported_message_role")
    end
    local entries, entries_err = text_entries(index, message)
    if not entries then
      return unsupported(entries_err)
    end
    message_entries[index] = entries

    if message.role == "user" then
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

  -- Every user, assistant and tool text other than the task becomes a
  -- candidate record, including tool results that follow the task.
  local records = {}
  local instructions = {}
  for index, message in ipairs(body.messages) do
    local role = message.role
    if instruction_roles[role] then
      for _, entry in ipairs(message_entries[index]) do
        Common.add_instruction(instructions, role, "openai_chat", entry.path, entry.text)
      end
    end
    if index ~= task_index and record_kinds[role] then
      for _, entry in ipairs(message_entries[index]) do
        records[#records + 1] = {
          id = entry.id,
          kind = record_kinds[role],
          source = entry.source,
          source_kind = source_kinds[role],
          text = entry.text,
          path = entry.path,
        }
      end
    end
  end

  Common.add_tool_descriptions(instructions, body, "openai_chat")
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
