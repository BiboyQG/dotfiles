local colors = require("colors")
local icons = require("icons")
local settings = require("settings")
local app_icons = require("helpers.app_icons")

local menus_state = package.loaded["items.menus_state"]
local menus_enabled = menus_state == nil or menus_state.enabled ~= false

local spaces = {}
local space_brackets = {}
local space_paddings = {}
local workspace_names = { "1", "2", "3", "4", "5", "6", "7", "8", "9", "10" }
local known_workspaces = {}
local workspace_available = {}
local focus_revision = 0
local focused_workspace
local spaces_mode_visible = true
local full_refresh_running = false
local full_refresh_started_at = 0
local refresh_run_id = 0
local full_refresh_pending = false
local pending_windows_only = true
local window_retry_pending = false
local focus_cooldown_active = false
local focus_refresh_pending = false
local focus_cooldown_revision = 0
local cached_workspaces
local rendered = {}
local startup_retry_scheduled = false
local startup_retries = 0

for index, workspace in ipairs(workspace_names) do
  known_workspaces[workspace] = true
  workspace_available[workspace] = index <= 6
end

sbar.add("event", "aerospace_workspace_change")
sbar.add("event", "aerospace_windows_change")
if menus_enabled then
  sbar.add("event", "swap_menus_and_spaces")
end

local function workspace_drawing(workspace)
  return spaces_mode_visible
    and (workspace_available[workspace] or workspace == focused_workspace)
end

local function update_workspace_drawing(workspace)
  local drawing = workspace_drawing(workspace)
  if rendered[workspace] then
    if rendered[workspace].drawing == drawing then return end
    rendered[workspace].drawing = drawing
  end
  spaces[workspace]:set({ drawing = drawing })
  space_brackets[workspace]:set({ drawing = drawing })
  space_paddings[workspace]:set({ drawing = drawing })
end

local function set_selected(workspace, selected, open_config)
  local drawing = workspace_drawing(workspace)
  local previous = rendered[workspace]
  local drawing_changed = not previous or previous.drawing ~= drawing
  if previous then
    if previous.selected == selected and not drawing_changed then return end
    previous.selected = selected
    previous.drawing = drawing
  end
  if open_config then open_config() end
  spaces[workspace]:set({
    drawing = drawing,
    icon = { highlight = selected },
    label = { highlight = selected },
    background = { border_color = selected and colors.black or colors.bg2 },
  })
  space_brackets[workspace]:set({
    drawing = drawing,
    background = { border_color = selected and colors.grey or colors.bg2 },
  })
  if drawing_changed then
    space_paddings[workspace]:set({ drawing = drawing })
  end
end

local function parse_workspaces(rows)
  if type(rows) ~= "table" then return nil end
  local displays = {}
  local display_ids = {}
  local found = 0
  local focused

  for _, row in ipairs(rows) do
    if type(row) == "table" then
      local workspace = row.workspace
      local display = row["monitor-appkit-nsscreen-screens-id"]
      if display ~= nil then
        display_ids[display] = true
      end
      if known_workspaces[workspace] and display ~= nil then
        if not displays[workspace] then found = found + 1 end
        displays[workspace] = display
        if row["workspace-is-focused"] then focused = workspace end
      end
    end
  end

  if found ~= #workspace_names then return nil end
  local display_count = 0
  for _ in pairs(display_ids) do display_count = display_count + 1 end
  return displays, focused, display_count
end

local function parse_windows(rows)
  if type(rows) ~= "table" then return nil end
  local icons_by_workspace = {}
  local seen_apps_by_workspace = {}

  for _, workspace in ipairs(workspace_names) do
    icons_by_workspace[workspace] = {}
    seen_apps_by_workspace[workspace] = {}
  end

  for _, row in ipairs(rows) do
    if type(row) == "table" then
      local workspace = row.workspace
      local app = row["app-name"]
      if known_workspaces[workspace] and type(app) == "string" and app ~= ""
        and not seen_apps_by_workspace[workspace][app] then
        seen_apps_by_workspace[workspace][app] = true
        table.insert(icons_by_workspace[workspace], app_icons[app] or app_icons.Default)
      end
    end
  end

  return icons_by_workspace
end

local update_spaces
local full_refresh_command = [[/opt/homebrew/bin/aerospace eval "echo -- '{\"workspaces\":' && list-workspaces --all --format '%{workspace} %{workspace-is-focused} %{monitor-appkit-nsscreen-screens-id}' --json && echo -- ',\"windows\":' && list-windows --all --format '%{workspace} %{app-name}' --json && echo -- '}'"]]
local windows_refresh_command = "/opt/homebrew/bin/aerospace list-windows --all --format '%{workspace} %{app-name}' --json"

-- At login AeroSpace and the bar start in no defined order, so the first
-- queries can fail with a refused connection and nothing else would refresh
-- the bar until the next workspace event. Retry every second until the first
-- topology query succeeds, bounded so a missing AeroSpace stops costing runs.
local function schedule_startup_retry()
  if cached_workspaces ~= nil or startup_retry_scheduled or startup_retries >= 30 then return end
  startup_retry_scheduled = true
  startup_retries = startup_retries + 1
  sbar.delay(1, function()
    startup_retry_scheduled = false
    update_spaces()
  end)
end

update_spaces = function(windows_only)
  windows_only = windows_only == true and cached_workspaces ~= nil
  if full_refresh_running then
    if os.time() - full_refresh_started_at < 65 then
      full_refresh_pending = true
      pending_windows_only = pending_windows_only and windows_only
      return
    end
    windows_only = false
    full_refresh_pending = false
    pending_windows_only = true
  end

  full_refresh_running = true
  full_refresh_started_at = os.time()
  refresh_run_id = refresh_run_id + 1
  local run_id = refresh_run_id
  local current_focus_revision = focus_revision

  local function finish()
    if run_id ~= refresh_run_id then return end
    full_refresh_running = false
    if full_refresh_pending then
      full_refresh_pending = false
      local only_windows = pending_windows_only
      pending_windows_only = true
      update_spaces(only_windows)
    end
  end

  local command = windows_only and windows_refresh_command or full_refresh_command
  if cached_workspaces == nil then
    command = command .. " 2>/dev/null"
  end

  sbar.exec(
    command,
    function(result, exit_code)
      if run_id ~= refresh_run_id then return end
      if exit_code ~= 0 or type(result) ~= "table" then
        schedule_startup_retry()
        finish()
        return
      end

      local workspace_displays, queried_focus, display_count, windows_output
      if windows_only then
        workspace_displays = cached_workspaces.displays
        display_count = cached_workspaces.display_count
        windows_output = result
      else
        workspace_displays, queried_focus, display_count = parse_workspaces(result.workspaces)
        windows_output = result.windows
      end
      local icons_by_workspace = parse_windows(windows_output)
      if not workspace_displays or not icons_by_workspace then
        schedule_startup_retry()
        finish()
        return
      end

      local selected_workspace = queried_focus
      if windows_only or focus_revision ~= current_focus_revision then
        selected_workspace = focused_workspace
      end
      focused_workspace = selected_workspace
      if not windows_only then
        cached_workspaces = {
          displays = workspace_displays,
          display_count = display_count,
        }
      end

      local config_opened = false
      for index, workspace in ipairs(workspace_names) do
        local display = workspace_displays[workspace]
        local has_windows = #icons_by_workspace[workspace] > 0
        local available = display_count > 1 or index <= 6 or has_windows
        local selected = workspace == selected_workspace
        local icon_line = has_windows and table.concat(icons_by_workspace[workspace]) or " —"
        workspace_available[workspace] = available
        local drawing = spaces_mode_visible and (available or selected)
        local previous = rendered[workspace]
        if not previous or previous.display ~= display or previous.drawing ~= drawing
          or previous.selected ~= selected or previous.icon_line ~= icon_line then
          if not config_opened then
            sbar.begin_config()
            config_opened = true
          end
          rendered[workspace] = {
            display = display, drawing = drawing, selected = selected, icon_line = icon_line,
          }
          spaces[workspace]:set({
            display = display,
            drawing = drawing,
            icon = { highlight = selected },
            label = {
              string = icon_line,
              highlight = selected,
            },
            background = { border_color = selected and colors.black or colors.bg2 },
          })
          if not previous or previous.display ~= display or previous.drawing ~= drawing
            or previous.selected ~= selected then
            space_brackets[workspace]:set({
              display = display,
              drawing = drawing,
              background = { border_color = selected and colors.grey or colors.bg2 },
            })
          end
          if not previous or previous.display ~= display or previous.drawing ~= drawing then
            space_paddings[workspace]:set({
              display = display,
              drawing = drawing,
            })
          end
        end
      end
      if config_opened then sbar.end_config() end
      finish()
    end
  )
end

-- Run the first focus refresh immediately, then coalesce follow-up events into
-- one trailing windows-only refresh per cooldown window unless bypassed.
local function start_focus_cooldown()
  focus_cooldown_active = true
  focus_cooldown_revision = focus_cooldown_revision + 1
  local revision = focus_cooldown_revision
  sbar.delay(0.1, function()
    if revision ~= focus_cooldown_revision then return end
    focus_cooldown_active = false
    if window_retry_pending or focus_refresh_pending then
      window_retry_pending = false
      focus_refresh_pending = false
      update_spaces(true)
      start_focus_cooldown()
    end
  end)
end

local function update_aerospace_windows(env)
  if env and env.FULL == "1" then
    focus_refresh_pending = false
    update_spaces(false)
    start_focus_cooldown()
    return
  end
  if env and env.IMMEDIATE == "1" then
    focus_refresh_pending = false
    update_spaces(true)
    start_focus_cooldown()
    return
  end
  if focus_cooldown_active then
    focus_refresh_pending = true
    return
  end
  update_spaces(true)
  start_focus_cooldown()
end

local function update_space_windows()
  focus_refresh_pending = false
  window_retry_pending = true
  update_spaces(true)
  start_focus_cooldown()
end

local function update_workspace_focus(env)
  local raw_focused = env and env.FOCUSED
  if type(raw_focused) ~= "string" or raw_focused == "" then return end

  local next_workspace = known_workspaces[raw_focused] and raw_focused or nil
  local old_focused = focused_workspace
  local previous_workspace = known_workspaces[env.PREV] and env.PREV or old_focused

  focus_revision = focus_revision + 1
  focused_workspace = next_workspace

  local config_opened = false
  local function open_config()
    if not config_opened then
      sbar.begin_config()
      config_opened = true
    end
  end
  if old_focused and old_focused ~= next_workspace then
    set_selected(old_focused, false, open_config)
  end
  if previous_workspace and previous_workspace ~= next_workspace and previous_workspace ~= old_focused then
    set_selected(previous_workspace, false, open_config)
  end
  if next_workspace then
    set_selected(next_workspace, true, open_config)
  end
  if config_opened then sbar.end_config() end
end

for index, workspace in ipairs(workspace_names) do
  local space = sbar.add("item", "space." .. workspace, {
    position = "left",
    display = 1,
    drawing = index <= 6,
    icon = {
      font = { family = settings.font.numbers },
      string = workspace,
      padding_left = 15,
      padding_right = 8,
      highlight_color = colors.red,
    },
    label = {
      string = " —",
      padding_right = 20,
      color = colors.grey,
      highlight_color = colors.white,
      font = "sketchybar-app-font:Regular:16.0",
      y_offset = -1,
    },
    padding_right = 1,
    padding_left = 1,
    background = {
      color = colors.bg1,
      border_width = 1,
      height = 26,
      border_color = colors.bg2,
    },
  })

  spaces[workspace] = space
  rendered[workspace] = {
    display = 1,
    drawing = index <= 6,
    selected = false,
    icon_line = " —",
  }

  local space_bracket = sbar.add("bracket", { space.name }, {
    display = 1,
    drawing = index <= 6,
    background = {
      color = colors.transparent,
      border_color = colors.bg2,
      height = 28,
      border_width = 2
    }
  })

  space_brackets[workspace] = space_bracket

  space_paddings[workspace] = sbar.add("item", "space.padding." .. workspace, {
    position = "left",
    display = 1,
    drawing = index <= 6,
    width = settings.group_paddings,
  })

  space:subscribe("mouse.clicked", function(env)
    if workspace == focused_workspace then return end
    if env.BUTTON == "right" then
      sbar.exec(
        "/opt/homebrew/bin/aerospace move-node-to-workspace --focus-follows-window --fail-if-noop " .. workspace,
        function(_, exit_code)
          if exit_code == 0 then
            focus_refresh_pending = false
            update_spaces(true)
            start_focus_cooldown()
          end
        end
      )
    else
      sbar.exec("/opt/homebrew/bin/aerospace workspace " .. workspace)
    end
  end)
end

local space_window_observer = sbar.add("item", {
  drawing = false,
  updates = true,
})

space_window_observer:subscribe({
  "display_change",
  "forced",
  "system_woke",
}, update_spaces)
space_window_observer:subscribe("aerospace_windows_change", update_aerospace_windows)
space_window_observer:subscribe("space_windows_change", update_space_windows)
space_window_observer:subscribe("aerospace_workspace_change", update_workspace_focus)

if menus_enabled then
  local spaces_indicator = sbar.add("item", {
    updates = true,
    padding_left = -3,
    padding_right = 0,
    icon = {
      padding_left = 8,
      padding_right = 9,
      color = colors.grey,
      string = icons.switch.on,
    },
    label = {
      width = 0,
      padding_left = 0,
      padding_right = 8,
      string = "Spaces",
      color = colors.bg1,
    },
    background = {
      color = colors.with_alpha(colors.grey, 0.0),
      border_color = colors.with_alpha(colors.bg1, 0.0),
    }
  })

  spaces_indicator:subscribe("swap_menus_and_spaces", function()
    spaces_mode_visible = not spaces_mode_visible
    sbar.begin_config()
    spaces_indicator:set({
      icon = spaces_mode_visible and icons.switch.on or icons.switch.off
    })
    for _, workspace in ipairs(workspace_names) do
      update_workspace_drawing(workspace)
    end
    sbar.end_config()
  end)

  spaces_indicator:subscribe("mouse.entered", function()
    sbar.animate("tanh", 30, function()
      spaces_indicator:set({
        background = {
          color = { alpha = 1.0 },
          border_color = { alpha = 1.0 },
        },
        icon = { color = colors.bg1 },
        label = { width = "dynamic" }
      })
    end)
  end)

  spaces_indicator:subscribe("mouse.exited", function()
    sbar.animate("tanh", 30, function()
      spaces_indicator:set({
        background = {
          color = { alpha = 0.0 },
          border_color = { alpha = 0.0 },
        },
        icon = { color = colors.grey },
        label = { width = 0, }
      })
    end)
  end)

  spaces_indicator:subscribe("mouse.clicked", function()
    sbar.trigger("swap_menus_and_spaces")
  end)
end
