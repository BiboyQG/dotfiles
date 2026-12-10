local json_null = function() end

local simple_escapes = {
  [0x22] = '"',
  [0x5C] = "\\",
  [0x2F] = "/",
  [0x62] = "\b",
  [0x66] = "\f",
  [0x6E] = "\n",
  [0x72] = "\r",
  [0x74] = "\t",
}

local valid_sfnt_versions = {
  [0x00010000] = true,
  [0x4F54544F] = true,
  [0x74727565] = true,
  [0x74797031] = true,
}

local function skip_ws(text, pos)
  local _, last = text:find("^[ \t\n\r]*", pos)
  return last + 1
end

local function parse_string(text, pos)
  local cursor = pos + 1
  local parts
  while true do
    local match = text:find('["\\\0-\31]', cursor)
    if not match then
      return nil, "unterminated JSON string"
    end
    local byte = text:byte(match)
    if byte == 0x22 then
      if not parts then
        return text:sub(cursor, match - 1), match + 1
      end
      if match > cursor then
        parts[#parts + 1] = text:sub(cursor, match - 1)
      end
      return table.concat(parts), match + 1
    end
    if byte < 0x20 then
      return nil, "unescaped control character in JSON string"
    end
    if not parts then parts = {} end
    if match > cursor then
      parts[#parts + 1] = text:sub(cursor, match - 1)
    end
    local esc = text:byte(match + 1)
    local mapped = esc and simple_escapes[esc]
    if mapped then
      parts[#parts + 1] = mapped
      cursor = match + 2
    elseif esc == 0x75 then
      local hex = text:sub(match + 2, match + 5)
      if not hex:find("^%x%x%x%x$") then
        return nil, "invalid \\u escape in JSON string"
      end
      local code = tonumber(hex, 16)
      if code >= 0xDC00 and code <= 0xDFFF then
        return nil, "unpaired low surrogate in JSON string"
      end
      if code >= 0xD800 and code <= 0xDBFF then
        if text:sub(match + 6, match + 7) ~= "\\u" then
          return nil, "unpaired high surrogate in JSON string"
        end
        local low_hex = text:sub(match + 8, match + 11)
        if not low_hex:find("^%x%x%x%x$") then
          return nil, "invalid surrogate \\u escape in JSON string"
        end
        local low = tonumber(low_hex, 16)
        if low < 0xDC00 or low > 0xDFFF then
          return nil, "unpaired high surrogate in JSON string"
        end
        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
        parts[#parts + 1] = utf8.char(code)
        cursor = match + 12
      else
        parts[#parts + 1] = utf8.char(code)
        cursor = match + 6
      end
    else
      return nil, "invalid escape sequence in JSON string"
    end
  end
end

local function parse_number(text, pos)
  local cursor = pos
  if text:byte(cursor) == 0x2D then
    cursor = cursor + 1
  end
  local first = text:byte(cursor)
  if first == 0x30 then
    cursor = cursor + 1
    local next_byte = text:byte(cursor)
    if next_byte and next_byte >= 0x30 and next_byte <= 0x39 then
      return nil, "leading zero in JSON number"
    end
  elseif first and first >= 0x31 and first <= 0x39 then
    local _, last = text:find("^[0-9]+", cursor)
    cursor = last + 1
  else
    return nil, "invalid JSON number"
  end

  if text:byte(cursor) == 0x2E then
    local _, last = text:find("^[0-9]+", cursor + 1)
    if not last then
      return nil, "missing fraction digits in JSON number"
    end
    cursor = last + 1
  end

  local exp = text:byte(cursor)
  if exp == 0x65 or exp == 0x45 then
    cursor = cursor + 1
    local sign = text:byte(cursor)
    if sign == 0x2B or sign == 0x2D then
      cursor = cursor + 1
    end
    local _, last = text:find("^[0-9]+", cursor)
    if not last then
      return nil, "missing exponent digits in JSON number"
    end
    cursor = last + 1
  end

  local value = tonumber(text:sub(pos, cursor - 1))
  if not value or value == math.huge or value == -math.huge then
    return nil, "JSON number out of range"
  end
  return value, cursor
end

local parse_value

local function parse_array(text, pos, depth)
  if depth > 64 then return nil, "JSON nesting too deep" end
  local cursor = skip_ws(text, pos + 1)
  local result = {}
  if text:byte(cursor) == 0x5D then
    return result, cursor + 1
  end
  local index = 1
  while true do
    local value, next_pos = parse_value(text, cursor, depth + 1)
    if value == nil then return nil, next_pos end
    result[index] = value
    index = index + 1
    cursor = skip_ws(text, next_pos)
    local sep = text:byte(cursor)
    if sep == 0x5D then
      return result, cursor + 1
    end
    if sep ~= 0x2C then
      return nil, "expected ',' or ']' in JSON array"
    end
    cursor = skip_ws(text, cursor + 1)
  end
end

local function parse_object(text, pos, depth)
  if depth > 64 then return nil, "JSON nesting too deep" end
  local cursor = skip_ws(text, pos + 1)
  local result = {}
  if text:byte(cursor) == 0x7D then
    return result, cursor + 1
  end
  while true do
    if text:byte(cursor) ~= 0x22 then
      return nil, "expected string key in JSON object"
    end
    local key, after_key = parse_string(text, cursor)
    if key == nil then return nil, after_key end
    cursor = skip_ws(text, after_key)
    if text:byte(cursor) ~= 0x3A then
      return nil, "expected ':' in JSON object"
    end
    cursor = skip_ws(text, cursor + 1)
    local value, next_pos = parse_value(text, cursor, depth + 1)
    if value == nil then return nil, next_pos end
    result[key] = value
    cursor = skip_ws(text, next_pos)
    local sep = text:byte(cursor)
    if sep == 0x7D then
      return result, cursor + 1
    end
    if sep ~= 0x2C then
      return nil, "expected ',' or '}' in JSON object"
    end
    cursor = skip_ws(text, cursor + 1)
  end
end

parse_value = function(text, pos, depth)
  local byte = text:byte(pos)
  if not byte then
    return nil, "unexpected end of JSON"
  end
  if byte == 0x22 then
    return parse_string(text, pos)
  end
  if byte == 0x7B then
    return parse_object(text, pos, depth)
  end
  if byte == 0x5B then
    return parse_array(text, pos, depth)
  end
  if byte == 0x2D or (byte >= 0x30 and byte <= 0x39) then
    return parse_number(text, pos)
  end
  if byte == 0x74 and text:sub(pos, pos + 3) == "true" then
    return true, pos + 4
  end
  if byte == 0x66 and text:sub(pos, pos + 4) == "false" then
    return false, pos + 5
  end
  if byte == 0x6E and text:sub(pos, pos + 3) == "null" then
    return json_null, pos + 4
  end
  return nil, "unexpected token in JSON"
end

local function decode_json(text)
  if not utf8.len(text) then
    return nil, "invalid UTF-8 in JSON payload"
  end
  local pos = skip_ws(text, 1)
  local value, next_pos = parse_value(text, pos, 0)
  if value == nil then return nil, next_pos end
  if skip_ws(text, next_pos) <= #text then
    return nil, "trailing garbage after JSON payload"
  end
  return value
end

local function read_font()
  local candidates = {}
  local home = os.getenv("HOME")
  if home and home ~= "" then
    candidates[#candidates + 1] = home .. "/Library/Fonts/sketchybar-app-font.ttf"
  end
  candidates[#candidates + 1] = "/Library/Fonts/sketchybar-app-font.ttf"

  local last_err
  for _, path in ipairs(candidates) do
    local handle, open_err, open_code = io.open(path, "rb")
    if handle then
      local data, read_err = handle:read("a")
      handle:close()
      if not data then
        return nil, string.format("failed to read %s: %s", path, read_err or "read error")
      end
      return data
    end
    local missing = open_code == 2
      or (open_code == nil and (open_err == nil or open_err:find("No such file", 1, true) ~= nil))
    if not missing then
      return nil, string.format("failed to open %s: %s", path, open_err or "open error")
    end
    last_err = open_err or ("missing " .. path)
  end
  return nil, "font not found (" .. (last_err or "no search paths") .. ")"
end

local function extract_appm(data)
  local file_len = #data
  if file_len < 12 then
    return nil, "truncated SFNT header"
  end
  local sfnt_version, num_tables = string.unpack(">I4I2", data, 1)
  if not valid_sfnt_versions[sfnt_version] then
    return nil, "invalid SFNT signature"
  end
  local dir_end = 12 + num_tables * 16
  if dir_end > file_len then
    return nil, "truncated SFNT table directory"
  end

  local meta_offset, meta_length
  for index = 0, num_tables - 1 do
    local tag, _, offset, length = string.unpack(">c4I4I4I4", data, 13 + index * 16)
    if tag == "meta" then
      meta_offset, meta_length = offset, length
      break
    end
  end
  if not meta_offset then
    return nil, "missing meta table"
  end
  if meta_offset < dir_end or meta_offset + meta_length > file_len then
    return nil, "meta table out of bounds"
  end
  if meta_length < 16 then
    return nil, "truncated meta table header"
  end

  local meta_version, _, _, map_count = string.unpack(">I4I4I4I4", data, meta_offset + 1)
  if meta_version ~= 1 then
    return nil, "unsupported meta table version"
  end
  local records_end = 16 + map_count * 12
  if records_end > meta_length or meta_offset + records_end > file_len then
    return nil, "truncated meta data map directory"
  end

  for index = 0, map_count - 1 do
    local rec_pos = meta_offset + 16 + index * 12 + 1
    local tag, data_offset, data_length = string.unpack(">c4I4I4", data, rec_pos)
    if tag == "APPM" then
      if data_offset < records_end
        or data_offset + data_length > meta_length
        or meta_offset + data_offset + data_length > file_len then
        return nil, "APPM data map out of bounds"
      end
      local start_pos = meta_offset + data_offset + 1
      local end_pos = meta_offset + data_offset + data_length
      return data:sub(start_pos, end_pos)
    end
  end
  return nil, "missing APPM data map"
end

local function valid_scalar(codepoint)
  return math.type(codepoint) == "integer"
    and codepoint >= 0
    and codepoint <= 0x10FFFF
    and (codepoint < 0xD800 or codepoint > 0xDFFF)
end

local fallback_aliases = {
  ["Keynote Creator Studio"] = ":keynote:",
  ["NeteaseMusic"] = ":netease_music:",
  ["OBS Studio"] = ":obsstudio:",
}

local function build_lookup(payload)
  if type(payload) ~= "table" or payload.version ~= 1 or type(payload.icons) ~= "table" then
    return nil, "unsupported APPM schema"
  end
  if #payload.icons == 0 then
    return nil, "no icons in APPM payload"
  end

  local icons = {}
  local by_ligature = {}
  local prefixes = {}
  local seen_prefixes = {}

  for _, entry in ipairs(payload.icons) do
    if type(entry) ~= "table" then
      return nil, "invalid icon entry in APPM payload"
    end
    local ligature = entry[1]
    local codepoint = entry[2]
    local app_names = entry[3]
    if type(ligature) ~= "string" or not valid_scalar(codepoint) then
      return nil, "invalid icon entry in APPM payload"
    end
    local glyph = utf8.char(codepoint)
    if by_ligature[ligature] == nil then
      by_ligature[ligature] = glyph
    end
    if app_names ~= nil and app_names ~= json_null then
      if type(app_names) ~= "table" or (next(app_names) ~= nil and app_names[1] == nil) then
        return nil, "invalid appNames in APPM payload"
      end
      for _, name in ipairs(app_names) do
        if type(name) ~= "string" then
          return nil, "invalid app name in APPM payload"
        end
        if name:sub(-1) == "*" then
          local prefix = name:sub(1, -2)
          if prefix ~= "" and not seen_prefixes[prefix] then
            seen_prefixes[prefix] = true
            prefixes[#prefixes + 1] = {
              prefix = prefix,
              glyph = glyph,
              order = #prefixes + 1,
            }
          end
        elseif icons[name] == nil then
          icons[name] = glyph
        end
      end
    end
  end

  if icons.Default == nil then
    icons.Default = by_ligature[":default:"] or ":default:"
  end

  if #prefixes > 0 then
    table.sort(prefixes, function(a, b)
      if #a.prefix ~= #b.prefix then return #a.prefix > #b.prefix end
      return a.order < b.order
    end)
    setmetatable(icons, {
      __index = function(_, key)
        if type(key) ~= "string" then return nil end
        for _, entry in ipairs(prefixes) do
          if key:sub(1, #entry.prefix) == entry.prefix then
            return entry.glyph
          end
        end
        return nil
      end,
    })
  end

  for alias, target in pairs(fallback_aliases) do
    if icons[alias] == nil and by_ligature[target] ~= nil then
      icons[alias] = by_ligature[target]
    end
  end

  return icons
end

local function warn_fallback(reason)
  local clean = tostring(reason):gsub("[\r\n]+", " ")
  io.stderr:write("sketchybar app_icons: " .. clean .. "\n")
  return { Default = ":default:" }
end

local font_data, font_err = read_font()
if not font_data then
  return warn_fallback(font_err)
end

local appm_json, appm_err = extract_appm(font_data)
if not appm_json then
  return warn_fallback(appm_err)
end

local payload, json_err = decode_json(appm_json)
if payload == nil then
  return warn_fallback(json_err)
end

local icons, build_err = build_lookup(payload)
if not icons then
  return warn_fallback(build_err)
end

return icons
