local colors = require("colors")
local settings = require("settings")

local menu_events = sbar.add("item", {
  drawing = false,
  updates = true,
})
sbar.add("event", "swap_menus_and_spaces")

local max_items = 15
local menu_items = {}
for i = 1, max_items, 1 do
  local menu = sbar.add("item", "menu." .. i, {
    display = "active",
    padding_left = settings.paddings,
    padding_right = settings.paddings,
    drawing = false,
    icon = { drawing = false },
    label = {
      font = {
        style = i == 1 and "Heavy" or "Semibold"
      },
      padding_left = 6,
      padding_right = 6,
    },
    click_script = "$HOME/.local/libexec/sketchybar/menus -s " .. i,
  })

  menu_items[i] = menu
end

sbar.add("bracket", { '/menu\\..*/' }, {
  background = { color = colors.bg1 }
})

local menu_padding = sbar.add("item", "menu.padding", {
  drawing = false,
  width = 5
})

local menus_visible = false
local menu_revision = 0
local drawn_count = 0

local function update_menus()
  if not menus_visible then return end
  menu_revision = menu_revision + 1
  local revision = menu_revision
  sbar.exec("$HOME/.local/libexec/sketchybar/menus -l", function(menus, exit_code)
    if not menus_visible or revision ~= menu_revision or exit_code ~= 0 or type(menus) ~= "string" then
      return
    end
    local count = 0
    local labels = {}
    for menu in string.gmatch(menus, "[^\r\n]+") do
      if count >= max_items then break end
      count = count + 1
      labels[count] = menu
    end
    if count == 0 and drawn_count == 0 then return end

    sbar.begin_config()
    menu_padding:set({ drawing = count > 0 })
    for i = 1, count do
      menu_items[i]:set({ label = labels[i], drawing = true })
    end
    for i = count + 1, drawn_count do
      menu_items[i]:set({ drawing = false })
    end
    sbar.end_config()
    drawn_count = count
  end)
end

menu_events:subscribe("front_app_switched", update_menus)

menu_events:subscribe("swap_menus_and_spaces", function()
  menus_visible = not menus_visible
  menu_revision = menu_revision + 1
  if menus_visible then
    sbar.set("front_app", { drawing = false })
    update_menus()
  else
    drawn_count = 0
    sbar.begin_config()
    sbar.set("front_app", { drawing = true })
    sbar.set("/menu\\..*/", { drawing = false })
    sbar.end_config()
  end
end)
