local menus_helper = io.open(os.getenv("HOME") .. "/.local/libexec/sketchybar/menus", "rb")
local has_menus = false
if menus_helper then
  local probe = menus_helper:read(1)
  menus_helper:close()
  has_menus = probe ~= nil
end
package.loaded["items.menus_state"] = { enabled = has_menus }

if has_menus then
  require("items.apple")
  require("items.menus")
else
  sbar.add("item", { position = "left", width = 5 })
end
require("items.spaces")
require("items.front_app")
require("items.calendar")
require("items.widgets.battery")
require("items.widgets.volume")
