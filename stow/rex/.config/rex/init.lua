local terminal = "com.superlogical.terminal"
local shell = terminal .. ".shell"

-- The directory of the focused terminal: the one it reported, or else its
-- foreground program's.
local function block_cwd(block_id)
  if block_id == nil then return nil end
  local pwd = rex.block.call(terminal, "pwd", { block_id = block_id })
  if pwd ~= nil and pwd.path ~= nil and pwd.path ~= "" then return pwd.path end
  local process = rex.block.call(terminal, "process", { block_id = block_id })
  if process ~= nil and process.foreground ~= nil then return process.foreground.cwd end
  return nil
end

local sessionizer_label = "rex-sessionizer"

-- The floating layer holding an open sessionizer picker, if any.
local function sessionizer_layer()
  local view = rex.session.view{}
  if view == nil then return nil end
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.label == sessionizer_label then return layer.layer_id end
      end
    end
  end
  return nil
end

-- Opens the fzf sessionizer in a floating pane, or closes the open one.
local function toggle_sessionizer_layer(ctx)
  local open = sessionizer_layer()
  if open ~= nil then
    local _, err = rex.session.close_layer{ layer_id = open }
    if err ~= nil then error(err, 0) end
    return
  end

  -- $HOME expands in the pane, which may be on a remote host.
  local command = { "sh", "-c", 'exec "$HOME/.local/bin/rex-sessionizer"' }
  -- Switch sessions in the app that opened the picker.
  if ctx.client_id ~= nil then
    table.insert(command, 1, "REX_CLIENT=" .. ctx.client_id)
    table.insert(command, 1, "env")
  end

  local _, err = rex.session.new_layer{
    bounds = { 0.1, 0.15, 0.8, 0.7 },
    layout = rex.layout.block{
      flavor  = shell,
      label   = sessionizer_label,
      options = { command = command },
    },
    focus = true,
  }
  if err ~= nil then error(err, 0) end
end

rex.action{
  name  = "sessionizer",
  title = "Open Project Sessionizer",
  keywords = "project session",
  run   = function(ctx, args) toggle_sessionizer_layer(ctx) end,
}

-- Lists each project directory one level below the roots, as the
-- rex-sessionizer script does. Roots come from REX_PROJECT_ROOTS (colon
-- separated); a root ending in /* stands for each directory inside it.
local project_roots = { "~/personal", "~/work", "~/rebelscan", "~/notes", "~/sagex3", "~/x3/*" }
local find_projects = [==[
for root do
  case $root in '~') root=$HOME ;; '~/'*) root=$HOME/${root#\~/} ;; esac
  case $root in
    */\*) for m in "${root%/\*}"/*; do [ -d "$m" ] && (cd "$m" && pwd -P); done ;;
    *) [ -d "$root" ] && (cd "$root" && pwd -P) ;;
  esac
done | sort -u | while IFS= read -r r; do
  find "$r" -mindepth 1 -maxdepth 1 -type d ! -name .git
done | sort -u
]==]

local function list_projects()
  local roots = project_roots
  local env_roots = os.getenv("REX_PROJECT_ROOTS")
  if env_roots ~= nil and env_roots ~= "" then
    roots = {}
    for root in env_roots:gmatch("[^:]+") do roots[#roots + 1] = root end
  end
  local r, err = rex.exec({ "sh", "-c", find_projects, "sh", unpack(roots) })
  if r == nil then error(err, 0) end
  if not r.ok then error("finding projects: " .. r.stderr, 0) end
  local projects = {}
  for path in r.stdout:gmatch("[^\n]+") do projects[#projects + 1] = path end
  return projects
end

-- The same native picker in the command palette, instead of fzf in a layer.
-- rex.exec runs on the app's own machine, but rex.call goes to the session's
-- server. For a session on another server (ctx.server), the Mac's projects
-- don't exist there, so open the fzf picker on that host instead.
rex.action{
  name  = "sessionizer_pick",
  title = "Open Project…",
  keywords = "project session sessionizer",
  run   = function(ctx, args)
    if ctx.server ~= nil then return toggle_sessionizer_layer(ctx) end

    local projects = list_projects()
    if #projects == 0 then error("no project directories found", 0) end

    -- Sessions are matched by label, so a label must identify one project:
    -- the folder name, or parent/name when two projects share a folder name.
    local name_count = {}
    for _, path in ipairs(projects) do
      local name = path:match("[^/]+$")
      name_count[name] = (name_count[name] or 0) + 1
    end
    local function label_for(path)
      local parent, name = path:match("([^/]+)/([^/]+)$")
      if name_count[name] > 1 then return parent .. "/" .. name end
      return name
    end

    local list, err = rex.call("session.list", {})
    if err ~= nil then error(err, 0) end
    local session_ids = {}
    for _, s in ipairs(list.sessions or {}) do
      if s.label ~= "" and session_ids[s.label] == nil then session_ids[s.label] = s.session_id end
    end

    local home = os.getenv("HOME") or ""
    local items = {}
    for _, path in ipairs(projects) do
      local parent = path:match("^(.*)/[^/]+$")
      if parent:sub(1, #home + 1) == home .. "/" then parent = "~" .. parent:sub(#home + 1) end
      items[#items + 1] = {
        id       = path,
        title    = path:match("[^/]+$"),
        subtitle = parent,
        icon     = "folder",
        detail   = session_ids[label_for(path)] and "open" or nil,
      }
    end

    local project, why, detail = rex.ui.pick{
      title       = "Open project",
      placeholder = "Filter projects",
      confirm     = "Open",
      items       = items,
    }
    if project == nil then
      if why ~= "cancelled" then error("sessionizer: " .. why .. " " .. (detail or ""), 0) end
      return
    end

    local label = label_for(project)
    local session_id = session_ids[label]
    if session_id == nil then
      local created, err = rex.call("session.create", {
        label = label,
        initial_windows = {
          { layout = rex.layout.block{ flavor = shell, options = { cwd = project } } },
        },
      })
      if err ~= nil then error(err, 0) end
      session_id = created.session_id
    end
    rex.client.queue("session.select", { session_id = session_id })
  end,
}

rex.action{
  name  = "todo",
  title = "Open Project TODO",
  keywords = "todo nvim",
  run   = function(ctx, args)
    local _, err = rex.session.new_window{
      window_label = "TODO",
      layout = rex.layout.block{
        flavor  = shell,
        options = {
          command = { "sh", "-c", 'if [ -e TODO.md ]; then exec nvim TODO.md; else exec nvim "$HOME/todo.md"; fi' },
          cwd     = block_cwd(ctx.block_id),
        },
      },
      focus = true,
    }
    if err ~= nil then error(err, 0) end
  end,
}

rex.bind("ctrl+f", "sessionizer_pick")
rex.bind("ctrl+shift+f", "sessionizer")

-- tmux-style bindings behind Ctrl+B, matching the Herdr config.
local function bind(key, action, args)
  rex.bind("ctrl+b>" .. key, action, args)
end

-- Press Ctrl+B twice to send one to the terminal.
bind("ctrl+b", "pane.send_key", { key = "ctrl+b" })

bind("h", "pane.focus.left")
bind("j", "pane.focus.down")
bind("k", "pane.focus.up")
bind("l", "pane.focus.right")

bind("v", "pane.split.right")
bind("shift+5", "pane.split.right")
bind("-", "pane.split.down")
bind("shift+'", "pane.split.down")
bind("z", "pane.zoom")
bind("x", "pane.close")

bind("c", "client.tab.new")
bind("n", "client.tab.next")
bind("p", "client.tab.previous")
bind(",", "client.tab.rename")
for i = 1, 9 do
  bind(tostring(i), "client.tab.goto", { index = i })
end

bind("s", "session.switch")
bind("shift+4", "session.rename")
bind("shift+q", "session.close")
bind("shift+d", "todo")
bind("r", "client.config.reload")

rex.mode("resize", { exclusive = true })
bind("shift+r", "client.mode.enter", { name = "resize" })
for key, direction in pairs{ h = "left", j = "down", k = "up", l = "right" } do
  rex.bind("resize/" .. key, "pane.resize", { direction = direction })
  rex.bind("resize/" .. direction, "pane.resize", { direction = direction })
  rex.bind("resize/shift+" .. key, "pane.resize", { direction = direction, amount = 15 })
end
rex.bind("resize/=", "pane.balance")
rex.bind("resize/enter", "client.mode.exit")

-- Ghostty keybinds (stow/ghostty/.config/ghostty/config).
for _, direction in ipairs{ "left", "down", "up", "right" } do
  rex.bind("cmd+ctrl+shift+alt+" .. direction, "pane.resize", { direction = direction })
end
rex.bind("cmd+shift+h", "client.tab.previous")
rex.bind("cmd+shift+l", "client.tab.next")
