local cjson_safe = require("cjson.safe")

-- A private instance, so these settings do not change Kong's shared module.
-- Decoded arrays keep an array marker, so an empty array in the request body
-- is re-encoded as [] rather than {}. Numbers keep 16 significant digits and
-- forward slashes are not escaped when a body is re-encoded.
local cjson = cjson_safe.new and cjson_safe.new() or cjson_safe
if cjson.decode_array_with_array_mt then
  cjson.decode_array_with_array_mt(true)
end
if cjson.encode_number_precision then
  cjson.encode_number_precision(16)
end
if cjson.encode_escape_forward_slash then
  cjson.encode_escape_forward_slash(false)
end

local Common = {}

function Common.trim(value)
  if type(value) ~= "string" then
    return nil
  end
  return value:match("^%s*(.-)%s*$")
end

function Common.has_text(value)
  local trimmed = Common.trim(value)
  return trimmed ~= nil and trimmed ~= ""
end

-- JSON null decodes to cjson.null rather than nil.
function Common.is_null(value)
  return value == nil or value == cjson.null
end

-- True for a decoded JSON array. Decoded arrays carry cjson's array marker,
-- which tells an empty `[]` apart from an empty `{}`.
function Common.is_array(value)
  if type(value) ~= "table" or value == cjson.null then
    return false
  end
  if next(value) == nil and cjson.array_mt then
    return getmetatable(value) == cjson.array_mt
  end
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then
      return false
    end
    count = count + 1
  end
  return count == #value
end

-- The replacement text for a record: the hosted excerpt when one was
-- returned, otherwise the omission marker.
function Common.replacement(excerpts, record, marker)
  local excerpt = excerpts[record.id]
  if Common.has_text(excerpt) then
    return excerpt
  end
  return marker
end

function Common.decode_object(raw)
  if type(raw) ~= "string" then
    return nil, "request_body_not_string"
  end

  local body, decode_err = cjson.decode(raw)
  if not body then
    return nil, "invalid_json: " .. tostring(decode_err)
  end
  if type(body) ~= "table" then
    return nil, "request_body_not_object"
  end
  return body, nil
end

-- Decodes text only when it is a JSON object (not an array or scalar).
function Common.decode_json_object(text)
  if type(text) ~= "string" or not text:match("^%s*{") then
    return nil
  end
  return (Common.decode_object(text))
end

function Common.deep_copy(value, seen)
  if type(value) ~= "table" then
    return value
  end

  seen = seen or {}
  if seen[value] then
    return seen[value]
  end

  local copy = setmetatable({}, getmetatable(value))
  seen[value] = copy
  for key, item in pairs(value) do
    copy[Common.deep_copy(key, seen)] = Common.deep_copy(item, seen)
  end
  return copy
end

-- Writes value at the key path inside body. Every intermediate table must
-- already exist; records only carry paths that parse() found in the body.
function Common.set_path(body, path, value)
  local target = body
  for index = 1, #path - 1 do
    target = target[path[index]]
  end
  target[path[#path]] = value
end

function Common.join_text(fragments)
  local texts = {}
  for _, fragment in ipairs(fragments) do
    if Common.has_text(fragment) then
      texts[#texts + 1] = fragment
    end
  end
  return table.concat(texts, "\n")
end

-- Copies the body and writes each record's replacement into the field the
-- record came from. A record whose replacement equals its original text is
-- left untouched. `write` overrides the default path write for adapters whose
-- record text is derived from a structured field.
function Common.rewrite_records(parsed, excerpts, marker, write)
  local rewritten = Common.deep_copy(parsed.body)
  for _, record in ipairs(parsed.records) do
    local replacement = Common.replacement(excerpts, record, marker)
    if replacement ~= record.text then
      if write then
        write(rewritten, record, replacement)
      else
        Common.set_path(rewritten, record.path, replacement)
      end
    end
  end
  return Common.encode(rewritten)
end

function Common.encode(body)
  local encoded, encode_err = cjson.encode(body)
  if not encoded then
    return nil, "encode_failed: " .. tostring(encode_err)
  end
  return encoded, nil
end

return Common
