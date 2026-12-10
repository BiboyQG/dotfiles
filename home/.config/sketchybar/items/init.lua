local menus_helper = io.open(os.getenv("HOME") .. "/.local/libexec/sketchybar/menus", "rb")
if menus_helper then
  menus_helper:close()
  require("items.apple")
  require("items.menus")
end
require("items.spaces")
require("items.front_app")
require("items.calendar")
require("items.widgets.battery")
require("items.widgets.volume")
