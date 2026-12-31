-- Lanes: create and remove git worktrees from a modal, one Rex session or tab
-- per worktree (see `open`), laid out per repository. WorkTrunk (`wt`) does the git work.
--
-- Clone into ~/.config/rex/lanes, copy layouts.example.lua to
-- ~/.config/rex/lanes-layouts.lua, then in ~/.config/rex/init.lua:
--
--   require("lanes").setup{ layouts = require("lanes-layouts") }
--   rex.bind("cmd+alt+n", "lanes_new")
--   rex.bind("cmd+alt+backspace", "lanes_remove")
--
-- How the pieces fit:
--   lanes_new and lanes_remove ask in the command palette with rex.ui. To open
--   a worktree, they need no window. To create or remove one, they open a
--   floating terminal (the modal) that shows wt and its hooks, and return: an
--   action must finish in 30 seconds, not counting the time a person takes.
--
--   lanes_new and lanes_remove run on this machine, but the focused pane can be
--   on a remote host:
--     - rex.exec and io see only this machine.
--     - rex.exec.session, rex.session, rex.block.call and rex.call reach the
--       pane's machine.
--   So all the work on the repository is in modal.sh, which runs on the pane's
--   machine. For a pane on this machine, rex.exec runs the part that reads the
--   worktrees, because rex.exec.session adds over 100 ms before the palette opens.
--   These actions send it the text of that script and of a bundle (see
--   L.bundle), not file paths. A remote host needs no copy of Lanes.
--
--   modal.sh runs the bundle with `rex do` on the pane's machine. lanes_open
--   and lanes_close exist only there. They can use rex.exec, io and the state
--   file, because the worktree and its sessions are on that machine. Each
--   machine has its own state file.
--
--   The modal asks Rex which app shows it, and passes that app to `rex -C`. The
--   switch then occurs in that app, not in another connected app. ctx.client_id
--   can't tell: a remote server knows the app by a different ID.
--
--   Switching the app to another session from the modal needs Remote Control
--   (Rex → Settings → Rex Server). Without it the session is still created,
--   and the modal says how to reach it. A new tab opens in the session on
--   screen, active, so it needs no switch.
--
-- Layouts (see layout.lua and layouts.example.lua) pick the tabs and panes per
-- repo. A worktree's session is labelled {repo}/{branch} and its tab {branch},
-- but both are found again by the IDs kept for its path in
-- $XDG_STATE_HOME/rex/lanes.json: agents and people rename them, and session
-- IDs survive server restarts.

local L = require((... or "lanes") .. ".layout")
local C = require((... or "lanes") .. ".choices")

local M = {}

-- Set by release-please on each release.
M.version = "0.1.0" -- x-release-please-version

local SHELL    = "com.superlogical.terminal.shell"
local TERMINAL = "com.superlogical.terminal"

-- The app drops a session.select for a session it hasn't heard of yet, so a
-- new session is shown after this many seconds. A slow remote host may need
-- more. A new tab needs no wait: it opens in the session on screen, active.
local SELECT_DELAY = "0.2"

M.options = {
  -- Agent commands offered in the modal, first is the default. nil asks Rex
  -- for the agents it supports (`rex skill status`). Either way the modal
  -- shows only those whose program is on PATH, then "terminal only".
  agents = nil,
  -- The modal's x, y, width, height, as fractions of the window.
  bounds = { 0.2, 0.15, 0.6, 0.6 },
  -- See layouts.example.lua.
  layouts = {},
  -- How a new worktree opens: "session", a session of its own, or "tab", one
  -- tab in the session the modal was opened from. Either way, a worktree that
  -- already has a session or a tab goes there.
  open = "session",
}

local OPTIONS = { agents = true, bounds = true, layouts = true, open = true }

-- The first problem that setup found. An error at load would stop the rest of
-- init.lua, and people don't see a log line. So the actions report the problem.
local setup_error

-- The text of modal.sh and of the bundle. Setup reads them.
local modal_text, bundle_text

-- The modal layer open in each session, so a second press replaces it.
local modals = {}

local function fail(message)
  error("lanes: " .. message, 0)
end

local function check(result, err)
  if result == nil then fail(tostring(err)) end
  return result
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- The directory that contains Lanes.
local function install_dir()
  local src = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
  return src:match("^(/.*)/[^/]*$")
    or (os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") .. "/.config")) .. "/rex/lanes"
end

local function read_file(path)
  local f = io.open(path, "r")
  if f == nil then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function is_dir(path)
  local r = rex.exec{ "test", "-d", path }
  return r ~= nil and r.ok
end

local function git(dir, ...)
  local r = rex.exec({ "git", "-C", dir, ... }, { timeout = 5 })
  if r and r.ok then return trim(r.stdout) end
  return nil
end

-- The directory the shell last reported, which stays the same if that directory
-- moves.
local function reported_cwd(block_id, session_id)
  local pwd = rex.block.call(TERMINAL, "pwd", { block_id = block_id, session_id = session_id })
  return pwd and L.path_of(pwd.pwd)
end

-- The directory a terminal is in: its foreground program's, else its
-- shell's, else what it last reported. nil rather than a guess, since acting on
-- the wrong repo is worse than refusing.
local function pane_cwd(block_id, session_id)
  if not block_id then return nil end
  local p = rex.block.call(TERMINAL, "process", { block_id = block_id, session_id = session_id })
  if p then
    local cwd = (p.foreground or {}).cwd or (p.child or {}).cwd
    if cwd and cwd ~= "" then return cwd end
  end
  return reported_cwd(block_id, session_id)
end

-- Where a worktree lives is its lane: { session_id } for a whole session, or
-- { session_id, window_id } for one tab of a session.

-- The state file: { [worktree path] = session_id or { session_id, window_id } }.
-- A session lane is written as a bare ID, as older versions wrote every entry.
local function state_path()
  local dir = os.getenv("XDG_STATE_HOME") or (os.getenv("HOME") .. "/.local/state")
  return dir .. "/rex/lanes.json"
end

local function as_lane(value)
  if type(value) == "string" then return { session_id = value } end
  if type(value) == "table" and type(value.session_id) == "string" then
    return { session_id = value.session_id, window_id = type(value.window_id) == "string" and value.window_id or nil }
  end
  return nil
end

local function read_state()
  local text = read_file(state_path())
  local raw = text and rex.json.decode(text)
  local state = {}
  if type(raw) == "table" then
    for path, value in pairs(raw) do
      if type(path) == "string" then state[path] = as_lane(value) end
    end
  end
  return state
end

-- Written to a temporary file and renamed, so a reader never sees half of it.
local function write_state(state)
  local raw = {}
  for path, lane in pairs(state) do
    raw[path] = lane.window_id and { session_id = lane.session_id, window_id = lane.window_id } or lane.session_id
  end
  local path = state_path()
  rex.exec{ "mkdir", "-p", (path:gsub("/[^/]+$", "")) }
  local f = check(io.open(path .. ".tmp", "w"))
  f:write(check(rex.json.encode(raw, { indent = true })))
  f:close()
  check(os.rename(path .. ".tmp", path))
end

-- Remember a worktree's lane, or forget it when lane is nil.
local function remember(path, lane)
  local state = read_state()
  state[path] = lane
  write_state(state)
end

-- A session's tabs, as a set, and the terminals in them: { block_id, window_id }.
-- A detached block, whose window_id is null or absent, is in neither. A
-- connection only reaches sessions it is attached to. nil and the error when the
-- session can't be listed, such as one closed since session.list.
local function list_session(session_id)
  local ok, err = rex.call("session.attach", { session_id = session_id })
  if ok == nil then return nil, err end
  local listed
  listed, err = rex.call("session.list_blocks", { session_id = session_id })
  if listed == nil then return nil, err end
  local windows, panes = {}, {}
  for _, b in ipairs(listed.blocks or {}) do
    if type(b.window_id) == "string" then
      windows[b.window_id] = true
      if b.creator_name == TERMINAL then panes[#panes + 1] = { block_id = b.block_id, window_id = b.window_id } end
    end
  end
  return { windows = windows, panes = panes }
end

-- What Rex reports, read when first needed and kept for the rest of the
-- action, so an action lists the sessions, and each session, once.
local function snapshot()
  local snap, sessions, live, listed = {}, nil, nil, {}

  function snap.sessions()
    sessions = sessions or check(rex.call("session.list")).sessions or {}
    return sessions
  end

  function snap.exists(session_id)
    if live == nil then
      live = {}
      for _, s in ipairs(snap.sessions()) do live[s.session_id] = true end
    end
    return live[session_id] == true
  end

  -- See list_session.
  function snap.session(session_id)
    if listed[session_id] == nil then
      local found, err = list_session(session_id)
      listed[session_id] = { found = found, err = err }
    end
    return listed[session_id].found, listed[session_id].err
  end

  return snap
end

-- The kept lanes that still exist, by worktree path. Entries for lanes that are
-- gone, closed by hand or discarded with the server, are dropped from the file.
local function live_lanes(snap)
  local state, stale = read_state(), false
  for path, lane in pairs(state) do
    local alive = snap.exists(lane.session_id)
    if alive and lane.window_id then
      local session = snap.session(lane.session_id)
      alive = session ~= nil and session.windows[lane.window_id] == true
    end
    if not alive then
      state[path] = nil
      stale = true
    end
  end
  if stale then write_state(state) end
  return state
end

-- The first tab with a pane in the checkout at path, outside the given session.
-- This compares git toplevels, not path prefixes: a worktree can be nested in
-- the main checkout, and wt moves a removed worktree into the main checkout's
-- .git, with its panes still in it. A place to show, never a lane to remember
-- or close: the tab may have been opened by hand.
local function lane_on(snap, path, except)
  local checkout = git(path, "rev-parse", "--show-toplevel")
  if checkout == nil then return nil end
  for _, s in ipairs(snap.sessions()) do
    if s.session_id ~= except then
      for _, pane in ipairs(check(snap.session(s.session_id)).panes) do
        local cwd = pane_cwd(pane.block_id, s.session_id)
        if cwd and git(cwd, "rev-parse", "--show-toplevel") == checkout then
          return { session_id = s.session_id, window_id = pane.window_id }
        end
      end
    end
  end
  return nil
end

-- The tabs of a session whose panes are all in the directory, leaving out the
-- tabs in keep. It reads the reported directories, because the panes'
-- processes are in wt's trash by now. A pane that reports nothing doesn't
-- count, so a tab where no pane reports is never in.
local function tabs_in(snap, session_id, path, keep)
  local verdict = {}
  for _, pane in ipairs(check(snap.session(session_id)).panes) do
    local w = pane.window_id
    if not keep[w] and verdict[w] ~= "out" then
      local cwd = reported_cwd(pane.block_id, session_id)
      if cwd then verdict[w] = L.is_within(cwd, path) and "in" or "out" end
    end
  end
  local inside = {}
  for w, v in pairs(verdict) do
    if v == "in" then inside[#inside + 1] = w end
  end
  return inside
end

-- The session after the given one, wrapping around. nil if it is the only one.
local function next_session(snap, session_id)
  local sessions = snap.sessions()
  for i, s in ipairs(sessions) do
    if s.session_id == session_id then
      local following = sessions[i % #sessions + 1].session_id
      return following ~= session_id and following or nil
    end
  end
  return nil
end

-- A new session lane, and its first tab to show.
local function create_session(wt, agent)
  local windows = L.windows(rex.layout, L.pick(M.options.layouts, wt, "session"), wt, agent)
  if #windows == 0 then fail("the layout for " .. wt.repo .. " has no tabs to open") end

  local created = check(rex.call("session.create", {
    label = L.label(wt),
    initial_windows = windows,
  }))
  rex.exec{ "sleep", SELECT_DELAY }
  return { session_id = created.session_id }, created.initial_windows[1].window_id
end

-- A new tab lane in the given session, and the tab to show.
local function create_tab(wt, agent, session_id)
  if session_id == nil then fail("lanes_open opens a tab in its session: run it from a Rex terminal") end
  local window = L.tab_window(rex.layout, L.pick(M.options.layouts, wt, "tab"), wt, agent)
  check(rex.call("session.attach", { session_id = session_id }))
  local created = check(rex.call("session.new_window", {
    session_id = session_id,
    window_label = window.window_label,
    layout = window.layout,
  }))
  return { session_id = session_id, window_id = created.window_id }, created.window_id
end

-- Show a session, at the given tab if any, in the client that ran the action:
-- the app itself from a key or the palette, the one named with `rex -C` from
-- the modal. The app accepts it from `rex do` only with Remote Control on.
local function show(session_id, window_id)
  rex.client.queue("session.select", { session_id = session_id, window_id = window_id })
end

-- Open the lane for a worktree, creating it when missing. A tab opens in the
-- session the action runs from, the modal's. agent is nil when nobody picked
-- one yet. A missing lane then comes back as needs_agent instead of being
-- built, so the modal can ask. "" is no agent.
local function open_lane(ctx, args)
  local wt = L.describe(args.path, args.branch, args.main, args.repo)
  if not is_dir(wt.path) then fail("not a directory: " .. wt.path) end
  local snap = snapshot()
  local lane = live_lanes(snap)[wt.path] or lane_on(snap, wt.path)
  local created, window_id = lane == nil, lane and lane.window_id
  if created then
    if args.agent == nil then return { needs_agent = true } end
    local create = M.options.open == "tab" and create_tab or create_session
    lane, window_id = create(wt, args.agent, ctx.session_id)
    remember(wt.path, lane)
  end
  local on_screen = created and lane.session_id == ctx.session_id
  if not args.quiet and not on_screen then show(lane.session_id, window_id) end
  return { session_id = lane.session_id, window_id = window_id, created = created }
end

local function count(set)
  local n = 0
  for _ in pairs(set) do n = n + 1 end
  return n
end

-- The tabs of the session that go with the removed worktree at path:
--   - a tab lane's own tab;
--   - every tab of a session lane, unless other worktrees keep tabs in it;
--   - else, or without a kept lane, the tabs whose panes are all in the
--     worktree, never one that another worktree keeps.
local function tabs_to_close(snap, lanes, session_id, path)
  local lane = lanes[path]
  if lane and lane.window_id then return { lane.window_id } end
  local keep = {}
  for _, other in pairs(lanes) do
    if other.session_id == session_id and other.window_id then keep[other.window_id] = true end
  end
  if lane and next(keep) == nil then
    local all = {}
    for w in pairs(check(snap.session(session_id)).windows) do all[#all + 1] = w end
    return all
  end
  return tabs_in(snap, session_id, path, keep)
end

-- Destroy a session. When the modal ran inside that very session, first move to
-- a lane on the main checkout, else to the next session.
local function destroy_session(ctx, snap, lanes, session_id, main)
  if session_id == ctx.session_id then
    local target = lanes[main] or lane_on(snap, main, session_id)
    if target then
      show(target.session_id, target.window_id)
    else
      local following = next_session(snap, session_id)
      if following then show(following) end
    end
  end
  -- Destroying the session that holds the modal also ends this script.
  check(rex.call("session.attach", { session_id = session_id }))
  check(rex.call("session.destroy", { session_id = session_id }))
  return { closed = true, session_id = session_id }
end

-- Close the lane of a removed worktree, or without a kept lane, its tabs in the
-- modal's session. The session goes when they are all of its tabs, so no empty
-- session stays behind. Otherwise only the tabs close: Rex picks a neighboring
-- tab when the active one closes, and the modal is a layer on the session, not
-- in a tab, so nothing needs moving.
function M.close(ctx, path, main)
  local snap = snapshot()
  local lanes = live_lanes(snap)
  local lane = lanes[path]
  local session_id = lane and lane.session_id or ctx.session_id
  if session_id == nil then return { closed = false } end

  local tabs = tabs_to_close(snap, lanes, session_id, path)
  if lane == nil and #tabs == 0 then return { closed = false } end
  if lane then remember(path, nil) end
  if #tabs == count(check(snap.session(session_id)).windows) then
    return destroy_session(ctx, snap, lanes, session_id, main)
  end
  for _, window_id in ipairs(tabs) do
    check(rex.call("session.close_window", { session_id = session_id, window_id = window_id }))
  end
  return { closed = true, session_id = session_id, windows_closed = #tabs }
end

local function close_modal(session_id)
  local layer_id = modals[session_id]
  if layer_id then
    rex.session.close_layer{ layer_id = layer_id }
    modals[session_id] = nil
  end
end

-- Where the focused pane is. remote is true when that is another machine.
local function focused_pane(ctx)
  if setup_error then fail(setup_error) end
  if rex.ui == nil then fail("this version of Rex can't ask in the command palette; update Rex") end
  local cwd = pane_cwd(ctx.block_id) or fail("can't tell which repo the focused pane is in")
  return { cwd = cwd, remote = ctx.server ~= nil }
end

local function script_command(mode, args)
  local command = { "bash", "-c", modal_text, "lanes", mode, bundle_text }
  for _, arg in ipairs(args) do command[#command + 1] = arg end
  return command
end

local function script_output(mode, result, output)
  if result.timed_out then fail(mode .. " took too long") end
  if not result.ok then fail(trim(output)) end
  return trim(output)
end

-- Runs modal.sh on the pane's machine, without a window, with the PATH of the
-- person's shell. Returns its output.
local function run_script(cwd, mode, args)
  local r = check(rex.exec.session(script_command(mode, args), { cwd = cwd, timeout = 20 }))
  return script_output(mode, r, r.output)
end

-- Runs a mode that prints an answer, then the agents to offer.
local function ask_script(cwd, mode, args)
  local command = { unpack(args) }
  if M.options.agents then
    command[#command + 1] = "list"
    for _, agent in ipairs(M.options.agents) do
      -- "" meant "no agent" in older setups. Lanes always offers that.
      if agent ~= "" then command[#command + 1] = agent end
    end
  else
    command[#command + 1] = "rex"
  end
  local lines = {}
  for line in run_script(cwd, mode, command):gmatch("[^\r\n]+") do lines[#lines + 1] = line end
  return table.remove(lines, 1), lines
end

local function open_modal(ctx, cwd, mode, args)
  close_modal(ctx.session_id)
  local command = script_command(mode, args)
  local layer = check(rex.session.new_layer{
    bounds = M.options.bounds,
    focus  = true,
    layout = { block = { flavor = SHELL, label = "lanes", options = { command = command, cwd = cwd } } },
  })
  modals[ctx.session_id] = layer.layer_id
end

local prompts_asked = 0

-- What there is to pick from: see choices.lua. args is { "changes" } to know
-- which worktrees have uncommitted changes, which takes longer. nil when a
-- prompt opened during the read: the key was pressed twice, and the other press
-- asks.
local function read_choices(pane, args)
  local asked_before = prompts_asked
  local output
  if pane.remote then
    output = run_script(pane.cwd, "choices", args)
  else
    local r = check(rex.exec(script_command("choices", args), { cwd = pane.cwd, timeout = 20 }))
    output = script_output("choices", r, r.stdout)
  end
  return prompts_asked == asked_before and C.parse(output, os.time()) or nil
end

-- The answer, or nil when the person cancelled. Rex is busy when it already
-- shows a prompt, usually because the key was pressed twice. That prompt stays.
local function ask(prompt)
  prompts_asked = prompts_asked + 1
  local answer, why, detail = rex.ui.pick(prompt)
  if answer == nil and why ~= "cancelled" and why ~= "busy" then
    fail("can't ask in the command palette: " .. (detail or why))
  end
  return answer
end

-- rex.ui.pick refuses a longer list.
local MAX_ITEMS = 2000

local function rows(choices, first)
  local items = first and { first } or {}
  for _, choice in ipairs(choices) do
    if #items == MAX_ITEMS then break end
    items[#items + 1] = {
      id       = choice.name,
      subtitle = (choice.changed and "modified · " or "") .. choice.subject,
      detail   = choice.age,
    }
  end
  return items
end

local function without_default(choices)
  local visible = {}
  for _, choice in ipairs(choices) do
    if not choice.hidden then visible[#visible + 1] = choice end
  end
  return visible
end

-- The id of the row that leads to the branches. No branch can have this name,
-- because git refuses "..".
local BRANCHES = "..branches"

-- Rex's list has no sections, so the branches have a list of their own. Rex
-- shows a prompt's title as a tag before the field, so the title and the
-- placeholder read as one sentence.
local function pick_name(choices)
  local branches = rows(without_default(choices.branches))
  local branch_menu = #branches > 0 and {
    id = BRANCHES, title = "Branches without a worktree…", detail = #branches .. " ›",
  } or nil

  local answer = ask{
    title       = "New worktree",
    placeholder = "from " .. choices.base,
    confirm     = "New worktree with the typed name",
    items       = rows(without_default(choices.worktrees), branch_menu),
    allow_other = true,
  }
  if answer == BRANCHES then
    return ask{ title = "New worktree", placeholder = "on an existing branch", items = branches }
  end
  return type(answer) == "table" and trim(answer.text) or answer
end

-- The agent's command, "" for none, or nil when the person cancelled.
local function pick_agent(agents, placeholder)
  local items = {}
  for i, agent in ipairs(agents) do
    items[i] = { id = tostring(i), title = agent }
  end
  items[#items + 1] = { id = "none", title = "Terminal only" }
  local id = ask{ title = "Agent", placeholder = placeholder, items = items }
  return id and (agents[tonumber(id)] or "")
end

local function named(list, name)
  for _, choice in ipairs(list) do
    if choice.name == name then return choice end
  end
end

local function open_worktree(cwd, choices, worktree)
  local args = { worktree.path, worktree.name, choices.main, choices.repo }
  local found, agents = ask_script(cwd, "find", args)
  local opened = check(rex.json.decode(found))
  if opened.needs_agent then
    local agent = pick_agent(agents, "to open " .. worktree.name)
    if agent == nil then return end
    args[#args + 1] = agent
    opened = check(rex.json.decode(run_script(cwd, "open", args)))
  end
  show(opened.session_id, opened.window_id)
end

local KIND_PLACEHOLDERS = {
  ["local"] = "for existing branch %s",
  remote    = "for remote branch %s",
  new       = "for new branch %s",
}

local function new_worktree(ctx)
  local pane = focused_pane(ctx)
  local choices = read_choices(pane, {})
  if choices == nil then return end
  local name = pick_name(choices)
  if name == nil or name == "" then return end

  local worktree = named(choices.worktrees, name)
  if worktree then return open_worktree(pane.cwd, choices, worktree) end

  local kind, agents = ask_script(pane.cwd, "target", { name })
  local placeholder = KIND_PLACEHOLDERS[kind]
  if placeholder == nil then fail("not a valid branch name: " .. name) end
  local agent = pick_agent(agents, placeholder:format(name))
  if agent == nil then return end
  open_modal(ctx, pane.cwd, "create", { name, choices.base, agent, choices.main, choices.repo })
end

local function remove_worktree(ctx)
  local pane = focused_pane(ctx)
  local choices = read_choices(pane, { "changes" })
  if choices == nil then return end
  local removable = {}
  for _, w in ipairs(choices.worktrees) do
    if w.path ~= choices.main then removable[#removable + 1] = w end
  end
  if #removable == 0 then fail("no worktrees to remove besides the main checkout") end

  local name = ask{ title = "Remove worktree", placeholder = "unmerged branches are kept", items = rows(removable) }
  if name == nil then return end
  open_modal(ctx, pane.cwd, "remove", { named(removable, name).path, choices.main })
end

-- nil when the options are fine, else the first mistake.
local function check_options(opts)
  for k in pairs(opts) do
    if not OPTIONS[k] then return "unknown option " .. tostring(k) end
  end
  if opts.open ~= nil and opts.open ~= "session" and opts.open ~= "tab" then
    return 'open: expected "session" or "tab", got ' .. tostring(opts.open)
  end
  local agents = opts.agents
  if agents ~= nil then
    if type(agents) ~= "table" then return "agents: expected a list of commands" end
    for i, agent in ipairs(agents) do
      if type(agent) ~= "string" then return "agents[" .. i .. "]: expected a string" end
    end
  end
  local b = opts.bounds
  if b ~= nil then
    if type(b) ~= "table" or #b ~= 4 then return "bounds: expected { x, y, width, height }" end
    for i = 1, 4 do
      if type(b[i]) ~= "number" or b[i] < 0 or b[i] > 1 then
        return "bounds[" .. i .. "]: expected a fraction of the window, 0 to 1"
      end
    end
  end
  if opts.layouts ~= nil then return L.check(opts.layouts) end
end

-- The source text of the module that returned layouts. nil if no module did.
local function module_source(layouts)
  for name, value in pairs(package.loaded) do
    if value == layouts then
      local file = name:gsub("%.", "/")
      for template in package.path:gmatch("[^;]+") do
        local text = read_file((template:gsub("%?", file)))
        if text then return text end
      end
    end
  end
  return nil
end

-- Lua source that returns the layouts. Lanes sends a layouts file without
-- changes. Lanes serializes layouts from init.lua, but it can't serialize a
-- function. In that case, this returns nil and the mistake.
local function layouts_source(layouts)
  local source = module_source(layouts)
  if source then return source end
  local text, place = L.serialize(layouts, "layouts")
  if text == nil then
    return nil, place .. ": a function needs the layouts in a file of their own, loaded with require"
  end
  return "return " .. text
end

-- Sets modal_text and bundle_text. Returns the problem if it can't.
local function prepare()
  local layouts, err = layouts_source(M.options.layouts)
  if layouts == nil then return "fix the setup in init.lua: " .. err end
  local dir = install_dir()
  local init, layout = read_file(dir .. "/init.lua"), read_file(dir .. "/layout.lua")
  local choices = read_file(dir .. "/choices.lua")
  modal_text = read_file(dir .. "/modal.sh")
  if not (init and layout and choices and modal_text) then
    return "init.lua, layout.lua, choices.lua or modal.sh is missing from " .. dir
  end
  bundle_text = L.bundle{
    init = init, layout = layout, choices = choices,
    layouts = layouts, open = M.options.open, path = package.path,
  }
end

function M.setup(opts)
  opts = opts or {}
  local mistake = check_options(opts)
  if mistake then
    setup_error = "fix the setup in init.lua: " .. mistake
  else
    for k, v in pairs(opts) do M.options[k] = v end
    setup_error = prepare()
  end
  if setup_error then rex.log("error", "lanes: " .. setup_error) end

  rex.action{
    name        = "lanes_new",
    title       = "Lanes: New Worktree…",
    description = "Create a worktree for the repo in the focused pane and open it in its own session or tab.",
    category    = "Lanes",
    keywords    = "git worktree branch create new worktrunk wt agent",
    run = new_worktree,
  }

  rex.action{
    name        = "lanes_remove",
    title       = "Lanes: Remove Worktree…",
    description = "Remove a worktree of the repo in the focused pane and close its session or tab.",
    category    = "Lanes",
    keywords    = "git worktree delete remove worktrunk wt",
    run = remove_worktree,
  }

  return M
end

-- The bundle calls this function, in the `rex do` that the modal runs, with the
-- config the actions need: { layouts, open }.
function M.session_actions(config)
  M.options.layouts = config.layouts
  M.options.open = config.open or "session"

  rex.action{
    name  = "lanes_open",
    title = "Lanes: Open Session or Tab",
    args  = { path = "string", branch = "string", main = "string", repo = "string?", agent = "string?", quiet = "boolean?" },
    run = open_lane,
  }

  rex.action{
    name  = "lanes_close",
    title = "Lanes: Close Session or Tab",
    args  = { path = "string", main = "string" },
    run = function(ctx, args) return M.close(ctx, args.path, args.main) end,
  }
end

return M
