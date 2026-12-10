local colors = require("colors")
local icons = require("icons")
local settings = require("settings")
local shell = require("helpers.shell")
local layout = require("helpers.layout")

local popup_width = 250

local volume_percent = sbar.add("item", "widgets.volume1", {
  position = "right",
  updates = true,
  icon = { drawing = false },
  label = {
    string = "??%",
    padding_left = -1,
    font = { family = settings.font.numbers }
  },
})

local volume_icon = sbar.add("item", "widgets.volume2", {
  position = "right",
  padding_right = -1,
  icon = {
    string = icons.volume._100,
    width = 0,
    align = "left",
    color = colors.grey,
    font = {
      style = "Regular",
      size = 14.0,
    },
  },
  label = {
    width = 25,
    align = "left",
    font = {
      style = "Regular",
      size = 14.0,
    },
  },
})

local volume_bracket = sbar.add("bracket", "widgets.volume.bracket", {
  volume_icon.name,
  volume_percent.name
}, {
  background = { color = colors.bg1 },
  popup = { align = "center" }
})

layout.group_padding()

local volume_slider = sbar.add("slider", popup_width, {
  position = "popup." .. volume_bracket.name,
  slider = {
    highlight_color = colors.blue,
    background = {
      height = 6,
      corner_radius = 3,
      color = colors.bg2,
    },
    knob= {
      string = "􀀁",
      drawing = true,
    },
  },
  background = { color = colors.bg1, height = 2, y_offset = -20 },
  click_script = "/opt/homebrew/bin/aerospace volume set $PERCENTAGE --no-gui"
})

local current_volume
local target_volume
local in_flight_volume
local pending_echo_volume
local in_flight_started_at = 0
local in_flight_id = 0
local volume_revision = 0

local function round_volume(value)
  return math.floor(value + 0.5)
end

local function expire_stale_volume_flight()
  if in_flight_volume ~= nil and os.time() - in_flight_started_at >= 65 then
    in_flight_volume = nil
    pending_echo_volume = nil
    target_volume = nil
    in_flight_id = in_flight_id + 1
  end
end

volume_percent:subscribe("volume_change", function(env)
  local volume = tonumber(env.INFO)
  if not volume then return end
  expire_stale_volume_flight()
  if in_flight_volume ~= nil and volume == pending_echo_volume then
    pending_echo_volume = nil
  else
    pending_echo_volume = nil
    volume_revision = volume_revision + 1
    current_volume = volume
    if in_flight_volume ~= nil then
      if volume ~= in_flight_volume then
        target_volume = nil
      end
    elseif target_volume ~= nil and round_volume(target_volume) ~= volume then
      target_volume = nil
    end
  end
  local icon = icons.volume._0
  if volume > 60 then
    icon = icons.volume._100
  elseif volume > 30 then
    icon = icons.volume._66
  elseif volume > 10 then
    icon = icons.volume._33
  elseif volume > 0 then
    icon = icons.volume._10
  end

  sbar.begin_config()
  volume_icon:set({ label = icon })
  volume_percent:set({ label = string.format("%02d%%", volume) })
  volume_slider:set({ slider = { percentage = volume } })
  sbar.end_config()
end)

local device_revision = 0
local device_count = 0
local popup_open = false

local function remove_device_items()
  if device_count == 0 then return end
  sbar.remove('/^volume\\.device\\..*/')
  device_count = 0
end

local function volume_collapse_details()
  device_revision = device_revision + 1
  popup_open = false
  volume_bracket:set({ popup = { drawing = false } })
  remove_device_items()
end

-- mouse.exited.global fires on every bar exit; skip the two IPC calls (and
-- the "Regex: No match found" log line the remove produces) when nothing is
-- open.
local function volume_hide_details()
  if popup_open then volume_collapse_details() end
end

local function volume_toggle_details(env)
  if env.BUTTON == "right" then
    sbar.exec("open /System/Library/PreferencePanes/Sound.prefpane")
    return
  end

  if popup_open then
    volume_collapse_details()
    return
  end

  device_revision = device_revision + 1
  local revision = device_revision
  popup_open = true
  volume_bracket:set({ popup = { drawing = true } })

  local current
  local available
  local function render_devices()
    if revision ~= device_revision or current == nil or available == nil then return end
    local list = available
    available = nil
    local devices = {}
    for device in string.gmatch(list, "[^\r\n]+") do
      table.insert(devices, device)
    end
    if #devices == 0 then return end

    sbar.begin_config()
    for _, device in ipairs(devices) do
      local color = current == device and colors.white or colors.grey
      sbar.add("item", "volume.device." .. device_count, {
        position = "popup." .. volume_bracket.name,
        width = popup_width,
        align = "center",
        label = { string = device, color = color },
        click_script = "SwitchAudioSource -s " .. shell.quote(device) .. " && sketchybar --set '/^volume\\.device\\..*/' label.color=" .. colors.grey .. ' --set "$NAME" label.color=' .. colors.white,
      })
      device_count = device_count + 1
    end
    sbar.end_config()
  end

  sbar.exec("SwitchAudioSource -c", function(result, exit_code)
    if revision ~= device_revision or exit_code ~= 0 or type(result) ~= "string" then return end
    current = result:gsub("[\r\n]+$", "")
    render_devices()
  end)
  sbar.exec("SwitchAudioSource -a -t output", function(result, exit_code)
    if revision ~= device_revision or exit_code ~= 0 or type(result) ~= "string" then return end
    available = result
    render_devices()
  end)
end

-- A swipe fires many scroll events faster than each CLI call finishes, so
-- concurrent read-modify-writes would lose steps. volume_change (sent with
-- the forced update at startup) tracks the current level; scrolling
-- accumulates an absolute target and one command at a time applies the latest.
local function apply_target_volume()
  expire_stale_volume_flight()
  if in_flight_volume ~= nil or target_volume == nil then return end
  local volume = round_volume(target_volume)
  if volume == current_volume then return end
  in_flight_volume = volume
  in_flight_started_at = os.time()
  in_flight_id = in_flight_id + 1
  local run_id = in_flight_id
  local revision = volume_revision
  sbar.exec(
    string.format("/opt/homebrew/bin/aerospace volume set %d --no-gui", volume),
    function(_, exit_code)
      if run_id ~= in_flight_id then return end
      in_flight_volume = nil
      if exit_code ~= 0 then
        pending_echo_volume = nil
        target_volume = nil
        return
      end
      if revision == volume_revision then
        current_volume = volume
        pending_echo_volume = volume
      end
      apply_target_volume()
    end
  )
end

local function volume_scroll(env)
  local delta = tonumber(env.INFO and env.INFO.delta)
  if not delta or current_volume == nil then return end
  if not (env.INFO.modifier == "ctrl") then delta = delta * 10.0 end

  expire_stale_volume_flight()
  local base = target_volume ~= nil and target_volume or current_volume
  target_volume = math.max(0, math.min(100, base + delta))
  apply_target_volume()
end

volume_icon:subscribe("mouse.clicked", volume_toggle_details)
volume_icon:subscribe("mouse.scrolled", volume_scroll)
volume_percent:subscribe("mouse.clicked", volume_toggle_details)
volume_percent:subscribe("mouse.exited.global", volume_hide_details)
volume_percent:subscribe("mouse.scrolled", volume_scroll)
