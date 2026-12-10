local sketchybar_root = assert(arg[1]) .. "/home/.config/sketchybar"
local app_icons_path = sketchybar_root .. "/helpers/app_icons.lua"

local user_font_path = "/Users/tester/Library/Fonts/sketchybar-app-font.ttf"
local system_font_path = "/Library/Fonts/sketchybar-app-font.ttf"

local function expect(condition, message)
  if not condition then error(message, 2) end
end

local function pad4(data)
  local rem = #data % 4
  if rem == 0 then return data end
  return data .. string.rep("\0", 4 - rem)
end

local function build_meta(records, opts)
  opts = opts or {}
  local count = opts.map_count or #records
  local header = string.pack(">I4I4I4I4", opts.version or 1, 0, 0, count)
  local rec_headers = {}
  local payloads = {}
  local cursor = 16 + #records * 12
  for index, rec in ipairs(records) do
    local payload = rec.data or ""
    local offset = rec.offset or cursor
    local length = rec.length or #payload
    rec_headers[index] = string.pack(">c4I4I4", rec.tag, offset, length)
    payloads[index] = payload
    cursor = cursor + #payload
  end
  return header .. table.concat(rec_headers) .. table.concat(payloads) .. (opts.trailing or "")
end

local function build_sfnt(tables, opts)
  opts = opts or {}
  local num_tables = opts.num_tables or #tables
  local header = string.pack(">I4I2I2I2I2", opts.sfnt_version or 0x00010000, num_tables, 16, 0, 0)
  local dir_records = {}
  local table_blobs = {}
  local cursor = 12 + #tables * 16
  for index, tbl in ipairs(tables) do
    local raw = tbl.data or ""
    local offset = tbl.offset or cursor
    local length = tbl.length or #raw
    dir_records[index] = string.pack(">c4I4I4I4", tbl.tag, 0, offset, length)
    local padded = pad4(raw)
    table_blobs[index] = padded
    cursor = cursor + #padded
  end
  return header .. table.concat(dir_records) .. table.concat(table_blobs)
end

local function build_font_from_json(json_payload)
  local meta = build_meta({
    { tag = "APPM", data = json_payload },
  })
  return build_sfnt({
    { tag = "meta", data = meta },
  })
end

local function load_app_icons(opts)
  opts = opts or {}
  local files = opts.files or {}
  local env = opts.env or { HOME = "/Users/tester" }
  local opened = {}
  local unclosed = 0
  local stderr_chunks = {}

  local orig_open = io.open
  local orig_getenv = os.getenv
  local orig_stderr = io.stderr

  local fake_stderr
  fake_stderr = {
    write = function(_, ...)
      for index = 1, select("#", ...) do
        stderr_chunks[#stderr_chunks + 1] = tostring(select(index, ...))
      end
      return fake_stderr
    end,
  }

  io.open = function(path, mode)
    expect(mode == "rb", "expected binary read mode rb, got " .. tostring(mode))
    opened[#opened + 1] = path
    local entry = files[path]
    if entry == nil then
      return nil, path .. ": No such file or directory", 2
    end
    if type(entry) == "table" and entry.open_error then
      return nil, entry.open_error, entry.code
    end
    unclosed = unclosed + 1
    local closed = false
    return {
      read = function(_, fmt)
        expect(fmt == "a" or fmt == "*a", "unexpected read format " .. tostring(fmt))
        if type(entry) == "table" and entry.read_error then
          return nil, entry.read_error
        end
        return entry
      end,
      close = function()
        if not closed then
          closed = true
          unclosed = unclosed - 1
        end
        return true
      end,
    }
  end

  os.getenv = function(key)
    return env[key]
  end

  io.stderr = fake_stderr

  local ok, result = pcall(dofile, app_icons_path)

  io.open = orig_open
  os.getenv = orig_getenv
  io.stderr = orig_stderr

  if not ok then
    error(result, 0)
  end
  expect(unclosed == 0, "app_icons left a font file handle open")
  return result, table.concat(stderr_chunks), opened
end

local function expect_fallback(icons, stderr, label)
  expect(type(icons) == "table", label .. ": result is not a table")
  expect(getmetatable(icons) == nil, label .. ": fallback table has a metatable")
  expect(icons.Default == ":default:", label .. ": fallback Default is wrong")
  local count = 0
  for key, value in pairs(icons) do
    count = count + 1
    expect(key == "Default" and value == ":default:", label .. ": unexpected fallback key " .. tostring(key))
  end
  expect(count == 1, label .. ": fallback table is empty")
  expect(stderr ~= "", label .. ": missing stderr warning")
  expect(stderr:sub(-1) == "\n", label .. ": stderr warning lacks trailing newline")
  local _, newlines = stderr:gsub("\n", "\n")
  expect(newlines == 1, label .. ": stderr warning is not a single line: " .. stderr)
end

local function test_exact_lookup_and_json_decoding()
  local json = table.concat({
    ' \n\t\r{',
    '  "version": 1,',
    '  "release": "3.0.42",',
    '  "extra": [true, false, null, 0, -0, -12.5e+2, 3.25E-1, {}, []],',
    '  "icons": [',
    '    [":default:", 57344, ["Default"]],',
    '    [":safari:", 57345, ["Safari", "Safari\\u0020Tech"]],',
    '    [":bilibili:", 57346, ["Bilibili", "哔哩哔哩"]],',
    '    [":escapes:", 57347, ["Quote\\"Back\\\\Slash\\/Bell\\bForm\\fLine\\nRet\\rTab\\tHex\\u0041Rocket\\uD83D\\uDE80"]],',
    '    [":utility:", 57348, null],',
    '    [":empty_apps:", 57349, []],',
    '    [":dup_late:", 57350, ["Safari", "UniqueApp"]],',
    '    [":supp_pua:", 983041, ["SuppPUA"]]',
    '  ]',
    '} \r\n\t ',
  }, "\n")

  local meta = build_meta({
    { tag = "dlng", data = "en-Latn" },
    { tag = "APPM", data = json },
  })
  local font = build_sfnt({
    { tag = "head", data = string.rep("\0", 54) },
    { tag = "meta", data = meta },
    { tag = "post", data = string.rep("\0", 32) },
  })

  local icons, stderr = load_app_icons({
    files = { [user_font_path] = font },
  })
  expect(stderr == "", "unexpected stderr: " .. stderr)
  expect(getmetatable(icons) == nil, "table without wildcards should have no metatable")
  expect(icons.Default == utf8.char(57344), "Default glyph mismatch")
  expect(icons.Safari == utf8.char(57345), "first-entry-wins failed for duplicate exact app name")
  expect(icons["Safari Tech"] == utf8.char(57345), "\\u0020 escape failed")
  expect(icons["哔哩哔哩"] == utf8.char(57346), "UTF-8 app name failed")
  expect(
    icons['Quote"Back\\Slash/Bell\bForm\fLine\nRet\rTab\tHexARocket🚀'] == utf8.char(57347),
    "JSON string escapes or surrogate pair decoding failed"
  )
  expect(icons.UniqueApp == utf8.char(57350), "UniqueApp on second duplicate entry missing")
  expect(icons.SuppPUA == utf8.char(983041), "Supplementary PUA codepoint failed")
  expect(icons.UnknownApp == nil, "unknown app should return nil")
  expect(icons[123] == nil, "numeric key without metatable should return nil")

  for key, value in pairs(icons) do
    expect(type(key) == "string" and type(value) == "string", "returned table contains non-string helper or metadata")
  end
end

local function test_wildcard_prefix_matching()
  local json = table.concat({
    '{',
    '  "version": 1,',
    '  "icons": [',
    '    [":default:", 57400, ["Default"]],',
    '    [":adobe_bridge:", 57401, ["Adobe Bridge*"]],',
    '    [":foo_short:", 57402, ["Foo*"]],',
    '    [":foo_long:", 57403, ["Foo Bar*"]],',
    '    [":foo_dup:", 57404, ["Foo*"]],',
    '    [":foo_exact:", 57405, ["Foo Bar"]],',
    '    [":bare_star:", 57406, ["*"]],',
    '    [":early_exact:", 57407, ["Baz"]],',
    '    [":late_prefix:", 57408, ["Baz*"]]',
    '  ]',
    '}',
  })

  local icons, stderr = load_app_icons({
    files = { [user_font_path] = build_font_from_json(json) },
  })
  expect(stderr == "", "unexpected stderr: " .. stderr)
  expect(getmetatable(icons) ~= nil, "expected prefix metatable")

  expect(icons["Adobe Bridge"] == utf8.char(57401), "wildcard failed on base name")
  expect(icons["Adobe Bridge 2025"] == utf8.char(57401), "wildcard failed on suffixed name")
  expect(icons["Adobe"] == nil, "wildcard matched shorter prefix")

  expect(icons["Foo"] == utf8.char(57402), "short prefix failed or second duplicate prefix overwrote first")
  expect(icons["Foo Fighter"] == utf8.char(57402), "short prefix suffix match failed")
  expect(icons["Foo Bar 2026"] == utf8.char(57403), "longest-prefix precedence failed")
  expect(icons["Foo Bar"] == utf8.char(57405), "exact match declared after prefix did not override prefix")
  expect(icons["Baz"] == utf8.char(57407), "exact match declared before prefix did not override prefix")
  expect(icons["Baz Helper"] == utf8.char(57408), "prefix after exact match failed on suffixed name")

  expect(icons["UnmappedApp"] == nil, "bare '*' was not ignored")
  expect((icons["UnmappedApp"] or icons.Default) == utf8.char(57400), "fallback expression failed")
  expect(icons[123] == nil, "numeric key lookup with metatable failed")
  expect(icons[false] == nil, "boolean key lookup with metatable failed")
  expect(icons[{}] == nil, "table key lookup with metatable failed")

  -- When bare "*" is the only wildcard, no prefix metatable should be attached.
  local bare_only_icons, bare_stderr = load_app_icons({
    files = {
      [user_font_path] = build_font_from_json(
        '{"version":1,"icons":[[":star:",57410,["*","Exact"]]]}'
      ),
    },
  })
  expect(bare_stderr == "", "unexpected stderr for bare star: " .. bare_stderr)
  expect(getmetatable(bare_only_icons) == nil, "bare '*' alone attached a metatable")
  expect(bare_only_icons.Exact == utf8.char(57410), "Exact next to bare '*' failed")
  expect(bare_only_icons.Anything == nil, "bare '*' matched Anything")
end

local function test_default_resolution()
  -- 1. Prefer "Default" appName over ":default:" ligature.
  local icons_appname, err1 = load_app_icons({
    files = {
      [user_font_path] = build_font_from_json(
        '{"version":1,"icons":[[":default:",57500,null],[":custom_default:",57501,["Default"]]]}'
      ),
    },
  })
  expect(err1 == "", "unexpected stderr: " .. err1)
  expect(icons_appname.Default == utf8.char(57501), "Default did not prefer 'Default' appName")

  -- 2. Fall back to ":default:" ligature when "Default" appName is absent.
  local icons_ligature, err2 = load_app_icons({
    files = {
      [user_font_path] = build_font_from_json(
        '{"version":1,"icons":[[":default:",57502,null],[":arc:",57503,["Arc"]]]}'
      ),
    },
  })
  expect(err2 == "", "unexpected stderr: " .. err2)
  expect(icons_ligature.Default == utf8.char(57502), "Default did not fall back to :default: ligature")
  expect(icons_ligature.Arc == utf8.char(57503), "Arc missing alongside :default: ligature")

  -- 3. Fall back to ":default:" string when neither is present.
  local icons_literal, err3 = load_app_icons({
    files = {
      [user_font_path] = build_font_from_json(
        '{"version":1,"icons":[[":arc:",57504,["Arc"]]]}'
      ),
    },
  })
  expect(err3 == "", "unexpected stderr: " .. err3)
  expect(icons_literal.Default == ":default:", "Default did not fall back to ':default:' literal")
  expect(icons_literal.Arc == utf8.char(57504), "Arc missing when Default fell back to literal")
end

local function test_font_search_precedence()
  local user_font = build_font_from_json('{"version":1,"icons":[[":arc:",57600,["Arc"]]]}')
  local system_font = build_font_from_json('{"version":1,"icons":[[":arc:",57601,["Arc"]]]}')

  -- 1. User font preferred over system font.
  local icons_user, err1, opened1 = load_app_icons({
    env = { HOME = "/Users/tester" },
    files = {
      [user_font_path] = user_font,
      [system_font_path] = system_font,
    },
  })
  expect(err1 == "", "unexpected stderr: " .. err1)
  expect(icons_user.Arc == utf8.char(57600), "user font did not win over system font")
  expect(#opened1 == 1 and opened1[1] == user_font_path, "system font was opened despite user font existing")

  -- 2. System font used when user font is absent.
  local icons_sys, err2, opened2 = load_app_icons({
    env = { HOME = "/Users/tester" },
    files = {
      [system_font_path] = system_font,
    },
  })
  expect(err2 == "", "unexpected stderr: " .. err2)
  expect(icons_sys.Arc == utf8.char(57601), "did not fall back to system font when user font absent")
  expect(#opened2 == 2 and opened2[1] == user_font_path and opened2[2] == system_font_path, "wrong open order")

  -- 3. Empty or unset HOME checks only /Library/Fonts/sketchybar-app-font.ttf.
  for _, home_val in ipairs({ "", false }) do
    local env = home_val and { HOME = home_val } or {}
    local icons_no_home, err_nh, opened_nh = load_app_icons({
      env = env,
      files = { [system_font_path] = system_font },
    })
    expect(err_nh == "", "unexpected stderr without HOME: " .. err_nh)
    expect(icons_no_home.Arc == utf8.char(57601), "system font failed without HOME")
    expect(#opened_nh == 1 and opened_nh[1] == system_font_path, "checked relative path when HOME empty/unset")
  end

  -- 4. Corrupt user font warns and returns fallback rather than silently using system font.
  local icons_corrupt_user, err_corrupt, opened_corrupt = load_app_icons({
    env = { HOME = "/Users/tester" },
    files = {
      [user_font_path] = "corrupt-font-bytes",
      [system_font_path] = system_font,
    },
  })
  expect_fallback(icons_corrupt_user, err_corrupt, "corrupt user font")
  expect(#opened_corrupt == 1, "corrupt user font fell back to system font")

  -- 5. Unreadable user font (permission denied / read error) also warns and does not fall back.
  local icons_perm, err_perm, opened_perm = load_app_icons({
    env = { HOME = "/Users/tester" },
    files = {
      [user_font_path] = { open_error = user_font_path .. ": Permission denied", code = 13 },
      [system_font_path] = system_font,
    },
  })
  expect_fallback(icons_perm, err_perm, "unreadable user font")
  expect(#opened_perm == 1, "unreadable user font fell back to system font")

  local icons_read_err, err_read, opened_read = load_app_icons({
    env = { HOME = "/Users/tester" },
    files = {
      [user_font_path] = { read_error = "Is a directory" },
      [system_font_path] = system_font,
    },
  })
  expect_fallback(icons_read_err, err_read, "directory user font")
  expect(#opened_read == 1, "read-error user font fell back to system font")
end

local function test_failure_modes()
  local valid_json = '{"version":1,"icons":[[":a:",57344,["A"]]]}'

  -- Missing font at all search paths.
  local missing_icons, missing_err = load_app_icons({ files = {} })
  expect_fallback(missing_icons, missing_err, "missing font")

  local bad_blobs = {
    { "empty file", "" },
    { "truncated SFNT header", "\0\1\0\0\0" },
    { "invalid SFNT signature", "NOT_AN_SFNT!" .. string.rep("\0", 32) },
    {
      "truncated SFNT table directory",
      string.pack(">I4I2I2I2I2", 0x00010000, 2, 16, 0, 0) .. string.rep("\0", 16),
    },
    {
      "zero tables (missing meta)",
      build_sfnt({}),
    },
    {
      "missing meta table",
      build_sfnt({ { tag = "head", data = string.rep("\0", 54) } }),
    },
    {
      "meta offset overlapping SFNT directory",
      build_sfnt({
        { tag = "meta", data = build_meta({ { tag = "APPM", data = valid_json } }), offset = 12 },
      }),
    },
    {
      "meta length exceeding file length",
      build_sfnt({
        { tag = "meta", data = build_meta({ { tag = "APPM", data = valid_json } }), length = 9999 },
      }),
    },
    {
      "truncated meta header (< 16 bytes)",
      build_sfnt({
        { tag = "meta", data = "short_meta" },
      }),
    },
    {
      "unsupported meta table version",
      build_sfnt({
        { tag = "meta", data = build_meta({ { tag = "APPM", data = valid_json } }, { version = 2 }) },
      }),
    },
    {
      "truncated meta dataMap directory",
      build_sfnt({
        { tag = "meta", data = build_meta({ { tag = "APPM", data = valid_json } }, { map_count = 50 }) },
      }),
    },
    {
      "meta table with zero dataMaps",
      build_sfnt({
        { tag = "meta", data = build_meta({}) },
      }),
    },
    {
      "meta table with non-APPM tag only",
      build_sfnt({
        { tag = "meta", data = build_meta({ { tag = "dlng", data = "en-Latn" } }) },
      }),
    },
    {
      "APPM offset overlapping meta header",
      build_sfnt({
        { tag = "meta", data = build_meta({ { tag = "APPM", data = valid_json, offset = 8 } }) },
      }),
    },
    {
      "APPM slice exceeding meta length into trailing SFNT table",
      build_sfnt({
        {
          tag = "meta",
          data = build_meta({ { tag = "APPM", data = valid_json, length = #valid_json + 16 } }),
        },
        { tag = "post", data = string.rep(" ", 64) },
      }),
    },
    { "empty JSON payload", build_font_from_json("") },
    { "whitespace-only JSON", build_font_from_json("   \n\t\r ") },
    { "invalid UTF-8 in JSON", build_font_from_json('{"version":1,"icons":[[":a:",57344,["\xFF"]]]}') },
    { "malformed JSON syntax", build_font_from_json("{bad}") },
    { "unterminated JSON string", build_font_from_json('{"version":1,"icons":[[":a:') },
    { "unescaped newline in JSON string", build_font_from_json('{"version":1,"icons":[[":a:",57344,["A\nB"]]]}') },
    { "invalid JSON escape", build_font_from_json('{"version":1,"icons":[[":a:",57344,["\\x41"]]]}') },
    { "bad \\u hex escape", build_font_from_json('{"version":1,"icons":[[":a:",57344,["\\u00GG"]]]}') },
    { "lone high surrogate in JSON string", build_font_from_json('{"version":1,"icons":[[":a:",57344,["\\uD83D"]]]}') },
    { "high surrogate + BMP in JSON string", build_font_from_json('{"version":1,"icons":[[":a:",57344,["\\uD83D\\u0041"]]]}') },
    { "lone low surrogate in JSON string", build_font_from_json('{"version":1,"icons":[[":a:",57344,["\\uDE80"]]]}') },
    { "leading zero in JSON number", build_font_from_json('{"version":01,"icons":[[":a:",57344,["A"]]]}') },
    { "trailing comma in JSON array", build_font_from_json('{"version":1,"icons":[[":a:",57344,["A"],]]}') },
    { "trailing comma in JSON object", build_font_from_json('{"version":1,"icons":[[":a:",57344,["A"]]],}') },
    { "trailing garbage after JSON", build_font_from_json(valid_json .. " trailing") },
    { "top-level JSON array", build_font_from_json("[1, 2, 3]") },
    { "top-level JSON primitive", build_font_from_json("true") },
    { "unsupported schema version 2", build_font_from_json('{"version":2,"icons":[[":a:",57344,["A"]]]}') },
    { "string schema version", build_font_from_json('{"version":"1","icons":[[":a:",57344,["A"]]]}') },
    { "empty icons array", build_font_from_json('{"version":1,"icons":[]}') },
    { "icons is object instead of array", build_font_from_json('{"version":1,"icons":{"a":1}}') },
    { "icon entry not a table", build_font_from_json('{"version":1,"icons":["bad"]}') },
    { "ligature not a string", build_font_from_json('{"version":1,"icons":[[123,57344,["A"]]]}') },
    { "appNames is number", build_font_from_json('{"version":1,"icons":[[":a:",57344,42]]}') },
    { "appNames is object", build_font_from_json('{"version":1,"icons":[[":a:",57344,{"a":"b"}]]}') },
    { "appNames element not string", build_font_from_json('{"version":1,"icons":[[":a:",57344,[123]]]}') },
    { "negative codepoint", build_font_from_json('{"version":1,"icons":[[":a:",-1,["A"]]]}') },
    { "float codepoint", build_font_from_json('{"version":1,"icons":[[":a:",57344.5,["A"]]]}') },
    { "surrogate codepoint 0xD800", build_font_from_json('{"version":1,"icons":[[":a:",55296,["A"]]]}') },
    { "surrogate codepoint 0xDFFF", build_font_from_json('{"version":1,"icons":[[":a:",57343,["A"]]]}') },
    { "out-of-range codepoint 0x110000", build_font_from_json('{"version":1,"icons":[[":a:",1114112,["A"]]]}') },
  }

  for _, case in ipairs(bad_blobs) do
    local label, blob = case[1], case[2]
    local icons, stderr = load_app_icons({
      files = { [user_font_path] = blob },
    })
    expect_fallback(icons, stderr, label)
  end
end

local function test_fallback_aliases()
  -- 1. Fallback aliases populate from by_ligature when missing from appNames,
  --    with first-entry-wins on duplicate ligatures.
  local icons, err = load_app_icons({
    files = {
      [user_font_path] = build_font_from_json(table.concat({
        '{',
        '  "version": 1,',
        '  "icons": [',
        '    [":default:", 57700, ["Default"]],',
        '    [":obsstudio:", 57701, ["OBS"]],',
        '    [":obsstudio:", 57799, ["OBS Late"]],',
        '    [":netease_music:", 57702, ["网易云音乐", "NetEase Music"]],',
        '    [":keynote:", 57703, ["Keynote"]]',
        '  ]',
        '}',
      })),
    },
  })
  expect(err == "", "unexpected stderr: " .. err)
  expect(icons["OBS"] == utf8.char(57701), "OBS exact name failed")
  expect(icons["OBS Studio"] == utf8.char(57701), "OBS Studio alias did not resolve to first :obsstudio:")
  expect(icons["NeteaseMusic"] == utf8.char(57702), "NeteaseMusic alias did not resolve to :netease_music:")
  expect(icons["Keynote Creator Studio"] == utf8.char(57703), "Keynote Creator Studio alias did not resolve to :keynote:")

  -- 2. Explicit exact appName or wildcard prefix in the font takes precedence
  --    over fallback_aliases, and absent target ligatures stay nil.
  local override_icons, override_err = load_app_icons({
    files = {
      [user_font_path] = build_font_from_json(table.concat({
        '{',
        '  "version": 1,',
        '  "icons": [',
        '    [":default:", 57710, ["Default"]],',
        '    [":obsstudio:", 57711, ["OBS"]],',
        '    [":obs_studio_exact:", 57712, ["OBS Studio"]],',
        '    [":keynote:", 57713, ["Keynote"]],',
        '    [":keynote_wild:", 57714, ["Keynote*"]]',
        '  ]',
        '}',
      })),
    },
  })
  expect(override_err == "", "unexpected stderr: " .. override_err)
  expect(override_icons["OBS Studio"] == utf8.char(57712), "fallback alias overwrote explicit appName")
  expect(override_icons["Keynote Creator Studio"] == utf8.char(57714), "fallback alias overwrote wildcard match")
  expect(override_icons["NeteaseMusic"] == nil, "missing :netease_music: ligature populated an alias")
end

test_exact_lookup_and_json_decoding()
test_wildcard_prefix_matching()
test_default_resolution()
test_fallback_aliases()
test_font_search_precedence()
test_failure_modes()
print("SketchyBar app_icons fixtures passed.")
