local menus_state = package.loaded["items.menus_state"]
local menus_enabled = menus_state == nil or menus_state.enabled ~= false

local front_app = sbar.add("item", "front_app", {
  display = "active",
  icon = { drawing = false },
  label = {
    font = {
      style = "Black",
      size = 12.0,
    },
  },
  updates = true,
})

front_app:subscribe("front_app_switched", function(env)
  front_app:set({ label = { string = env.INFO } })
end)

if menus_enabled then
  sbar.add("event", "swap_menus_and_spaces")
  front_app:subscribe("mouse.clicked", function()
    sbar.trigger("swap_menus_and_spaces")
  end)
end
