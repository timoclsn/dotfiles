local home = os.getenv 'HOME'
local shell = 'com.superlogical.terminal.shell'
local terminal_block = 'com.superlogical.terminal'
-- The Rex server runs with a minimal PATH, without Homebrew or ~/.local/bin.
local path = home .. '/.local/bin:/opt/homebrew/bin:' .. os.getenv 'PATH'
-- It does not have its own rex command on that PATH either.
local rex_command = home .. '/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex'

-- Rex API calls return a result or nil and an error message.
local function unwrap(result, err)
  if err ~= nil then
    error(err, 0)
  end
  return result
end

local function call(method, args)
  return unwrap(rex.call(method, args))
end

-- Calls a session method on the action's own session.
local function in_session(method, args)
  return unwrap(rex.session[method](args))
end

local function run(argv, opts)
  opts = opts or {}
  opts.env = { PATH = path }
  return unwrap(rex.exec(argv, opts))
end

-- rex.exec, and so every program an action starts, runs on the Mac where the
-- key was pressed. When Rex is used from another Mac, the project's files, git
-- and gh are on the server holding the pane, so that server runs the action
-- itself and the app on this Mac only receives what it asked for.
local function run_on_server(server, ctx, name, args)
  local pane = ctx.server == server
  local result = unwrap(rex.server(server).call('client.action', {
    action = name,
    args = next(args) and args or nil,
    origin = ctx.origin,
    session_id = pane and ctx.session_id or nil,
    block_id = pane and ctx.block_id or nil,
  }))
  return result.result
end

-- Like rex.action, but when the pane is on another server, that server runs
-- the action. For actions about the pane they run in.
local function host_action(def)
  local run_here = def.run
  def.run = function(ctx, args)
    if not ctx.server then
      return run_here(ctx, args)
    end
    return run_on_server(ctx.server, ctx, def.name, args)
  end
  rex.action(def)
end

local function trim(text)
  return (text:gsub('%s+$', ''))
end

local function terminal(cwd, command)
  return rex.layout.block { flavor = shell, options = { cwd = cwd, command = command } }
end

-- A floating layer running a command, closed when the command exits.
-- Returns the id of the new layer.
local function popup(options)
  local layer = in_session('new_layer', {
    bounds = options.bounds,
    focus = true,
    layout = rex.layout.block {
      flavor = shell,
      label = options.label,
      options = {
        cwd = options.cwd,
        command = options.command,
        exit = { on_completion = true, quick_exit_threshold_ms = 0 },
      },
    },
  })
  return layer.layer_id
end

-- The program in the foreground of the focused pane, if Rex can tell.
local function foreground(ctx)
  local process = rex.block.call(terminal_block, 'process', { block_id = ctx.block_id })
  return process and process.foreground
end

local function pane_dir(ctx)
  local program = foreground(ctx)
  if not (program and program.cwd) then
    error("Can't tell this pane's directory", 0)
  end
  return program.cwd
end

local function repo_dir(ctx)
  local dir = pane_dir(ctx)
  if not run({ 'git', 'rev-parse', '--is-inside-work-tree' }, { cwd = dir }).ok then
    error('Not in a git repository', 0)
  end
  return dir
end

-- Runs cc and keeps a fish shell open once it exits. The prompt is passed as
-- an argument, so quotes, newlines and '!' reach cc without any shell quoting.
-- Without a prompt it continues the project's last conversation, or starts a
-- new one when there is nothing to continue.
-- fish -c has no job control, which would keep cc in fish's own process group.
-- Rex would then see fish as the foreground program and not recognise the agent.
local function agent_command(prompt)
  local cc = prompt and 'cc $argv' or 'cc --continue; or cc'
  return { 'fish', '-ic', 'status job-control full; ' .. cc .. '; exec fish', '--', prompt }
end

-- Runs a shell command and keeps a fish shell open once it exits.
local function shell_command(command)
  return { 'fish', '-ic', 'status job-control full; ' .. command .. '; exec fish' }
end

local function find_session(label)
  for _, session in ipairs(call('session.list', {}).sessions or {}) do
    if session.label == label then
      return session.session_id
    end
  end
end

-- Sorts the sessions in the sidebar alphabetically by moving each one to the
-- end in order. Moving a session needs the connection attached to it.
local function sort_sessions()
  local sessions = call('session.list', {}).sessions
  table.sort(sessions, function(a, b)
    return a.label:lower() < b.label:lower()
  end)
  for _, session in ipairs(sessions) do
    call('session.attach', { session_id = session.session_id })
    call('session.move', { session_id = session.session_id })
  end
end

-- cc, and with a right command, that command in a pane next to it.
local function agent_layout(dir, prompt, right)
  local agent = terminal(dir, agent_command(prompt))
  if not right then
    return agent
  end
  return { split = { direction = 'horizontal', before = agent, after = terminal(dir, shell_command(right)) } }
end

local function create_session(label, dir, prompt, right)
  local session_id = call('session.create', {
    label = label,
    initial_windows = { { layout = agent_layout(dir, prompt, right) } },
  }).session_id
  sort_sessions()
  return session_id
end

-- The app that triggered the action. Otherwise it came from elsewhere, such
-- as the CLI, which has no app to update.
local function triggering_app(ctx)
  if not ctx.client_id then
    return nil
  end
  for _, client in ipairs(call('client.list', { kinds = { 'app' } }).clients) do
    if client.client_id == ctx.client_id then
      return client
    end
  end
end

local function from_app(ctx)
  return triggering_app(ctx) ~= nil
end

-- Whether that app is on another machine. The app on this Mac connects over a
-- unix socket, apps elsewhere connect over the network.
local function from_remote_app(ctx)
  local app = triggering_app(ctx)
  return app ~= nil and app.principal.transport ~= 'unix'
end

-- Asks the app that triggered the action to do one of its own actions. A
-- server that runs the action for an app on another Mac can't use the queue:
-- what it queues never arrives. It asks that app directly.
local function tell_app(ctx, name, args)
  if from_remote_app(ctx) then
    call('client.perform', { client_id = ctx.client_id, action = name, args = args })
    return
  end
  rex.client.queue(name, args)
end

-- The app tracks which session and tab it shows itself, so ask it to switch.
local function select_session(ctx, session_id, window_id)
  tell_app(ctx, 'session.select', { session_id = session_id, window_id = window_id })
end

-- Worktrees made by the `session` skill are named <repo>-w-<name>. They show
-- up as "<repo> <branch icon> <name>". The `session_label` action exposes this
-- mapping, so scripts like worktree-remove.ts never duplicate it.
local branch_icon = '\243\176\152\172' -- nf-md-source_branch, U+F062C

local function tilde(dir)
  if dir:sub(1, #home + 1) == home .. '/' then
    return '~' .. dir:sub(#home + 1)
  end
  return dir
end

local function expand_dir(dir)
  return (dir:gsub('^~/', home .. '/'):gsub('/$', ''))
end

local function session_label(dir)
  local folder = expand_dir(dir):match '[^/]+$'
  local repo, name = folder:match '^(.-)%-w%-(.+)$'
  if not repo then
    return folder
  end
  -- "[" sorts before letters, so a repo's review sessions group together.
  local label = name:gsub('^review%-', '[review] ')
  return repo .. ' ' .. branch_icon .. ' ' .. label
end

rex.action {
  name = 'session_label',
  title = 'Show Session Label for Project',
  category = 'Projects',
  args = { dir = 'string' },
  run = function(_, args)
    return { label = session_label(args.dir) }
  end,
}

local function open_project(ctx, args)
  local dir = expand_dir(args.dir)
  local label = session_label(dir)
  local session_id = find_session(label) or create_session(label, dir, args.prompt, args.right)

  if args.detach then
    return { session = label }
  end
  select_session(ctx, session_id)
end

-- The folders that hold projects, with the name and icon shown for each project.
local project_dirs = {
  { path = home .. '/Developer/personal', name = 'personal' },
  { path = home .. '/Developer/steuerbot', name = 'steuerbot' },
  { path = home .. '/Developer/taxfix', name = 'taxfix' },
  { path = home .. '/Developer/codeatelier', name = 'codeatelier' },
  { path = home .. '/Library/Mobile Documents/iCloud~md~obsidian/Documents', name = 'personal', icon = 'document' },
}

-- The projects in the folders directly inside project_dirs, as picker items.
local function project_items()
  local argv = { 'find' }
  local parents = {}
  for _, project_dir in ipairs(project_dirs) do
    table.insert(argv, project_dir.path)
    parents[project_dir.path] = project_dir
  end
  for _, arg in ipairs { '-mindepth', '1', '-maxdepth', '1', '-type', 'd' } do
    table.insert(argv, arg)
  end
  local open_labels = {}
  for _, session in ipairs(call('session.list', {}).sessions or {}) do
    open_labels[session.label] = true
  end
  local items = {}
  local found = run(argv)
  for dir in found.stdout:gmatch '[^\n]+' do
    local parent = parents[dir:match '^(.*)/[^/]+$']
    local label = session_label(dir)
    local is_worktree = label:find(branch_icon, 1, true)
    table.insert(items, {
      id = dir,
      title = label,
      subtitle = parent.name,
      detail = open_labels[label] and 'running' or nil,
      icon = is_worktree and 'branch' or parent.icon or 'folder',
    })
  end
  table.sort(items, function(a, b)
    return a.title:lower() < b.title:lower()
  end)
  return items
end

rex.action {
  name = 'project_items',
  title = 'List Projects',
  category = 'Projects',
  run = function()
    return { items = project_items() }
  end,
}

-- Asks which project to use. The projects are the ones on the server holding
-- the pane, but the question is asked here: a forwarded action may take no
-- longer than 10 seconds, and a person takes longer to choose.
-- Returns nil when the person cancels.
local function pick_project(ctx, title)
  local items
  if ctx.server then
    items = run_on_server(ctx.server, ctx, 'project_items', {}).items
  else
    items = project_items()
  end
  local dir, why = rex.ui.pick { title = title, placeholder = 'Filter projects', items = items }
  if dir == nil and why ~= 'cancelled' then
    error("Can't ask for a project: " .. why, 0)
  end
  return dir
end

-- Without a dir it asks which project to open.
rex.action {
  name = 'sessionizer',
  title = 'Open Project…',
  category = 'Projects',
  keywords = 'project session sessionizer switch',
  args = { dir = 'string?', detach = 'boolean?', prompt = 'string?', right = 'string?' },
  run = function(ctx, args)
    if args.detach and not args.dir then
      error('detach needs a dir, there is no one to ask', 0)
    end
    args.dir = args.dir or pick_project(ctx, 'Open project')
    if not args.dir then
      return
    end
    if ctx.server then
      return run_on_server(ctx.server, ctx, 'sessionizer', args)
    end
    return open_project(ctx, args)
  end,
}

-- Opens a project as a tab in the action's own session, without switching to
-- it, for work that spans repos. Returns the agent's pane, so the caller can
-- talk to it.
rex.action {
  name = 'add_project_tab',
  title = 'Add Project Tab',
  category = 'Projects',
  args = { dir = 'string', prompt = 'string?', right = 'string?' },
  run = function(_, args)
    local dir = expand_dir(args.dir)
    local window = in_session('new_window', {
      focus = false,
      layout = agent_layout(dir, args.prompt, args.right),
    })
    return { pane = window.block_ids[1] }
  end,
}

rex.action {
  name = 'copy_project_path',
  title = 'Copy Project Path…',
  category = 'Projects',
  keywords = 'project path copy',
  run = function(ctx)
    local dir = pick_project(ctx, 'Copy project path')
    if dir then
      run({ 'pbcopy' }, { stdin = tilde(dir) })
    end
  end,
}

-- Rex's own tab actions count tabs across all sessions, tmux counts them per
-- session, so these work on the windows of the current session only. The
-- current window is the one holding the pane the key was pressed in.
local function session_windows(ctx)
  local windows = in_session('view', {}).windows
  for index, window in ipairs(windows) do
    if window.focused_block_id == ctx.block_id then
      return windows, index
    end
  end
  return windows, 1
end

host_action {
  name = 'tab_goto',
  title = 'Go to Tab in Session',
  category = 'Tabs',
  args = { index = 'integer' },
  run = function(ctx, args)
    local window = session_windows(ctx)[args.index]
    if window then
      select_session(ctx, ctx.session_id, window.window_id)
    end
  end,
}

-- The server keeps the focus history, including clicks and closed tabs. It moves
-- focus itself, the app only has to show the place it went back to.
local function go_back(ctx, filter)
  local place = call('focus_history.reverse', filter)
  if place.reversed then
    select_session(ctx, place.session_id, place.window_id)
  end
end

host_action {
  name = 'last_tab',
  title = 'Go to Last Tab in Session',
  category = 'Tabs',
  run = function(ctx)
    local windows, active = session_windows(ctx)
    go_back(ctx, { session_id = ctx.session_id, not_window_id = windows[active].window_id })
  end,
}

rex.action {
  name = 'sort_sessions',
  title = 'Sort Sessions',
  category = 'Sessions',
  run = sort_sessions,
}

host_action {
  name = 'expand_sessions',
  title = 'Expand All Sessions',
  category = 'Sessions',
  run = function(ctx)
    for _, session in ipairs(call('session.list', {}).sessions) do
      tell_app(ctx, 'session.expand', { session_id = session.session_id })
    end
  end,
}

-- Session IDs start with their creation time, so the highest one is the newest.
host_action {
  name = 'newest_session',
  title = 'Go to Newest Session',
  category = 'Sessions',
  run = function(ctx)
    local newest
    for _, session in ipairs(call('session.list', {}).sessions) do
      if not newest or session.session_id > newest.session_id then
        newest = session
      end
    end
    if newest.session_id ~= ctx.session_id then
      select_session(ctx, newest.session_id)
    end
  end,
}

host_action {
  name = 'last_session',
  title = 'Go to Last Session',
  category = 'Sessions',
  run = function(ctx)
    go_back(ctx, { not_session_id = ctx.session_id })
  end,
}

-- Splits the pane into a 2x2 grid and focuses the top-left one.
rex.action {
  name = 'grid',
  title = 'Split Pane into Grid',
  category = 'Panes',
  run = function()
    for _, action in ipairs { 'pane.split.right', 'pane.split.down', 'pane.focus.left', 'pane.split.down', 'pane.focus.up' } do
      rex.client.queue(action)
    end
  end,
}

-- Like tmux's kill-pane: closing the only pane of a tab closes the tab.
rex.action {
  name = 'close_pane',
  title = 'Close Pane or Tab',
  category = 'Panes',
  run = function(ctx)
    local windows, active = session_windows(ctx)
    local layers = windows[active].layers
    local only_pane = #layers == 1 and layers[1].layout.block_id
    rex.client.queue(only_pane and 'client.tab.close' or 'pane.close')
  end,
}

-- The splits from the layout's root down to a block, each with the side
-- the block is on.
local function path_to(node, block_id)
  if node.block_id then
    return node.block_id == block_id and {} or nil
  end
  for _, side in ipairs { 'before', 'after' } do
    local path = path_to(node.split[side], block_id)
    if path then
      table.insert(path, 1, { node = node, side = side })
      return path
    end
  end
end

local function first_block(node)
  return node.block_id or first_block(node.split.before)
end

-- Cycles the pane's width through 1/3, 1/2 and 2/3 of the window by moving
-- the closest left/right border around it.
rex.action {
  name = 'cycle_width',
  title = 'Cycle Pane Width',
  category = 'Panes',
  run = function(ctx)
    local windows, active = session_windows(ctx)
    local splits = path_to(windows[active].layers[1].layout, ctx.block_id) or {}
    local last = splits[#splits]
    for index = #splits, 1, -1 do
      local node, side = splits[index].node, splits[index].side
      if node.split.direction == 'horizontal' then
        local share = last.node.split[last.side].rect[3]
        local target = share < 0.4 and 0.5 or share < 0.6 and 0.67 or 0.33
        local side_width = target / node.rect[3]
        in_session('resize_pane', {
          direction = 'horizontal',
          before_block_id = first_block(node.split.before),
          after_block_id = first_block(node.split.after),
          ratio = math.min(0.95, math.max(0.05, side == 'before' and side_width or 1 - side_width)),
        })
        return
      end
    end
  end,
}

-- How many panes sit side by side (or stacked, for "vertical") in a node.
-- A split across the other direction counts as its widest side.
local function panes_along(node, direction)
  if node.block_id then
    return 1
  end
  local before, after = panes_along(node.split.before, direction), panes_along(node.split.after, direction)
  return node.split.direction == direction and before + after or math.max(before, after)
end

-- Gives every pane in the window the same width and height, like tmux's
-- select-layout tiled: each split gets space in proportion to the panes on its sides.
rex.action {
  name = 'equalize',
  title = 'Equalize Pane Sizes',
  category = 'Panes',
  run = function(ctx)
    local windows, active = session_windows(ctx)
    local function equalize(node)
      if node.block_id then
        return
      end
      local direction = node.split.direction
      local before, after = panes_along(node.split.before, direction), panes_along(node.split.after, direction)
      in_session('resize_pane', {
        direction = direction,
        before_block_id = first_block(node.split.before),
        after_block_id = first_block(node.split.after),
        ratio = before / (before + after),
      })
      equalize(node.split.before)
      equalize(node.split.after)
    end
    equalize(windows[active].layers[1].layout)
  end,
}

local function open_repo_here(dir)
  if run({ 'gh', 'pr', 'view', '--web' }, { cwd = dir }).ok then
    return
  end
  if not run({ 'gh', 'browse' }, { cwd = dir }).ok then
    error('No remote origin found', 0)
  end
end

local function pr_or_repo_url(dir)
  for _, command in ipairs { 'pr', 'repo' } do
    local found = run({ 'gh', command, 'view', '--json', 'url', '--jq', '.url' }, { cwd = dir })
    if found.ok then
      return trim(found.stdout)
    end
  end
  error('No remote origin found', 0)
end

-- Opens the current branch's PR in the browser, or else the repository.
-- For an app on another Mac the repo and gh login are here but the browser is
-- the app's, so the app opens the URL instead.
host_action {
  name = 'open_repo',
  title = 'Open Repository in Browser',
  category = 'Git',
  run = function(ctx)
    local dir = repo_dir(ctx)
    if not from_remote_app(ctx) then
      return open_repo_here(dir)
    end
    tell_app(ctx, 'client.url.open', { url = pr_or_repo_url(dir) })
  end,
}

host_action {
  name = 'copy_path',
  title = 'Copy Pane Directory',
  category = 'Panes',
  run = function(ctx)
    run({ 'pbcopy' }, { stdin = tilde(pane_dir(ctx)) })
  end,
}

rex.action {
  name = 'copy_session_id',
  title = 'Copy Session ID',
  category = 'Sessions',
  run = function(ctx)
    run({ 'pbcopy' }, { stdin = ctx.session_id })
  end,
}

rex.action {
  name = 'reveal_in_finder',
  title = 'Open Pane Directory in Finder',
  category = 'Panes',
  run = function(ctx)
    run { 'open', pane_dir(ctx) }
  end,
}

-- The layers this config opened for lazygit. A popup is recognised by its id,
-- so the block keeps the name Rex gives it.
local lazygit_layers = {}

-- The lazygit popup of this window, if one is open.
local function lazygit_layer(ctx)
  local windows, active = session_windows(ctx)
  for _, layer in ipairs(windows[active].layers) do
    if lazygit_layers[layer.layer_id] then
      return layer
    end
  end
end

-- Opens lazygit in a popup. Pressing the key again minimizes the popup and
-- keeps lazygit running, pressing it once more brings it back. Quitting
-- lazygit closes the popup.
host_action {
  name = 'lazygit',
  title = 'Lazygit',
  category = 'Git',
  keywords = 'git lazygit',
  run = function(ctx)
    local layer = lazygit_layer(ctx)
    if not layer then
      local layer_id = popup {
        command = { '/opt/homebrew/bin/fish', '-c', 'status job-control full; lazygit' },
        bounds = { 0.05, 0.05, 0.9, 0.9 },
        cwd = pane_dir(ctx),
      }
      lazygit_layers[layer_id] = true
      return
    end
    local restoring = layer.state == 'minimized'
    in_session('set_layer_state', {
      layer_id = layer.layer_id,
      state = restoring and 'normal' or 'minimized',
      focus = restoring,
    })
  end,
}

-- Opens a tab running a fish command and keeps a fish shell open once it
-- exits. Job control is on so Rex sees the command as the foreground program.
-- The app ignores a switch to a window it hasn't heard of yet, and the API
-- doesn't say when it has, so the switch waits a moment.
local function open_tab_running(ctx, dir, fish_command)
  local window = in_session('new_window', {
    layout = terminal(dir, shell_command(fish_command)),
  })
  run { 'sleep', '0.2' }
  select_session(ctx, ctx.session_id, window.window_id)
end

host_action {
  name = 'neovim',
  title = 'Open Neovim in New Tab',
  category = 'Tabs',
  keywords = 'nvim vim editor',
  run = function(ctx)
    open_tab_running(ctx, pane_dir(ctx), 'nvim')
  end,
}

-- Paths in the text that look like files: something with an extension,
-- optionally followed by :line. Later mentions come first. Whether they
-- exist is checked by the caller.
local function mentioned_paths(text)
  local paths = {}
  local mentions = {}
  for token in text:gmatch '[%w_%.%-/~@+]+:?%d*' do
    table.insert(mentions, token)
  end
  for index = #mentions, 1, -1 do
    local path, line = mentions[index]:match '^(.-):(%d+)$'
    path = (path or mentions[index]:gsub(':$', '')):gsub('%.+$', '')
    if path:match '[^/]+%.%a[%w]*$' and path:sub(1, 2) ~= '//' then
      table.insert(paths, { path = path, line = tonumber(line) })
    end
  end
  return paths
end

local function resolve(dir, path)
  if path:sub(1, 2) == '~/' then
    return home .. path:sub(2)
  end
  return path:sub(1, 1) == '/' and path or dir .. '/' .. path
end

-- The mentioned paths that are files on disk, each file once, however it was
-- spelled.
local function mentioned_files(ctx, dir)
  local screen = run { rex_command, 'capture', '-s', ctx.session_id, '-b', ctx.block_id, '--unwrap' }
  local candidates = {}
  local lines = {}
  local seen = {}
  for _, candidate in ipairs(mentioned_paths(screen.stdout)) do
    candidate.file = resolve(dir, candidate.path)
    if not seen[candidate.file] then
      seen[candidate.file] = true
      table.insert(candidates, candidate)
      table.insert(lines, candidate.file)
    end
  end
  local existing = {}
  local checked = run({ 'sh', '-c', 'while IFS= read -r f; do [ -f "$f" ] && printf "%s\\n" "$f"; done' }, { stdin = table.concat(lines, '\n') .. '\n' })
  for file in checked.stdout:gmatch '[^\n]+' do
    existing[file] = true
  end
  local files = {}
  for _, candidate in ipairs(candidates) do
    if existing[candidate.file] then
      table.insert(files, candidate)
    end
  end
  return files
end

local function fish_quote(text)
  return "'" .. text:gsub("[\\']", '\\%0') .. "'"
end

-- Lists the files mentioned in the pane, newest first, and opens the picked
-- one in Neovim in a new tab.
host_action {
  name = 'open_mentioned_file',
  title = 'Open File Mentioned in Pane…',
  category = 'Tabs',
  keywords = 'file open mentioned nvim',
  run = function(ctx)
    local dir = pane_dir(ctx)
    local files = mentioned_files(ctx, dir)
    if #files == 0 then
      return
    end
    local items = {}
    for index, file in ipairs(files) do
      table.insert(items, {
        id = tostring(index),
        title = file.file:match '[^/]+$',
        subtitle = tilde(file.file:match '^(.*)/[^/]+$'),
        icon = 'document',
      })
    end
    local picked, why = rex.ui.pick { title = 'Open file', placeholder = 'Filter files', items = items }
    if picked == nil and why ~= 'cancelled' then
      error("Can't ask for a file: " .. why, 0)
    end
    if not picked then
      return
    end
    local file = files[tonumber(picked)]
    local line = file.line and '+' .. file.line .. ' ' or ''
    open_tab_running(ctx, dir, 'nvim ' .. line .. fish_quote(file.file))
  end,
}

host_action {
  name = 'update_tools',
  title = 'Run update-tools in New Tab',
  category = 'Tabs',
  keywords = 'update tools brew drift',
  run = function(ctx)
    open_tab_running(ctx, pane_dir(ctx), 'update-tools')
  end,
}

-- Install only acts on an update Rex already knows about, so wait for the
-- check to finish before asking for the install.
rex.action {
  name = 'update_rex',
  title = 'Check for Rex Update, Install and Relaunch',
  category = 'App',
  keywords = 'update rex app check download install relaunch upgrade',
  run = function(ctx)
    if not from_app(ctx) then
      error('Run this from the Rex app, which is the one that updates', 0)
    end
    local check = call('client.perform', { client_id = ctx.client_id, action = 'client.update.check', timeout_ms = 30000 })
    if check.result.result == 'up_to_date' then
      return
    end
    rex.client.queue 'client.update.install'
  end,
}

-- Shows the changes live next to an agent working in the pane. Only the CLI
-- can split with a command, the built-in split action can't.
local function watch_diff_in_split(ctx, dir, target)
  local argv = { rex_command, 'split', '-s', ctx.session_id, '-b', ctx.block_id, '--split=right', '-c', dir, '--', 'hunk', 'diff', '--watch' }
  table.insert(argv, target)
  if not run(argv).ok then
    error("Couldn't open the diff split", 0)
  end
end

host_action {
  name = 'diff',
  title = 'Watch Diff in Split',
  category = 'Git',
  keywords = 'git diff hunk watch',
  run = function(ctx)
    watch_diff_in_split(ctx, repo_dir(ctx))
  end,
}

-- Diffs the working tree against where the branch left the PR's base branch,
-- so it shows everything the PR changes, committed or not.
host_action {
  name = 'pr_diff',
  title = 'Watch Diff of Pull Request in Split',
  category = 'Git',
  keywords = 'git diff hunk watch pr pull request',
  run = function(ctx)
    local dir = repo_dir(ctx)
    local base = run({ 'gh', 'pr', 'view', '--json', 'baseRefName', '--jq', '.baseRefName' }, { cwd = dir })
    if not base.ok then
      error('No pull request for this branch', 0)
    end
    local fork_point = run({ 'git', 'merge-base', 'HEAD', 'origin/' .. trim(base.stdout) }, { cwd = dir })
    if not fork_point.ok then
      error("Can't find where the branch left the base branch", 0)
    end
    watch_diff_in_split(ctx, dir, trim(fork_point.stdout))
  end,
}

-- Same prefix and keys as tmux. Keys are written as pressed on a German
-- layout, e.g. "|" is alt+7 and "(" is shift+8. Keys Rex has no name for
-- use their physical key code: [Backquote] is "<", [Backslash] is "#".
local prefix = 'ctrl+space>'
local function bind(key, action, args)
  rex.bind(prefix .. key, action, args)
end

-- Tabs (tmux windows)
bind('c', 'client.tab.new')
bind('l', 'last_tab')
bind('v', 'neovim')
for index = 1, 9 do
  bind(tostring(index), 'tab_goto', { index = index })
end

-- Sessions
bind('f', 'sessionizer')
bind(',', 'sessionizer', { dir = '~/Developer/personal/dotfiles' })
bind('s', 'session.switch')
bind('shift+l', 'last_session') -- L
bind('n', 'newest_session')
bind('shift+s', 'sort_sessions')
bind('e', 'session.collapse_others')
bind('shift+e', 'expand_sessions')

-- Panes
bind('alt+7', 'pane.split.right') -- |
bind('-', 'pane.split.down')
bind('+', 'grid')
bind('z', 'pane.zoom')
bind('shift+z', 'cycle_width')
bind('shift+0', 'equalize') -- =
bind('x', 'close_pane')

-- Copy
bind('y', 'copy_path')
bind('shift+y', 'copy_project_path')
bind('ctrl+y', 'pane.copy_id')
bind('alt+y', 'copy_session_id')

-- Open
bind('g', 'lazygit')
bind('d', 'diff')
bind('shift+d', 'pr_diff')
bind('o', 'open_repo')
bind('ctrl+f', 'reveal_in_finder')
bind('shift+f', 'open_mentioned_file')

-- Config
bind('r', 'client.config.reload')
bind('u', 'update_tools')
bind('shift+u', 'update_rex')

-- ctrl+h/j/k/l move between panes, except in programs that use them
-- themselves: vim moves between its own splits, fzf moves its selection.
-- Same list as vim-tmux-navigator.
local keeps_ctrl_hjkl = { nvim = true, vim = true, view = true, fzf = true }
for key, direction in pairs { h = 'left', j = 'down', k = 'up', l = 'right' } do
  rex.bind('ctrl+' .. key, function(ctx)
    local program = foreground(ctx)
    if program and keeps_ctrl_hjkl[program.name] then
      return false
    end
    rex.session.focus_direction { direction = direction }
    return true
  end)
end
