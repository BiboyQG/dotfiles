local sketchybar_root = assert(arg[1]) .. "/home/.config/sketchybar"

local function expect(condition, message)
  if not condition then error(message, 2) end
end

local function merge(target, source)
  for key, value in pairs(source or {}) do
    if type(value) == "table" then
      if type(target[key]) ~= "table" then target[key] = {} end
      merge(target[key], value)
    else
      target[key] = value
    end
  end
end

local function fake_sbar()
  local state = {
    objects = {},
    brackets = {},
    subscriptions = {},
    execs = {},
    triggers = {},
    delays = {},
    delay_seconds = {},
    removed = {},
    generated = 0,
    set_calls = 0,
    config_depth = 0,
    config_sets = 0,
    begin_configs = 0,
    end_configs = 0,
  }

  local function new_object(name, properties)
    local object = {
      name = name,
      properties = properties or {},
      callbacks = {},
    }

    function object:set(update)
      self.set_count = (self.set_count or 0) + 1
      state.set_calls = state.set_calls + 1
      if state.config_depth > 0 then
        state.config_sets = state.config_sets + 1
      end
      merge(self.properties, update)
    end

    function object:subscribe(events, callback)
      if type(events) == "string" then events = { events } end
      for _, event in ipairs(events) do
        self.callbacks[event] = callback
        state.subscriptions[event] = state.subscriptions[event] or {}
        table.insert(state.subscriptions[event], { object = self, callback = callback })
      end
    end

    state.objects[name] = object
    return object
  end

  local sbar = {}

  function sbar.add(kind, first, second, third)
    if kind == "event" then
      return { name = first }
    end

    local name
    local properties
    local members
    if kind == "bracket" then
      if type(first) == "string" then
        name, members, properties = first, second, third
      else
        state.generated = state.generated + 1
        name, members, properties = "bracket." .. state.generated, first, second
      end
    elseif kind == "slider" then
      state.generated = state.generated + 1
      name, properties = "slider." .. state.generated, second
    elseif type(first) == "string" then
      name, properties = first, second
    else
      state.generated = state.generated + 1
      name, properties = "item." .. state.generated, first
    end

    local object = new_object(name, properties)
    if state.config_depth > 0 then
      state.config_sets = state.config_sets + 1
    end
    if kind == "bracket" then
      for _, member in ipairs(members or {}) do state.brackets[member] = object end
    end
    return object
  end

  function sbar.exec(command, callback)
    table.insert(state.execs, { command = command, callback = callback })
  end

  function sbar.trigger(event)
    table.insert(state.triggers, event)
  end

  function sbar.remove(target)
    expect(target == "/volume.device\\.*/", "unexpected remove target " .. target)
    table.insert(state.removed, target)
    for name in pairs(state.objects) do
      if name:match("^volume%.device%.") then state.objects[name] = nil end
    end
  end

  function sbar.animate(_, _, callback)
    callback()
  end

  function sbar.delay(seconds, callback)
    table.insert(state.delay_seconds, seconds)
    table.insert(state.delays, callback)
  end

  function sbar.begin_config()
    expect(state.config_depth == 0, "nested begin_config")
    state.config_depth = 1
    state.config_sets = 0
    state.begin_configs = state.begin_configs + 1
  end

  function sbar.end_config()
    expect(state.config_depth == 1, "unmatched end_config")
    expect(state.config_sets > 0, "empty config transaction")
    state.config_depth = 0
    state.end_configs = state.end_configs + 1
  end

  function sbar.set(target, update)
    if target == "/menu\\..*/" then
      for name, object in pairs(state.objects) do
        if name:match("^menu%.") then object:set(update) end
      end
    else
      state.objects[target]:set(update)
    end
  end

  function state.emit(event, env)
    for _, subscription in ipairs(state.subscriptions[event] or {}) do
      subscription.callback(env or {})
    end
  end

  function state.emit_while_hidden(event, env)
    for _, subscription in ipairs(state.subscriptions[event] or {}) do
      if subscription.object.properties.updates == true then
        subscription.callback(env or {})
      end
    end
  end

  function state.emit_object(name, event, env)
    state.objects[name].callbacks[event](env or {})
  end

  function state.emit_object_while_hidden(name, event, env)
    local object = state.objects[name]
    if object.properties.updates == true then
      object.callbacks[event](env or {})
    end
  end

  _G.sbar = sbar
  return sbar, state
end

package.loaded.colors = {
  black = "black",
  bg1 = "bg1",
  bg2 = "bg2",
  grey = "grey",
  red = "red",
  blue = "blue",
  green = "green",
  orange = "orange",
  white = "white",
  transparent = "transparent",
  with_alpha = function(value) return value end,
}
package.loaded.icons = {
  apple = "APPLE",
  switch = { on = "ON", off = "OFF" },
  battery = { _100 = "B100", _75 = "B75", _50 = "B50", _25 = "B25", _0 = "B0", charging = "CHARGING" },
  volume = { _100 = "V100", _66 = "V66", _33 = "V33", _10 = "V10", _0 = "V0" },
}
package.loaded.settings = {
  font = {
    numbers = "Numbers",
  },
  group_paddings = 5,
  paddings = 5,
}
package.loaded["helpers.app_icons"] = { Arc = "A", kitty = "K", Safari = "S", Default = "D" }
package.loaded["helpers.shell"] = { quote = function(value) return string.format("%q", value) end }
-- layout.lua requires colors and settings when it loads.
package.loaded["helpers.layout"] = dofile(sketchybar_root .. "/helpers/layout.lua")

local function workspace_rows(single_display, focused)
  local rows = {}
  for index = 1, 10 do
    rows[index] = {
      workspace = tostring(index),
      ["workspace-is-focused"] = tostring(index) == focused,
      ["monitor-appkit-nsscreen-screens-id"] = single_display and 1 or (index <= 6 and 2 or 1),
    }
  end
  return rows
end

local function find_object(state, predicate)
  for _, object in pairs(state.objects) do
    if predicate(object) then return object end
  end
  return nil
end

local function complete_full(state, workspaces, windows, exit_code)
  local full_call = state.execs[#state.execs]
  expect(full_call.command:find("aerospace eval", 1, true) ~= nil, "expected combined aerospace eval query")
  expect(full_call.command:find("list%-workspaces") ~= nil, "expected workspace query in eval")
  expect(full_call.command:find("list%-windows") ~= nil, "expected window query in eval")
  local payload
  if workspaces ~= nil or windows ~= nil then
    payload = { workspaces = workspaces, windows = windows }
  end
  full_call.callback(payload, exit_code or 0)
end

local function complete_windows(state, windows, windows_exit)
  local window_call = state.execs[#state.execs]
  expect(window_call.command:find("list%-windows") ~= nil, "expected window query")
  window_call.callback(windows, windows_exit or 0)
end

local function test_spaces()
  local sbar, state = fake_sbar()
  sbar.add("item", "front_app", { drawing = true })
  dofile(sketchybar_root .. "/items/spaces.lua")
  dofile(sketchybar_root .. "/items/menus.lua")

  expect(#state.execs == 0, "spaces queried during module load")
  expect(state.objects["space.7"].properties.drawing == false, "workspace 7 bootstrap is unsafe")
  local spaces_indicator = find_object(state, function(object)
    return type(object.properties.label) == "table" and object.properties.label.string == "Spaces"
  end)
  expect(spaces_indicator ~= nil, "spaces_indicator item is missing")
  expect(spaces_indicator.properties.updates == true, "spaces_indicator must stay active while hidden or fullscreen")

  state.emit("forced")
  expect(#state.execs == 1, "forced did not batch topology and windows into one eval query")
  expect(state.execs[1].command:find("aerospace eval", 1, true) ~= nil, "full query did not use aerospace eval")
  expect(state.execs[1].command:find("%-%-json") ~= nil, "workspace query is not JSON")
  expect(
    state.execs[1].command:find("monitor%-appkit%-nsscreen%-screens%-id") ~= nil,
    "workspace query omitted AppKit ID"
  )
  complete_full(state, workspace_rows(true, "3"), {
    { workspace = "1", ["app-name"] = "Safari" },
    { workspace = "1", ["app-name"] = "Safari" },
    { workspace = "2", ["app-name"] = "Arc" },
  })
  expect(state.objects["space.1"].properties.label.string == "S", "duplicate apps were not collapsed")
  expect(state.objects["space.2"].properties.label.string == "A", "initial Arc icon is missing")
  expect(state.objects["space.7"].properties.display == 1, "single-screen AppKit ID was not applied")

  local before_create = #state.execs
  state.emit("space_windows_change")
  expect(#state.execs == before_create + 1, "window create event did not run a windows-only refresh")
  expect(state.delay_seconds[#state.delay_seconds] == 0.1, "window retry delay is not 0.1 seconds")
  complete_windows(state, {
    { workspace = "2", ["app-name"] = "Arc" },
  })
  expect(state.objects["space.2"].properties.label.string == "A", "early create query changed last-good state")
  state.delays[#state.delays]()
  expect(#state.execs == before_create + 2, "window create retry queried workspace topology")
  complete_windows(state, {
    { workspace = "2", ["app-name"] = "Arc" },
    { workspace = "2", ["app-name"] = "kitty" },
  })
  expect(state.objects["space.2"].properties.label.string == "AK", "create retry missed Kitty")

  local before_close = #state.execs
  state.emit("space_windows_change")
  expect(#state.execs == before_close + 1, "window close event did not run a windows-only refresh")
  complete_windows(state, {
    { workspace = "2", ["app-name"] = "Arc" },
    { workspace = "2", ["app-name"] = "kitty" },
  })
  expect(state.objects["space.2"].properties.label.string == "AK", "early close query changed last-good state")
  state.delays[#state.delays]()
  expect(#state.execs == before_close + 2, "window close retry queried workspace topology")
  complete_windows(state, {
    { workspace = "2", ["app-name"] = "Arc" },
  })
  expect(state.objects["space.2"].properties.label.string == "A", "close retry left a stale Kitty icon")

  local before_retry_revision = #state.execs
  state.emit("space_windows_change")
  local stale_window_delay = state.delays[#state.delays]
  complete_windows(state, {
    { workspace = "2", ["app-name"] = "Arc" },
  })
  state.emit("space_windows_change")
  local latest_window_delay = state.delays[#state.delays]
  complete_windows(state, {
    { workspace = "2", ["app-name"] = "Arc" },
  })
  expect(#state.execs == before_retry_revision + 2, "window events started an unexpected query count")
  stale_window_delay()
  expect(#state.execs == before_retry_revision + 2, "stale window retry started a refresh")
  latest_window_delay()
  expect(#state.execs == before_retry_revision + 3, "latest window retry did not start one refresh")
  complete_windows(state, {
    { workspace = "2", ["app-name"] = "Arc" },
  })

  local before_front_app = #state.execs
  local before_front_app_delays = #state.delays
  state.emit("front_app_switched")
  expect(#state.execs == before_front_app, "front-app event queried hidden menus or spaces")
  expect(#state.delays == before_front_app_delays, "front-app event scheduled a redundant retry")

  local before_focus = #state.execs
  state.emit("aerospace_workspace_change", { FOCUSED = "4", PREV = "3" })
  expect(#state.execs == before_focus, "focus event ran a full query")
  expect(state.objects["space.3"].properties.icon.highlight == false, "previous focus stayed selected")
  expect(state.objects["space.4"].properties.icon.highlight == true, "new focus was not selected")

  state.emit("display_change")
  complete_full(state, workspace_rows(false, "4"), {})
  expect(state.objects["space.1"].properties.display == 2, "dual-screen workspace 1 mapping failed")
  expect(state.objects["space.7"].properties.display == 1, "dual-screen workspace 7 mapping failed")

  state.emit("swap_menus_and_spaces")
  expect(state.objects["space.1"].properties.drawing == false, "menu mode did not hide spaces")
  state.execs[#state.execs].callback("File\nEdit", 0)
  state.emit("swap_menus_and_spaces")
  expect(state.objects["space.7"].properties.drawing == true, "menu roundtrip lost availability")

  -- Toggling swap_menus_and_spaces while the bar is hidden or in native
  -- fullscreen must keep spaces_indicator and menu_events in lockstep.
  state.emit_while_hidden("swap_menus_and_spaces")
  expect(state.objects["space.1"].properties.drawing == false, "hidden swap did not hide spaces")
  expect(state.objects["front_app"].properties.drawing == false, "hidden swap did not hide front_app")
  expect(spaces_indicator.properties.icon == "OFF", "hidden swap did not flip indicator icon")
  state.execs[#state.execs].callback("File\nEdit", 0)
  expect(state.objects["menu.1"].properties.drawing == true, "hidden swap did not populate menus")
  state.emit_while_hidden("swap_menus_and_spaces")
  expect(state.objects["space.1"].properties.drawing == true, "hidden swap back did not restore spaces")
  expect(state.objects["menu.1"].properties.drawing == false, "hidden swap back left menus visible")
  expect(state.objects["front_app"].properties.drawing == true, "hidden swap back did not restore front_app")
  expect(spaces_indicator.properties.icon == "ON", "hidden swap back did not restore indicator icon")

  state.emit("space_windows_change")
  local in_flight_count = #state.execs
  state.emit("system_woke")
  state.emit("aerospace_windows_change")
  expect(#state.execs == in_flight_count, "full refreshes did not coalesce")
  complete_windows(state, {})
  expect(#state.execs == in_flight_count + 1, "coalesced rerun count is incorrect")
  complete_full(state, workspace_rows(true, "4"), {})

  local last_good_display = state.objects["space.1"].properties.display
  state.emit("forced")
  complete_full(state, workspace_rows(false, "4"), {}, 1)
  expect(state.objects["space.1"].properties.display == last_good_display, "failed full replaced last-good")

  state.emit("forced")
  state.emit("aerospace_workspace_change", { FOCUSED = "5", PREV = "4" })
  complete_full(state, workspace_rows(true, "4"), {})
  expect(state.objects["space.5"].properties.icon.highlight == true, "focus race lost")
  expect(state.objects["space.4"].properties.icon.highlight == false, "stale full focus won")

  local trigger_count = #state.triggers
  local before_focused_click = #state.execs
  state.emit_object("space.5", "mouse.clicked", { BUTTON = "left" })
  state.emit_object("space.5", "mouse.clicked", { BUTTON = "right" })
  expect(#state.execs == before_focused_click, "clicking the already-focused workspace spawned aerospace")
  expect(#state.triggers == trigger_count, "clicking the already-focused workspace emitted a trigger")

  local before_left_click = #state.execs
  state.emit_object("space.4", "mouse.clicked", { BUTTON = "left" })
  expect(#state.triggers == trigger_count, "left click emitted a duplicate trigger")
  expect(#state.execs == before_left_click + 1, "left click did not run aerospace workspace")
  expect(state.execs[#state.execs].callback == nil, "left click registered an unexpected callback")

  state.emit_object("space.4", "mouse.clicked", { BUTTON = "right" })
  expect(#state.triggers == trigger_count, "right click emitted a duplicate trigger")
  local right_click_move = state.execs[#state.execs]
  expect(
    right_click_move.command == "/opt/homebrew/bin/aerospace move-node-to-workspace --focus-follows-window 4",
    "right-click move command is incorrect"
  )
  local before_move_callback = #state.execs
  right_click_move.callback("", 1)
  expect(#state.execs == before_move_callback, "failed right-click move started a refresh")
  expect(#state.triggers == trigger_count, "failed right-click move emitted a trigger")
  right_click_move.callback("", 0)
  expect(#state.triggers == trigger_count, "right-click move completion emitted a duplicate trigger")
  expect(#state.execs == before_move_callback + 1, "right-click move did not start a windows-only refresh")
  complete_windows(state, { { workspace = "4", ["app-name"] = "kitty" } })
  expect(state.objects["space.4"].properties.label.string == "K", "right-click move did not refresh destination icons")
  expect(state.begin_configs == state.end_configs and state.config_depth == 0, "unbalanced config transactions")
end

local function test_space_visibility()
  local _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/spaces.lua")

  local function expect_visible(workspace, visible, message)
    for _, object in ipairs({
      state.objects["space." .. workspace],
      state.brackets["space." .. workspace],
      state.objects["space.padding." .. workspace],
    }) do
      expect(object.properties.drawing == visible, message .. " (" .. object.name .. ")")
    end
  end

  state.emit("forced")
  complete_full(state, workspace_rows(true, "1"), { { workspace = "7", ["app-name"] = "kitty" } })
  for workspace = 1, 6 do expect_visible(workspace, true, "default workspace is hidden") end
  expect_visible(7, true, "nonempty single-screen workspace is hidden")
  expect_visible(8, false, "unused single-screen workspace is visible")

  local before_focus = #state.execs
  state.emit("aerospace_workspace_change", { FOCUSED = "8", PREV = "1" })
  expect_visible(8, true, "focus did not reveal an empty workspace immediately")
  expect_visible(7, true, "focus change hid a nonempty workspace")
  state.emit("aerospace_workspace_change", { FOCUSED = "9", PREV = "8" })
  expect_visible(8, false, "previous empty workspace stayed visible")
  expect_visible(9, true, "next focused workspace is hidden")
  expect(#state.execs == before_focus, "visibility-only focus change queried AeroSpace")

  state.emit("forced")
  complete_full(state, workspace_rows(true, "9"), {})
  expect_visible(7, false, "closing the last window did not hide an unused workspace")
  expect_visible(9, true, "empty focused workspace was hidden by refresh")

  state.emit("swap_menus_and_spaces")
  expect_visible(9, false, "menu mode did not hide the focused workspace")
  state.emit("aerospace_workspace_change", { FOCUSED = "10", PREV = "9" })
  expect_visible(10, false, "focus change resurrected spaces in menu mode")
  state.emit("forced")
  complete_full(state, workspace_rows(true, "10"), { { workspace = "8", ["app-name"] = "Safari" } })
  expect_visible(8, false, "window refresh resurrected spaces in menu mode")
  state.emit("swap_menus_and_spaces")
  expect_visible(8, true, "leaving menu mode lost a nonempty workspace")
  expect_visible(9, false, "leaving menu mode revealed an unused workspace")
  expect_visible(10, true, "leaving menu mode lost the focused workspace")

  state.emit("display_change")
  complete_full(state, workspace_rows(false, "10"), {})
  for workspace = 1, 10 do expect_visible(workspace, true, "dual-screen workspace is hidden") end
  state.emit("display_change")
  complete_full(state, workspace_rows(true, "10"), { { workspace = "7", ["app-name"] = "kitty" } })
  expect_visible(7, true, "disconnecting a display hid a nonempty workspace")
  expect_visible(8, false, "disconnecting a display retained an unused workspace")
  expect_visible(10, true, "disconnecting a display hid the focused workspace")
end

local function test_menus()
  local sbar, state = fake_sbar()
  sbar.add("item", "front_app", { drawing = true })
  dofile(sketchybar_root .. "/items/menus.lua")

  -- A second toggle must exit menu mode even before the first query completes.
  state.emit("swap_menus_and_spaces")
  local initial_query = state.execs[#state.execs]
  state.emit("swap_menus_and_spaces")
  initial_query.callback("Old App\nFile\nEdit", 0)
  expect(state.objects["menu.1"].properties.drawing == false, "late query reopened hidden menus")
  expect(state.objects["menu.padding"].properties.drawing == false, "late query reopened menu padding")
  expect(state.objects["front_app"].properties.drawing == true, "rapid toggle did not restore the front app")

  state.emit("swap_menus_and_spaces")
  state.execs[#state.execs].callback("Initial App\nFile", 0)
  state.emit("front_app_switched")
  local stale_query = state.execs[#state.execs]
  state.emit("front_app_switched")
  state.execs[#state.execs].callback("Latest App\nFile", 0)
  stale_query.callback("Stale App\nEdit", 0)
  expect(state.objects["menu.1"].properties.label == "Latest App", "stale app query replaced current menus")

  -- A pending refresh cannot restore menus after switching back to spaces.
  state.emit("front_app_switched")
  local closed_mode_query = state.execs[#state.execs]
  state.emit("swap_menus_and_spaces")
  closed_mode_query.callback("Closed App\nFile", 0)
  expect(state.objects["menu.1"].properties.drawing == false, "query resurrected menus after leaving menu mode")

  -- Reopening must also invalidate queries from the previous menu session.
  state.emit("swap_menus_and_spaces")
  local previous_mode_query = state.execs[#state.execs]
  state.emit("swap_menus_and_spaces")
  state.emit("swap_menus_and_spaces")
  previous_mode_query.callback("Closed App\nFile", 0)
  expect(state.objects["menu.1"].properties.drawing == false, "reopening accepted a query from the previous mode")
  local begins_before_empty = state.begin_configs
  state.execs[#state.execs].callback("", 0)
  expect(state.begin_configs == begins_before_empty, "empty menu list with nothing drawn opened a transaction")

  state.emit("front_app_switched")
  state.execs[#state.execs].callback("Reopened App\nFile\nEdit", 0)
  expect(state.objects["menu.1"].properties.label == "Reopened App", "current mode query was not applied")
  expect(state.objects["menu.1"].properties.drawing == true, "current menus stayed hidden")
  expect(state.objects["menu.3"].properties.drawing == true, "third menu item stayed hidden")

  local menu4_sets = state.objects["menu.4"].set_count or 0
  local begins_before_shrink = state.begin_configs
  state.emit("front_app_switched")
  state.execs[#state.execs].callback("Shorter App\nView", 0)
  expect(state.begin_configs == begins_before_shrink + 1 and state.end_configs == begins_before_shrink + 1, "menu update was not batched")
  expect(state.objects["menu.1"].properties.label == "Shorter App" and state.objects["menu.1"].properties.drawing == true, "first menu item was not updated")
  expect(state.objects["menu.2"].properties.label == "View" and state.objects["menu.2"].properties.drawing == true, "second menu item was not updated")
  expect(state.objects["menu.3"].properties.drawing == false, "trailing menu item was not hidden")
  expect((state.objects["menu.4"].set_count or 0) == menu4_sets, "already hidden menu item received redundant set()")
  expect(state.begin_configs == state.end_configs and state.config_depth == 0, "unbalanced menu config transactions")
end

local function test_focus_refresh()
  local _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/spaces.lua")
  local windows = { { workspace = "1", ["app-name"] = "kitty" } }
  state.emit("forced")
  complete_full(state, workspace_rows(true, "1"), windows)
  local initial_sets = state.set_calls
  local initial_begins = state.begin_configs

  -- A 20-event burst runs 1 immediate leading windows-only query, coalesces
  -- the remaining 19 events into 1 trailing query after 0.1s, and ends its
  -- re-armed cooldown cleanly with no extra query when idle.
  for index = 1, 20 do
    state.emit("aerospace_windows_change")
    if index == 1 then
      expect(#state.execs == 2, "idle focus event did not query immediately on the leading edge")
      expect(#state.delays == 1 and state.delay_seconds[1] == 0.1, "leading focus event did not arm 0.1s cooldown")
    end
  end
  expect(#state.execs == 2, "focus burst ran more than one leading query")
  expect(#state.delays == 1, "focus burst created duplicate cooldown timers")
  complete_windows(state, windows)
  expect(#state.execs == 2, "completing leading query triggered an early trailing query during cooldown")
  expect(state.set_calls == initial_sets and state.begin_configs == initial_begins, "unchanged leading refresh sent IPC")

  state.delays[1]()
  expect(#state.execs == 3, "cooldown expiry did not run the coalesced trailing windows-only query")
  expect(#state.delays == 2 and state.delay_seconds[2] == 0.1, "trailing refresh did not re-arm 0.1s cooldown")
  complete_windows(state, windows)
  expect(state.set_calls == initial_sets and state.begin_configs == initial_begins, "unchanged trailing refresh sent IPC")

  state.delays[2]()
  expect(#state.execs == 3 and #state.delays == 2, "idle re-armed cooldown started an extra query")

  -- IMMEDIATE=1 bypasses an active cooldown, cancels a pending trailing focus
  -- refresh, and invalidates the superseded cooldown timer.
  state.emit("aerospace_windows_change")
  expect(#state.execs == 4, "post-cooldown focus event did not run on the leading edge")
  complete_windows(state, windows)
  local stale_cooldown = state.delays[#state.delays]
  state.emit("aerospace_windows_change")
  expect(#state.execs == 4, "second focus event did not wait for cooldown")

  state.emit("aerospace_workspace_change", { FOCUSED = "2", PREV = "1" })
  state.emit("aerospace_windows_change", { IMMEDIATE = "1" })
  expect(#state.execs == 5, "IMMEDIATE=1 did not bypass active cooldown")
  local immediate_cooldown = state.delays[#state.delays]
  expect(state.delay_seconds[#state.delay_seconds] == 0.1, "IMMEDIATE=1 did not arm a fresh 0.1s cooldown")
  complete_windows(state, { { workspace = "2", ["app-name"] = "kitty" } })
  expect(state.objects["space.1"].properties.label.string == " —", "move left a stale source icon")
  expect(state.objects["space.2"].properties.label.string == "K", "move missed the destination icon")
  expect(state.objects["space.2"].properties.icon.highlight == true, "cached topology overwrote current focus")

  stale_cooldown()
  expect(#state.execs == 5, "superseded cooldown timer fired a cancelled trailing refresh")
  immediate_cooldown()
  expect(#state.execs == 5, "IMMEDIATE=1 did not clear the pending trailing refresh")

  -- Verify a stale cooldown timer cannot prematurely unlock an active cooldown
  -- started by IMMEDIATE=1.
  state.emit("aerospace_windows_change")
  complete_windows(state, { { workspace = "2", ["app-name"] = "kitty" } })
  local superseded_timer = state.delays[#state.delays]
  state.emit("aerospace_windows_change", { IMMEDIATE = "1" })
  complete_windows(state, { { workspace = "2", ["app-name"] = "kitty" } })
  local active_timer = state.delays[#state.delays]
  local after_immediate = #state.execs
  superseded_timer()
  state.emit("aerospace_windows_change")
  expect(#state.execs == after_immediate, "stale timer unlocked active cooldown early")
  active_timer()
  expect(#state.execs == after_immediate + 1, "active cooldown did not flush trailing event")
  complete_windows(state, { { workspace = "2", ["app-name"] = "kitty" } })
  state.delays[#state.delays]()

  -- FULL=1 runs a full topology + windows refresh immediately, bypassing an
  -- active cooldown and cancelling any pending trailing focus refresh.
  state.emit("aerospace_windows_change")
  complete_windows(state, { { workspace = "2", ["app-name"] = "kitty" } })
  local before_full_timer = state.delays[#state.delays]
  state.emit("aerospace_windows_change")
  local before_full_execs = #state.execs
  state.emit("aerospace_windows_change", { FULL = "1" })
  expect(#state.execs == before_full_execs + 1, "FULL=1 did not start a full topology + windows refresh")
  local full_cooldown = state.delays[#state.delays]
  complete_full(state, workspace_rows(false, "2"), { { workspace = "2", ["app-name"] = "kitty" } })
  expect(state.objects["space.1"].properties.display == 2, "FULL=1 did not refresh monitor topology")
  before_full_timer()
  full_cooldown()
  expect(#state.execs == before_full_execs + 1, "FULL=1 did not cancel the pending trailing refresh")

  -- Right-click move in an active cooldown triggers an immediate windows_only
  -- refresh on exit_code == 0 (and not on failure), cancels pending trailing
  -- refresh, and emits zero sbar.trigger calls.
  state.emit("aerospace_windows_change")
  complete_windows(state, { { workspace = "2", ["app-name"] = "kitty" } })
  local pre_click_timer = state.delays[#state.delays]
  state.emit("aerospace_windows_change")
  local triggers_before = #state.triggers
  state.emit_object("space.3", "mouse.clicked", { BUTTON = "right" })
  local failed_move = state.execs[#state.execs]
  local after_move_exec = #state.execs
  failed_move.callback("error", 1)
  expect(#state.execs == after_move_exec, "non-zero right-click move started a refresh")
  expect(#state.triggers == triggers_before, "non-zero right-click move emitted a trigger")

  state.emit_object("space.3", "mouse.clicked", { BUTTON = "right" })
  local ok_move = state.execs[#state.execs]
  after_move_exec = #state.execs
  ok_move.callback("", 0)
  expect(#state.triggers == triggers_before, "successful right-click move emitted a trigger")
  expect(#state.execs == after_move_exec + 1, "successful right-click move did not bypass cooldown with windows_only")
  local click_cooldown = state.delays[#state.delays]
  complete_windows(state, { { workspace = "3", ["app-name"] = "kitty" } })
  expect(state.objects["space.3"].properties.label.string == "K", "right-click move refresh missed moved window")
  pre_click_timer()
  click_cooldown()
  expect(#state.execs == after_move_exec + 1, "right-click move did not cancel pending trailing refresh")

  -- space_windows_change clears any queued focus_refresh_pending on both its
  -- leading refresh and its 0.1s trailing retry without adding extra timers.
  state.emit("aerospace_windows_change")
  complete_windows(state, { { workspace = "3", ["app-name"] = "kitty" } })
  local focus_timer_1 = state.delays[#state.delays]
  state.emit("aerospace_windows_change")
  local before_space_win_execs = #state.execs
  local before_space_win_delays = #state.delays
  state.emit("space_windows_change")
  expect(#state.execs == before_space_win_execs + 1, "space_windows_change did not run leading windows refresh")
  expect(#state.delays == before_space_win_delays + 1, "space_windows_change added an extra cooldown timer")
  local space_win_retry_1 = state.delays[#state.delays]
  complete_windows(state, { { workspace = "3", ["app-name"] = "kitty" } })
  focus_timer_1()
  expect(#state.execs == before_space_win_execs + 1, "leading space_windows_change did not clear focus_refresh_pending")
  space_win_retry_1()
  expect(#state.execs == before_space_win_execs + 2, "space_windows_change 0.1s retry did not run")
  complete_windows(state, { { workspace = "3", ["app-name"] = "kitty" } })

  state.emit("space_windows_change")
  local space_win_retry_2 = state.delays[#state.delays]
  complete_windows(state, { { workspace = "3", ["app-name"] = "kitty" } })
  state.emit("aerospace_windows_change")
  complete_windows(state, { { workspace = "3", ["app-name"] = "kitty" } })
  local focus_timer_2 = state.delays[#state.delays]
  state.emit("aerospace_windows_change")
  local before_trailing_dedup = #state.execs
  space_win_retry_2()
  expect(#state.execs == before_trailing_dedup + 1, "trailing space_windows_change did not run")
  complete_windows(state, { { workspace = "3", ["app-name"] = "kitty" } })
  focus_timer_2()
  expect(#state.execs == before_trailing_dedup + 1, "trailing space_windows_change did not clear focus_refresh_pending")
end

local function test_space_batching_and_minimal_sets()
  local _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/spaces.lua")

  -- Before startup topology is cached, space_windows_change falls back to a
  -- full topology + windows query (including on its 0.1s retry) and switches
  -- to windows_only once topology succeeds.
  state.emit("space_windows_change")
  expect(#state.execs == 1, "uncached space_windows_change did not fall back to a full query")
  expect(#state.delays == 1 and state.delay_seconds[1] == 0.1, "space_windows_change did not use a 0.1s retry")
  complete_full(state, nil, nil, 1)
  expect(#state.delays == 2 and state.delay_seconds[2] == 1, "failed uncached query did not schedule startup retry")
  state.delays[1]()
  expect(#state.execs == 2, "uncached 0.1s retry did not run a full query")
  complete_full(state, workspace_rows(true, "1"), { { workspace = "1", ["app-name"] = "Safari" } })
  expect(state.begin_configs == 1 and state.end_configs == 1, "initial render was not batched into one transaction")

  local before_cached_window_event = #state.execs
  state.emit("space_windows_change")
  expect(#state.execs == before_cached_window_event + 1, "cached space_windows_change queried topology again")
  local cached_retry = state.delays[#state.delays]

  -- Unchanged refresh sends zero set() calls and opens zero transactions.
  local sets_before_noop = state.set_calls
  local begins_before_noop = state.begin_configs
  complete_windows(state, { { workspace = "1", ["app-name"] = "Safari" } })
  expect(state.set_calls == sets_before_noop, "unchanged refresh called set()")
  expect(state.begin_configs == begins_before_noop and state.end_configs == begins_before_noop, "unchanged refresh opened a transaction")

  -- Icon-only change updates space.<N> inside one transaction while skipping
  -- space_brackets and space_paddings.
  local space1_sets = state.objects["space.1"].set_count
  local bracket1_sets = state.brackets["space.1"].set_count
  local padding1_sets = state.objects["space.padding.1"].set_count
  cached_retry()
  expect(#state.execs == before_cached_window_event + 2, "cached 0.1s retry queried topology again")
  complete_windows(state, {
    { workspace = "1", ["app-name"] = "Safari" },
    { workspace = "1", ["app-name"] = "kitty" },
  })
  expect(state.objects["space.1"].properties.label.string == "SK", "icon-only refresh did not update label")
  expect(state.objects["space.1"].set_count == space1_sets + 1, "icon-only refresh did not update space.1")
  expect(state.brackets["space.1"].set_count == bracket1_sets, "icon-only refresh updated space_brackets")
  expect(state.objects["space.padding.1"].set_count == padding1_sets, "icon-only refresh updated space_paddings")
  expect(state.set_calls == sets_before_noop + 1, "icon-only refresh touched unexpected objects")
  expect(state.begin_configs == begins_before_noop + 1 and state.end_configs == begins_before_noop + 1, "icon-only refresh did not batch cleanly")

  -- When drawing changes too (single-screen workspace 7 gaining a window),
  -- space.7, its bracket, and its padding all update in one transaction.
  local space7_sets = state.objects["space.7"].set_count or 0
  local bracket7_sets = state.brackets["space.7"].set_count or 0
  local padding7_sets = state.objects["space.padding.7"].set_count or 0
  local begins_before_ws7 = state.begin_configs
  state.emit("aerospace_windows_change")
  complete_windows(state, {
    { workspace = "1", ["app-name"] = "Safari" },
    { workspace = "1", ["app-name"] = "kitty" },
    { workspace = "7", ["app-name"] = "Arc" },
  })
  expect(state.objects["space.7"].set_count == space7_sets + 1, "drawing change did not update space.7")
  expect(state.brackets["space.7"].set_count == bracket7_sets + 1, "drawing change did not update space.7 bracket")
  expect(state.objects["space.padding.7"].set_count == padding7_sets + 1, "drawing change did not update space.7 padding")
  expect(state.begin_configs == begins_before_ws7 + 1 and state.end_configs == begins_before_ws7 + 1, "drawing change was not batched")

  -- Focus and mode swaps each execute inside one balanced config transaction,
  -- while an unknown or already-selected workspace focus event opens zero
  -- transactions and revealing an empty workspace avoids duplicate set() calls.
  local begins_before_focus = state.begin_configs
  state.emit("aerospace_workspace_change", { FOCUSED = "unknown", PREV = "1" })
  expect(state.begin_configs == begins_before_focus, "invalid focus change opened a config transaction")
  state.emit("aerospace_workspace_change", { FOCUSED = "2", PREV = "1" })
  expect(state.begin_configs == begins_before_focus + 1 and state.end_configs == begins_before_focus + 1, "focus change was not batched")
  local sets_before_same_focus = state.set_calls
  state.emit("aerospace_workspace_change", { FOCUSED = "2", PREV = "2" })
  expect(state.set_calls == sets_before_same_focus and state.begin_configs == begins_before_focus + 1, "same-workspace focus sent redundant IPC")

  local space8_sets = state.objects["space.8"].set_count or 0
  local bracket8_sets = state.brackets["space.8"].set_count or 0
  local padding8_sets = state.objects["space.padding.8"].set_count or 0
  state.emit("aerospace_workspace_change", { FOCUSED = "8", PREV = "2" })
  expect(state.objects["space.8"].set_count == space8_sets + 1, "revealing space.8 via focus called set() more than once")
  expect(state.brackets["space.8"].set_count == bracket8_sets + 1, "revealing space.8 bracket via focus called set() more than once")
  expect(state.objects["space.padding.8"].set_count == padding8_sets + 1, "revealing space.8 padding via focus did not update drawing")
  expect(state.begin_configs == begins_before_focus + 2 and state.end_configs == begins_before_focus + 2, "revealing focus change was not batched")

  state.emit("swap_menus_and_spaces")
  expect(state.begin_configs == begins_before_focus + 3 and state.end_configs == begins_before_focus + 3, "swap_menus_and_spaces was not batched")
  expect(state.config_depth == 0, "config transaction left open")
end

-- At login AeroSpace may not be listening yet; the bar retries its first
-- topology query until it succeeds and never retries after that.
local function test_spaces_startup_retry()
  local _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/spaces.lua")

  state.emit("forced")
  complete_full(state, nil, nil, 1)
  expect(#state.delays == 1 and state.delay_seconds[1] == 1, "failed startup query did not schedule a retry")
  state.emit("forced")
  complete_full(state, nil, nil, 1)
  expect(#state.delays == 1, "overlapping failures scheduled duplicate retries")
  state.delays[1]()
  expect(#state.execs == 3, "startup retry did not query AeroSpace")
  state.execs[#state.execs].callback("non-json-payload", 0)
  expect(#state.delays == 2, "non-table startup output did not schedule a retry")
  state.delays[2]()
  state.execs[#state.execs].callback({}, 0)
  expect(#state.delays == 3, "missing workspaces/windows fields at startup did not schedule a retry")
  state.delays[3]()
  complete_full(state, {}, {})
  expect(#state.delays == 4, "unparseable startup output did not schedule a retry")
  state.delays[4]()
  complete_full(state, workspace_rows(true, "3"), { { workspace = "2", ["app-name"] = "Arc" } })
  expect(state.objects["space.3"].properties.icon.highlight == true, "startup retry did not apply the topology")
  expect(state.objects["space.2"].properties.label.string == "A", "startup retry did not apply the windows")

  state.emit("forced")
  complete_full(state, nil, nil, 1)
  expect(#state.delays == 4, "failure after the first success scheduled a retry")
  state.emit("forced")
  state.execs[#state.execs].callback("non-json-payload", 0)
  expect(state.objects["space.2"].properties.label.string == "A", "non-table eval output overwrote last-good state")
  state.emit("forced")
  complete_full(state, "non-json-workspaces", { { workspace = "2", ["app-name"] = "kitty" } }, 0)
  expect(state.objects["space.2"].properties.label.string == "A", "non-table workspace output overwrote last-good state")
  state.emit("forced")
  complete_full(state, workspace_rows(false, "3"), nil, 0)
  expect(state.objects["space.1"].properties.display == 1, "missing windows field applied partial topology")
  state.emit("forced")
  complete_full(state, workspace_rows(false, "3"), "non-json-windows", 0)
  expect(state.objects["space.1"].properties.display == 1, "non-table window output applied partial topology")
  expect(#state.delays == 4, "non-table output after startup scheduled a retry")

  local before_focus_execs = #state.execs
  state.emit("aerospace_windows_change")
  expect(#state.execs == before_focus_execs + 1, "window event after startup did not query immediately")
  expect(#state.delays == 5 and state.delay_seconds[5] == 0.1, "window event after startup did not arm 0.1s cooldown")
  complete_windows(state, "non-json-windows", 0)
  expect(state.objects["space.2"].properties.label.string == "A", "non-table cached windows output overwrote last-good icons")
  expect(#state.delays == 5, "failed cached refresh scheduled a startup retry")
  state.delays[5]()
  expect(#state.execs == before_focus_execs + 1 and #state.delays == 5, "idle cooldown scheduled an extra query")

  _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/spaces.lua")
  state.emit("forced")
  for attempt = 1, 30 do
    complete_full(state, nil, nil, 1)
    expect(#state.delays == attempt, "startup retry " .. attempt .. " was not scheduled")
    state.delays[attempt]()
  end
  complete_full(state, nil, nil, 1)
  expect(#state.delays == 30, "startup retries did not stop at the cap")
end

local function test_battery()
  local _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/widgets/battery.lua")
  local battery = state.objects["widgets.battery"]
  local bracket = state.brackets["widgets.battery"]
  local padding = state.objects["widgets.battery.padding"]
  expect(battery and bracket and padding, "battery objects are missing")
  expect(#state.execs == 0, "battery queried during module load")
  expect(
    battery.properties.drawing == false
      and bracket.properties.drawing == false
      and padding.properties.drawing == false,
    "battery group must start hidden so desktop Macs never flash an empty pill"
  )
  expect(battery.properties.updates == true, "battery must keep updates enabled while hidden for UPS hotplug")
  expect(battery.properties.update_freq == 0, "battery must start with update_freq = 0 until a battery is detected")

  local function report(text)
    state.execs[#state.execs].callback(text)
  end

  local sets_before_initial_exit = state.set_calls
  state.emit_object("widgets.battery", "mouse.exited.global", {})
  expect(state.set_calls == sets_before_initial_exit, "mouse.exited.global sent IPC when battery popup was closed")

  -- Desktop startup without a battery sends zero set() calls and keeps polling off.
  state.emit("forced")
  expect(#state.execs == 1, "forced did not query the battery")
  expect(state.execs[1].command == "pmset -g batt", "battery query command is wrong")
  report("Now drawing from 'AC Power'\n")
  expect(state.set_calls == 0 and state.begin_configs == 0, "desktop startup without a battery sent redundant set()")
  expect(battery.properties.drawing == false and battery.properties.update_freq == 0, "desktop battery enabled drawing or polling")

  -- UPS hotplug while hidden/fullscreen still fires power_source_change and enables routine polling.
  state.emit_while_hidden("power_source_change")
  expect(#state.execs == 2, "hidden battery ignored power_source_change")
  report("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=123)\t15%; discharging; 1:05 remaining present: true\n")
  expect(battery.properties.icon.string == "B0", "low charge icon is wrong")
  expect(battery.properties.icon.color == "red", "low charge color is wrong")
  expect(battery.properties.label.string == "15%", "charge label is wrong")
  expect(battery.properties.drawing == true, "battery is hidden with a battery present")
  expect(battery.properties.update_freq == 180, "battery present did not enable 180s update_freq")
  expect(bracket.properties.drawing == true and padding.properties.drawing == true, "battery group is hidden")
  expect(state.begin_configs == 1 and state.end_configs == 1, "initial battery update was not batched")

  local sets_before_noop = state.set_calls
  local begins_before_noop = state.begin_configs
  state.emit("routine")
  report("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=123)\t15%; discharging; 1:05 remaining present: true\n")
  expect(state.set_calls == sets_before_noop and state.begin_configs == begins_before_noop, "unchanged battery routine tick sent IPC")

  state.emit("routine")
  report("Now drawing from 'AC Power'\n -InternalBattery-0 (id=123)\t85%; charging; 0:30 remaining present: true\n")
  expect(battery.properties.icon.string == "CHARGING", "charging icon is wrong")
  expect(battery.properties.icon.color == "green", "charging color is wrong")
  expect(battery.properties.label.string == "85%", "charging label is wrong")

  state.emit("system_woke")
  report("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=123)\t7%; discharging; 0:10 remaining present: true\n")
  expect(battery.properties.label.string == "07%", "single-digit charge is not zero-padded")

  -- The bolt means the battery is charging, not that the adapter is plugged in.
  state.emit("routine")
  report("Now drawing from 'AC Power'\n -InternalBattery-0 (id=123)\t80%; AC attached; not charging present: true\n")
  expect(battery.properties.icon.string == "B75", "plugged-in but not charging shows the bolt")
  expect(battery.properties.icon.color == "green", "plugged-in colour is wrong")
  state.emit("routine")
  report("Now drawing from 'AC Power'\n -InternalBattery-0 (id=123)\t100%; charged; 0:00 remaining present: true\n")
  expect(battery.properties.icon.string == "B100", "a charged battery shows the bolt")
  state.emit("routine")
  report("Now drawing from 'AC Power'\n -InternalBattery-0 (id=123)\t15%; AC attached; not charging present: true\n")
  expect(battery.properties.icon.string == "B0" and battery.properties.icon.color == "red", "low charge on AC is not flagged")
  state.emit("routine")
  report("Now drawing from 'AC Power'\n -InternalBattery-0 (id=123)\t96%; finishing charge; 0:05 remaining present: true\n")
  expect(battery.properties.icon.string == "CHARGING", "finishing charge does not show the bolt")

  -- The popup fetches a fresh estimate when it opens, the routine keeps it
  -- current, and leaving the bar closes it.
  local remaining = find_object(state, function(object) return object.properties.position == "popup.widgets.battery" end)
  expect(remaining, "remaining-time popup row is missing")
  expect(remaining.properties.icon.string == "Time to full:", "charging popup row is not labelled as time to full")
  expect(remaining.properties.label.string == "0:05h", "routine did not refresh the remaining time")
  local before_click = #state.execs
  state.emit_object("widgets.battery", "mouse.clicked", {})
  expect(battery.properties.popup.drawing == true, "click did not open the popup")
  expect(#state.execs == before_click + 1 and state.execs[#state.execs].command == "pmset -g batt", "opening the popup did not query pmset")
  report("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=123)\t60%; discharging; 3:20 remaining present: true\n")
  expect(remaining.properties.icon.string == "Time remaining:" and remaining.properties.label.string == "3:20h", "popup estimate is wrong")
  state.emit_object("widgets.battery", "mouse.exited.global", {})
  expect(battery.properties.popup.drawing == false, "leaving the bar did not close the popup")
  local sets_after_close_exit = state.set_calls
  state.emit_object("widgets.battery", "mouse.exited.global", {})
  expect(state.set_calls == sets_after_close_exit, "repeated mouse.exited.global sent IPC after battery popup closed")
  state.emit_object("widgets.battery", "mouse.clicked", {})
  state.emit_object("widgets.battery", "mouse.clicked", {})
  expect(battery.properties.popup.drawing == false, "second click did not close the popup")
  expect(#state.execs == before_click + 2, "closing the popup queried pmset")
  report("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=123)\t60%; discharging; (no estimate) present: true\n")
  expect(remaining.properties.label.string == "No estimate", "missing estimate is not reported")

  state.emit("power_source_change")
  report("Now drawing from 'AC Power'\n")
  expect(battery.properties.drawing == false, "battery stays visible without a battery")
  expect(battery.properties.update_freq == 0, "disconnecting battery did not disable update_freq")
  expect(bracket.properties.drawing == false and padding.properties.drawing == false, "battery group stays visible without a battery")
  local sets_without_battery = state.set_calls
  local begins_without_battery = state.begin_configs
  state.emit("routine")
  report("Now drawing from 'AC Power'\n")
  expect(state.set_calls == sets_without_battery and state.begin_configs == begins_without_battery, "desktop routine tick without battery sent IPC")

  -- Reconnecting a UPS while hidden/fullscreen restores drawing and 180s polling.
  state.emit_while_hidden("power_source_change")
  report("Now drawing from 'AC Power'\n -UPS (id=456)\t90%; charging; 0:20 remaining present: true\n")
  expect(battery.properties.drawing == true and battery.properties.update_freq == 180, "UPS hotplug did not restore battery drawing and polling")
  expect(bracket.properties.drawing == true and padding.properties.drawing == true, "UPS hotplug did not restore battery group")
  expect(battery.properties.icon.string == "CHARGING" and battery.properties.label.string == "90%", "UPS hotplug did not render status")
  expect(state.begin_configs == state.end_configs and state.config_depth == 0, "unbalanced battery config transactions")
end

local function test_volume()
  local _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/widgets/volume.lua")
  local percent = state.objects["widgets.volume1"]
  local icon = state.objects["widgets.volume2"]
  local slider = find_object(state, function(object) return type(object.properties.slider) == "table" end)
  expect(percent and icon and slider, "volume objects are missing")
  expect(percent.properties.updates == true, "widgets.volume1 must keep updates enabled in fullscreen")
  expect(
    slider.properties.click_script == "/opt/homebrew/bin/aerospace volume set $PERCENTAGE --no-gui",
    "volume slider click_script is wrong"
  )

  -- Nil or malformed volume_change INFO must be ignored cleanly without IPC.
  state.emit_object("widgets.volume1", "volume_change", {})
  state.emit_object("widgets.volume1", "volume_change", { INFO = "" })
  state.emit_object("widgets.volume1", "volume_change", { INFO = "invalid" })
  expect(percent.properties.label.string == "??%", "nil volume_change mutated initial label")
  expect(state.set_calls == 0 and state.begin_configs == 0, "nil volume_change sent IPC")
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "1" } })
  expect(#state.execs == 0, "scroll before valid volume_change spawned aerospace")

  local cases = {
    { volume = "0", label = "00%", icon = "V0" },
    { volume = "5", label = "05%", icon = "V10" },
    { volume = "20", label = "20%", icon = "V33" },
    { volume = "50", label = "50%", icon = "V66" },
    { volume = "75", label = "75%", icon = "V100" },
  }
  for index, case in ipairs(cases) do
    state.emit_object("widgets.volume1", "volume_change", { INFO = case.volume })
    expect(percent.properties.label == case.label, "volume label for " .. case.volume .. " is wrong")
    expect(icon.properties.label == case.icon, "volume icon for " .. case.volume .. " is wrong")
    expect(slider.properties.slider.percentage == tonumber(case.volume), "volume slider for " .. case.volume .. " is wrong")
    expect(state.begin_configs == index and state.end_configs == index, "volume_change was not batched")
  end

  local sets_before_bad_info = state.set_calls
  state.emit_object("widgets.volume1", "volume_change", {})
  expect(percent.properties.label == "75%" and state.set_calls == sets_before_bad_info, "nil INFO overwrote valid volume")
  state.emit_object_while_hidden("widgets.volume1", "volume_change", { INFO = "65" })
  expect(percent.properties.label == "65%", "fullscreen volume_change did not update label")

  state.emit_object("widgets.volume2", "mouse.clicked", { BUTTON = "right" })
  expect(state.execs[#state.execs].command:find("Sound", 1, true) ~= nil, "right click did not open sound settings")

  local function open_devices()
    local before = #state.execs
    state.emit_object("widgets.volume2", "mouse.clicked", { BUTTON = "left" })
    expect(#state.execs == before + 2, "opening devices did not start two concurrent SwitchAudioSource queries")
    local current_call = state.execs[#state.execs - 1]
    local list_call = state.execs[#state.execs]
    expect(current_call.command == "SwitchAudioSource -c", "unexpected current device command: " .. current_call.command)
    expect(list_call.command == "SwitchAudioSource -a -t output", "unexpected device list command: " .. list_call.command)
    return current_call, list_call
  end

  local function close_devices()
    state.emit_object("widgets.volume1", "mouse.exited.global", {})
  end

  -- Leaving the bar with nothing open sends no hide or remove commands.
  local removed_before = #state.removed
  close_devices()
  expect(#state.removed == removed_before, "closing an already closed popup sent a remove")

  local closed_current, closed_list = open_devices()
  close_devices()
  local after_close = #state.execs
  closed_current.callback("Old Speakers\n", 0)
  closed_list.callback("Old Speakers\n", 0)
  expect(#state.execs == after_close, "closed popup started another device query")
  expect(state.objects["volume.device.0"] == nil, "closed popup contains a device")

  local old_current, old_list = open_devices()
  close_devices()
  local mid_current, mid_list = open_devices()
  local after_reopen = #state.execs
  old_current.callback("Old Speakers\n", 0)
  old_list.callback("Old Speakers\n", 0)
  expect(#state.execs == after_reopen and state.objects["volume.device.0"] == nil, "reopening accepted an old session query")
  mid_current.callback("Speakers\n", 0)
  close_devices()

  -- List query completing before current-device query still highlights properly.
  local current_query, list_query = open_devices()
  local begins_before_devices = state.begin_configs
  list_query.callback("Speakers\nHeadphones\n", 0)
  expect(state.objects["volume.device.0"] == nil, "devices rendered before current-device query finished")
  current_query.callback("Headphones\n", 0)
  expect(state.begin_configs == begins_before_devices + 1 and state.end_configs == begins_before_devices + 1, "device items were not added in one transaction")
  expect(state.objects["volume.device.1"].properties.label.color == "white", "current device is not highlighted")
  mid_list.callback("Detached Device\n", 0)
  expect(state.objects["volume.device.0"].properties.label.string == "Speakers", "old device list replaced the current session")
  expect(state.objects["volume.device.1"].properties.label.string == "Headphones", "old list removed the current device")

  close_devices()
  expect(state.objects["volume.device.0"] == nil and state.objects["volume.device.1"] == nil, "closing did not remove device items")
  removed_before = #state.removed
  close_devices()
  expect(#state.removed == removed_before, "a second bar exit removed again")
  current_query, list_query = open_devices()
  current_query.callback("Speakers", 0)
  list_query.callback("Speakers\n", 0)
  expect(state.objects["volume.device.0"].properties.label.color == "white", "current device without trailing newline is not highlighted")
  expect(state.objects["volume.device.1"] == nil, "shorter list retained a disconnected device")

  close_devices()
  current_query, list_query = open_devices()
  current_query.callback("Speakers\n", 0)
  close_devices()
  list_query.callback("Speakers\nDetached Device\n", 0)
  expect(state.objects["volume.device.0"] == nil, "late list callback populated a closed popup")

  current_query, list_query = open_devices()
  local before_failure = #state.execs
  current_query.callback("Error finding device\n", 1)
  list_query.callback("Speakers\n", 0)
  expect(#state.execs == before_failure and state.objects["volume.device.0"] == nil, "failed current-device query rendered devices")
  close_devices()
  current_query, list_query = open_devices()
  current_query.callback("Speakers\n", 0)
  list_query.callback("Error listing devices\n", 1)
  expect(state.objects["volume.device.0"] == nil, "failed device query rendered its error as a device")
  close_devices()

  -- Empty device output must not open an empty config transaction.
  local begins_before_zero_devices = state.begin_configs
  current_query, list_query = open_devices()
  current_query.callback("Speakers\n", 0)
  list_query.callback("\n", 0)
  expect(state.objects["volume.device.0"] == nil, "empty device list added an item")
  expect(state.begin_configs == begins_before_zero_devices, "zero devices opened an empty config transaction")
  close_devices()

  -- Scroll steps keep one aerospace volume command in flight; later steps
  -- coalesce into the latest rounded integer target, clamped to 0-100.
  state.emit_object("widgets.volume1", "volume_change", { INFO = "50" })
  local before_scroll = #state.execs
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "1" } })
  expect(#state.execs == before_scroll + 1, "scroll did not start a volume update")
  local first_step = state.execs[#state.execs]
  expect(
    first_step.command == "/opt/homebrew/bin/aerospace volume set 60 --no-gui",
    "scroll target is wrong: " .. first_step.command
  )
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "1" } })
  state.emit_object("widgets.volume1", "mouse.scrolled", { INFO = { delta = "-1", modifier = "ctrl" } })
  expect(#state.execs == before_scroll + 1, "scroll steps ran concurrently")
  first_step.callback("", 0)
  expect(#state.execs == before_scroll + 2, "coalesced scroll steps were not applied")
  expect(
    state.execs[#state.execs].command == "/opt/homebrew/bin/aerospace volume set 69 --no-gui",
    "coalesced target is wrong: " .. state.execs[#state.execs].command
  )
  state.execs[#state.execs].callback("", 0)
  expect(#state.execs == before_scroll + 2, "idle scroll chain ran another command")

  -- Smooth trackpad fractional deltas accumulate across sub-0.5% ticks without
  -- spawning redundant aerospace calls until the rounded integer changes.
  state.emit_object("widgets.volume1", "volume_change", { INFO = "50" })
  local before_sub_half = #state.execs
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.02" } })
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.02" } })
  expect(#state.execs == before_sub_half, "sub-0.5% scroll ticks spawned no-op aerospace volume set 50")
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.02" } })
  expect(#state.execs == before_sub_half + 1, "accumulated fractional scroll did not cross 0.5% threshold")
  local sub_half_step = state.execs[#state.execs]
  expect(
    sub_half_step.command == "/opt/homebrew/bin/aerospace volume set 51 --no-gui",
    "accumulated sub-0.5% target is wrong: " .. sub_half_step.command
  )
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.02" } })
  sub_half_step.callback("", 0)
  expect(#state.execs == before_sub_half + 1, "in-flight sub-0.5% remainder spawned duplicate set 51")
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.05" } })
  expect(#state.execs == before_sub_half + 1, "post-flight sub-0.5% remainder was lost or spawned duplicate set 51")
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.03" } })
  expect(#state.execs == before_sub_half + 2, "preserved fractional remainder did not accumulate to 52")
  expect(
    state.execs[#state.execs].command == "/opt/homebrew/bin/aerospace volume set 52 --no-gui",
    "preserved remainder target is wrong: " .. state.execs[#state.execs].command
  )
  state.execs[#state.execs].callback("", 0)

  state.emit_object("widgets.volume1", "volume_change", { INFO = "50" })
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.06" } })
  local smooth_step = state.execs[#state.execs]
  expect(
    smooth_step.command == "/opt/homebrew/bin/aerospace volume set 51 --no-gui",
    "fractional scroll target was not rounded to integer: " .. smooth_step.command
  )
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.06" } })
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.06" } })
  smooth_step.callback("", 0)
  expect(
    state.execs[#state.execs].command == "/opt/homebrew/bin/aerospace volume set 52 --no-gui",
    "coalesced fractional scroll target was not rounded to integer: " .. state.execs[#state.execs].command
  )
  state.execs[#state.execs].callback("", 0)

  state.emit_object("widgets.volume1", "volume_change", { INFO = "95" })
  local before_upper_clamp = #state.execs
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "3" } })
  expect(
    state.execs[#state.execs].command == "/opt/homebrew/bin/aerospace volume set 100 --no-gui",
    "scroll target is not clamped"
  )
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "3" } })
  state.execs[#state.execs].callback("", 0)
  expect(#state.execs == before_upper_clamp + 1, "in-flight scroll clamped at 100% spawned duplicate set 100")
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "1" } })
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "0.04" } })
  expect(#state.execs == before_upper_clamp + 1, "idle scroll clamped at 100% spawned no-op set 100")
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "-1", modifier = "ctrl" } })
  expect(
    state.execs[#state.execs].command == "/opt/homebrew/bin/aerospace volume set 99 --no-gui",
    "scroll after a clamp did not continue from the applied level"
  )
  state.execs[#state.execs].callback("", 0)

  state.emit_object("widgets.volume1", "volume_change", { INFO = "5" })
  local before_lower_clamp = #state.execs
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "-3" } })
  expect(
    state.execs[#state.execs].command == "/opt/homebrew/bin/aerospace volume set 0 --no-gui",
    "lower scroll target is not clamped to 0"
  )
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "-2" } })
  state.execs[#state.execs].callback("", 0)
  expect(#state.execs == before_lower_clamp + 1, "in-flight scroll clamped at 0% spawned duplicate set 0")
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "-1" } })
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "-0.04" } })
  expect(#state.execs == before_lower_clamp + 1, "idle scroll clamped at 0% spawned no-op set 0")
  state.emit_object("widgets.volume2", "mouse.scrolled", { INFO = { delta = "1", modifier = "ctrl" } })
  expect(
    state.execs[#state.execs].command == "/opt/homebrew/bin/aerospace volume set 1 --no-gui",
    "scroll up from 0% did not apply 1%"
  )
  state.execs[#state.execs].callback("", 0)
  expect(state.begin_configs == state.end_configs and state.config_depth == 0, "unbalanced volume config transactions")
end

local function test_calendar()
  local _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/calendar.lua")
  local calendar = find_object(state, function(object) return object.properties.click_script == "open -a 'Calendar'" end)
  expect(calendar, "calendar item is missing")
  expect(calendar.properties.updates == true, "calendar must keep updates enabled for fullscreen wake")
  expect(calendar.properties.icon.string == nil, "calendar rendered before its first update")

  expect(calendar.properties.update_freq == nil and state.subscriptions.routine == nil, "calendar still polls on routine")

  state.emit("forced")
  expect(tostring(calendar.properties.icon):match("^%a+%. %d%d %a+%.$") ~= nil, "calendar date format is wrong")
  expect(tostring(calendar.properties.label):match("^%d%d:%d%d$") ~= nil, "calendar time format is wrong")

  -- The clock re-arms itself for the next minute boundary; a restart on wake
  -- ends the previous chain so a late timer cannot start a second one.
  expect(#state.delays == 1, "forced did not arm the minute timer")
  local seconds = state.delay_seconds[1]
  expect(math.type(seconds) == "integer" and seconds >= 1 and seconds <= 60, "minute timer is not aligned to the boundary")
  state.delays[1]()
  expect(#state.delays == 2, "minute tick did not re-arm the timer")
  state.emit_while_hidden("system_woke")
  expect(#state.delays == 3, "fullscreen wake did not restart the clock")
  local sets = calendar.set_count
  state.delays[2]()
  expect(#state.delays == 3 and calendar.set_count == sets, "stale minute timer kept ticking")
  state.delays[3]()
  expect(#state.delays == 4 and calendar.set_count == sets + 1, "current minute timer stopped ticking")
end

local function test_items_init()
  local item_modules = {
    "items.apple",
    "items.menus",
    "items.spaces",
    "items.front_app",
    "items.calendar",
    "items.widgets.battery",
    "items.widgets.volume",
  }
  local real_open = io.open
  local real_execute = os.execute
  local real_path = package.path
  local expected_menus_path = os.getenv("HOME") .. "/.local/libexec/sketchybar/menus"

  local function reset_item_modules()
    for _, name in ipairs(item_modules) do
      package.loaded[name] = nil
    end
  end

  local ok, err = pcall(function()
    package.path = sketchybar_root .. "/?.lua;" .. sketchybar_root .. "/?/init.lua;" .. real_path
    os.execute = function()
      error("items/init.lua forked a shell via os.execute")
    end

    local closed = false
    local opened_mode
    io.open = function(path, mode)
      if path == expected_menus_path then
        opened_mode = mode
        return {
          close = function() closed = true end,
        }
      end
      return real_open(path, mode)
    end
    reset_item_modules()
    local sbar, state = fake_sbar()
    sbar.begin_config()
    dofile(sketchybar_root .. "/items/init.lua")
    sbar.end_config()
    expect(opened_mode == "rb", "items/init.lua did not probe menus helper in rb mode")
    expect(closed, "items/init.lua did not close the menus file handle")
    expect(state.objects["menu.1"] ~= nil, "items/init.lua skipped menus when helper exists")
    expect(
      find_object(state, function(object)
        return object.properties.click_script == "$HOME/.local/libexec/sketchybar/menus -s 0"
      end) ~= nil,
      "items/init.lua skipped apple item when helper exists"
    )
    expect(state.objects["space.1"] ~= nil and state.objects["front_app"] ~= nil, "items/init.lua missed core items")

    io.open = function(path, mode)
      if path == expected_menus_path then return nil end
      return real_open(path, mode)
    end
    reset_item_modules()
    sbar, state = fake_sbar()
    sbar.begin_config()
    dofile(sketchybar_root .. "/items/init.lua")
    sbar.end_config()
    expect(state.objects["menu.1"] == nil, "items/init.lua loaded menus when helper is absent")
    expect(
      find_object(state, function(object)
        return object.properties.click_script == "$HOME/.local/libexec/sketchybar/menus -s 0"
      end) == nil,
      "items/init.lua loaded apple item when helper is absent"
    )
    expect(state.objects["space.1"] ~= nil and state.objects["front_app"] ~= nil, "items/init.lua missed core items without menus")
  end)

  reset_item_modules()
  io.open = real_open
  os.execute = real_execute
  package.path = real_path
  if not ok then error(err, 0) end
end

local function test_spaces_nil_fields_do_not_deadlock()
  local _, state = fake_sbar()
  dofile(sketchybar_root .. "/items/spaces.lua")

  local missing_display_startup = workspace_rows(true, "2")
  missing_display_startup[4]["monitor-appkit-nsscreen-screens-id"] = nil
  table.insert(missing_display_startup, "malformed-row")

  state.emit("forced")
  complete_full(state, missing_display_startup, { { workspace = "1", ["app-name"] = "Safari" } })
  expect(#state.delays == 1 and state.delay_seconds[1] == 1, "nil display at startup did not schedule a retry")

  state.delays[1]()
  expect(#state.execs == 2, "nil display at startup stranded full_refresh_running")
  complete_full(state, workspace_rows(true, "2"), {
    "malformed-window-row",
    { workspace = "1" },
    { workspace = "1", ["app-name"] = "" },
    { workspace = "1", ["app-name"] = "Safari" },
  })
  expect(state.objects["space.1"].properties.label.string == "S", "nil app-name broke valid window icons")
  expect(state.objects["space.2"].properties.icon.highlight == true, "recovery after nil startup display failed")

  -- A transient nil display while another full refresh is queued must preserve
  -- last-good state, finish cleanly, and flush the queued refresh immediately.
  local missing_display_cached = workspace_rows(false, "3")
  missing_display_cached[7]["monitor-appkit-nsscreen-screens-id"] = nil
  local before_transient = #state.execs
  state.emit("display_change")
  state.emit("forced")
  expect(#state.execs == before_transient + 1, "overlapping full refresh did not wait in queue")
  complete_full(state, missing_display_cached, { { workspace = "1", ["app-name"] = "kitty" } })
  expect(state.objects["space.1"].properties.display == 1, "nil display overwrote last-good display")
  expect(state.objects["space.1"].properties.label.string == "S", "nil display applied partial windows")
  expect(#state.execs == before_transient + 2, "transient nil display deadlocked queued forced refresh")

  complete_full(state, workspace_rows(false, "3"), {
    { workspace = "1" },
    { workspace = "1", ["app-name"] = "kitty" },
  })
  expect(state.objects["space.1"].properties.display == 2, "flushed forced refresh did not update display")
  expect(state.objects["space.1"].properties.label.string == "K", "flushed forced refresh did not update icons")
  expect(state.objects["space.3"].properties.icon.highlight == true, "flushed forced refresh did not update focus")

  local before_windows_only = #state.execs
  state.emit("aerospace_windows_change")
  expect(#state.execs == before_windows_only + 1, "windows-only refresh did not start")
  complete_windows(state, {
    { workspace = "3" },
    { workspace = "3", ["app-name"] = "Arc" },
  })
  expect(state.objects["space.3"].properties.label.string == "A", "windows-only refresh failed around nil app-name")

  local before_final_forced = #state.execs
  state.emit("forced")
  expect(#state.execs == before_final_forced + 1, "nil app-name in windows-only refresh deadlocked subsequent forced refresh")
  complete_full(state, workspace_rows(true, "3"), { { workspace = "3", ["app-name"] = "Arc" } })
  expect(state.begin_configs == state.end_configs and state.config_depth == 0, "unbalanced config transactions after nil-field recovery")
end

test_items_init()
test_spaces()
test_space_visibility()
test_spaces_startup_retry()
test_spaces_nil_fields_do_not_deadlock()
test_menus()
test_focus_refresh()
test_space_batching_and_minimal_sets()
test_battery()
test_volume()
test_calendar()
print("SketchyBar runtime fixtures passed.")
