local icons = require("icons")
local colors = require("colors")
local settings = require("settings")

local battery = sbar.add("item", "widgets.battery", {
  position = "right",
  drawing = false,
  updates = true,
  icon = {
    font = {
      style = "Regular",
      size = 19.0,
    }
  },
  label = { font = { family = settings.font.numbers } },
  update_freq = 0,
  popup = { align = "center" }
})

local remaining_time = sbar.add("item", {
  position = "popup." .. battery.name,
  icon = {
    string = "Time remaining:",
    width = 100,
    align = "left"
  },
  label = {
    string = "??:??h",
    width = 100,
    align = "right"
  },
})

local battery_bracket = sbar.add("bracket", "widgets.battery.bracket", { battery.name }, {
  drawing = false,
  background = { color = colors.bg1 }
})

local battery_padding = sbar.add("item", "widgets.battery.padding", {
  position = "right",
  drawing = false,
  width = settings.group_paddings,
})

local popup_open = false
local battery_revision = 0
local rendered = { visible = false }

-- pmset prints "NN%; <state>; ..." where the state is charging, discharging,
-- charged, finishing charge or AC attached. "AC Power" in the header only
-- says the adapter is connected, which also holds while a charge limit or
-- Optimized Battery Charging keeps the battery from charging.
local function parse_battery(batt_info)
  if type(batt_info) ~= "string" then return nil end
  local charge = batt_info:match("(%d+)%%")
  if not charge then return nil end
  local status = batt_info:match("%d+%%; ([^;]+);")
  return {
    charge = tonumber(charge),
    charging = status == "charging" or status == "finishing charge",
    remaining = batt_info:match(" (%d+:%d+) remaining"),
  }
end

local function remaining_fields(info)
  return info.charging and "Time to full:" or "Time remaining:",
    info.remaining and info.remaining .. "h" or "No estimate"
end

local function update_remaining_time(info)
  local rem_icon, rem_label = remaining_fields(info)
  if rendered.remaining_icon == rem_icon and rendered.remaining_label == rem_label then
    return
  end
  rendered.remaining_icon = rem_icon
  rendered.remaining_label = rem_label
  remaining_time:set({
    icon = { string = rem_icon },
    label = { string = rem_label },
  })
end

local function refresh_battery()
  battery_revision = battery_revision + 1
  local revision = battery_revision
  sbar.exec("pmset -g batt", function(batt_info, exit_code)
    if revision ~= battery_revision then return end
    if exit_code ~= nil and exit_code ~= 0 then return end

    local info = parse_battery(batt_info)
    if not info then
      if type(batt_info) ~= "string" or batt_info:find("Now drawing from ", 1, true) == nil then
        return
      end
      -- Desktop Macs report no battery; keep the widget out of the bar.
      if rendered.visible == false then return end
      rendered.visible = false
      sbar.begin_config()
      if popup_open then
        popup_open = false
        battery:set({ drawing = false, update_freq = 0, popup = { drawing = false } })
      else
        battery:set({ drawing = false, update_freq = 0 })
      end
      battery_bracket:set({ drawing = false })
      battery_padding:set({ drawing = false })
      sbar.end_config()
      return
    end

    local charge = info.charge
    local icon
    local color = colors.green

    if info.charging then
      icon = icons.battery.charging
    elseif charge > 80 then
      icon = icons.battery._100
    elseif charge > 60 then
      icon = icons.battery._75
    elseif charge > 40 then
      icon = icons.battery._50
    elseif charge > 20 then
      icon = icons.battery._25
      color = colors.orange
    else
      icon = icons.battery._0
      color = colors.red
    end

    local label = string.format("%02d%%", charge)
    local rem_icon, rem_label = remaining_fields(info)
    local visible_changed = rendered.visible ~= true
    local battery_changed = visible_changed
      or rendered.icon ~= icon
      or rendered.color ~= color
      or rendered.label ~= label
    local remaining_changed = rendered.remaining_icon ~= rem_icon
      or rendered.remaining_label ~= rem_label
    if not battery_changed and not remaining_changed then return end

    sbar.begin_config()
    if battery_changed then
      local update = {
        icon = {
          string = icon,
          color = color,
        },
        label = { string = label },
      }
      if visible_changed then
        update.drawing = true
        update.update_freq = 180
      end
      battery:set(update)
      if visible_changed then
        battery_bracket:set({ drawing = true })
        battery_padding:set({ drawing = true })
      end
      rendered.visible = true
      rendered.icon = icon
      rendered.color = color
      rendered.label = label
    end
    if remaining_changed then
      update_remaining_time(info)
    end
    sbar.end_config()
  end)
end

battery:subscribe({ "forced", "routine", "power_source_change", "system_woke" }, refresh_battery)

battery:subscribe("mouse.clicked", function()
  popup_open = not popup_open
  battery:set({ popup = { drawing = popup_open } })
  if popup_open then refresh_battery() end
end)

battery:subscribe("mouse.exited.global", function()
  if not popup_open then return end
  popup_open = false
  battery:set({ popup = { drawing = false } })
end)
