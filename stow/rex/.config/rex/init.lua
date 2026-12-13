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
-- Directories are listed through the focused terminal, so a session on another
-- host lists that host's projects.
local project_roots = { "~/personal", "~/work", "~/rebelscan", "~/notes", "~/sagex3", "~/x3/*" }

-- The subdirectories of path on the terminal's machine, as absolute paths,
-- skipping links and .git like the script's fd. Nil when path isn't readable.
local function list_dirs(block_id, path)
  local r = rex.block.call(terminal, "list_dir", { block_id = block_id, path = path })
  if r == nil or r.status ~= "ok" then return nil, r and r.home end
  local dirs = {}
  for _, e in ipairs(r.entries or {}) do
    if not e.symlink and e.name ~= ".git" then dirs[#dirs + 1] = r.path .. "/" .. e.name end
  end
  return dirs, r.home
end

local function list_projects(block_id)
  local roots = project_roots
  local env_roots = os.getenv("REX_PROJECT_ROOTS")
  if env_roots ~= nil and env_roots ~= "" then
    roots = {}
    for root in env_roots:gmatch("[^:]+") do roots[#roots + 1] = root end
  end

  local home = ""
  local seen, projects = {}, {}
  local function add_children(dir)
    local dirs, h = list_dirs(block_id, dir)
    if h ~= nil and h ~= "" then home = h end
    for _, project in ipairs(dirs or {}) do
      if not seen[project] then
        seen[project] = true
        projects[#projects + 1] = project
      end
    end
  end
  for _, root in ipairs(roots) do
    local parent = root:match("^(.*)/%*$")
    if parent ~= nil then
      for _, dir in ipairs((list_dirs(block_id, parent)) or {}) do add_children(dir) end
    else
      add_children(root)
    end
  end
  table.sort(projects)
  return projects, home
end

-- Shows a session in the app that ran the action. A queued session.select
-- looks the ID up on this machine's server, so for a session on another host,
-- ask that host's server to have the app's client there select it, as the
-- rex-sessionizer script does.
local function select_session(ctx, session_id)
  if ctx.server == nil then
    rex.client.queue("session.select", { session_id = session_id })
    return
  end
  local list, err = rex.call("client.list", {})
  if err ~= nil then error(err, 0) end
  local client, newest = nil, ""
  for _, c in ipairs(list.clients or {}) do
    if c.info ~= nil and c.info.kind == "app" then
      for _, id in ipairs(c.session_ids or {}) do
        if id == ctx.session_id and (c.connected_at or "") >= newest then
          client, newest = c.client_id, c.connected_at or ""
        end
      end
    end
  end
  if client == nil then error("sessionizer: no app on the session's host shows this session", 0) end
  local _, perr = rex.call("client.perform", {
    client_id = client,
    action    = "session.select",
    args      = { session_id = session_id },
    origin    = ctx.origin,
  })
  if perr ~= nil then error("sessionizer: could not switch to the session: " .. perr, 0) end
end

-- The same native picker in the command palette, instead of fzf in a layer.
-- Projects come from the focused terminal's host, and rex.call goes to the
-- session's server, so a new session opens on that host in that path.
rex.action{
  name  = "sessionizer_pick",
  title = "Open Project…",
  keywords = "project session sessionizer",
  run   = function(ctx, args)
    -- Without a focused terminal there is no host to list projects on.
    if ctx.block_id == nil then return toggle_sessionizer_layer(ctx) end
    local projects, home = list_projects(ctx.block_id)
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

    local items = {}
    for _, path in ipairs(projects) do
      local parent = path:match("^(.*)/[^/]+$")
      if home ~= "" and parent:sub(1, #home + 1) == home .. "/" then parent = "~" .. parent:sub(#home + 1) end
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
    select_session(ctx, session_id)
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
