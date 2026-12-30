-- What there is to pick from in the command palette: the worktrees and the
-- branches of a repository, from what `modal.sh choices` prints. Nothing here
-- calls Rex, so the tests can run this file under plain Lua 5.1.

local C = {}

local function short_age(seconds)
  local minutes = math.max(math.floor(seconds / 60), 0)
  if minutes < 60 then return minutes .. "m" end
  if minutes < 1440 then return math.floor(minutes / 60) .. "h" end
  if minutes < 10080 then return math.floor(minutes / 1440) .. "d" end
  if minutes < 525600 then return math.floor(minutes / 10080) .. "w" end
  return math.floor(minutes / 525600) .. "y"
end

-- The repo's name on its forge. "" for a remote that is a local folder.
local function forge_name(url)
  local hosted = url:match("^%a[%w+.-]*://") or url:match("^[^/]+:")
  if not hosted or url:match("^file:") then return "" end
  return ((url:match("([^/:]+)/*$") or ""):gsub("%.git$", ""))
end

local function read_lines(text)
  local read = { base = "", url = "", worktrees = {}, refs = {}, changed = {} }
  local worktree
  local keywords = {
    base     = function(rest) read.base = rest end,
    worktree = function(rest)
      worktree = { path = rest }
      read.worktrees[#read.worktrees + 1] = worktree
    end,
    branch   = function(rest) worktree.branch = (rest:gsub("^refs/heads/", "")) end,
    bare     = function() worktree.bare = true end,
    prunable = function() worktree.prunable = true end,
    changed  = function(rest) read.changed[rest] = true end,
    ref      = function(rest)
      local time, name, target, subject = rest:match("^(%d+) ([^:]+):(%S*) ?(.*)$")
      if name == "refs/remotes/origin/HEAD" then
        read.origin_default = (target:gsub("^refs/remotes/origin/", ""))
      elseif name then
        read.refs[#read.refs + 1] = {
          name = (name:gsub("^refs/heads/", "")), time = tonumber(time), subject = (subject:gsub("\t", " ")),
        }
      end
    end,
    ["worktrunk.default-branch"] = function(rest) read.wt_default = rest end,
    ["remote.origin.url"]        = function(rest) read.url = rest end,
  }
  for line in text:gmatch("[^\r\n]+") do
    local keyword, rest = line:match("^(%S+) ?(.*)$")
    if keywords[keyword] then keywords[keyword](rest) end
  end
  return read
end

-- The main checkout. A bare repository has none, so there it is the worktree on
-- the default branch, as for wt.
local function main_path(worktrees, default)
  local first = worktrees[1]
  if first and not first.bare then return first.path end
  for _, w in ipairs(worktrees) do
    if w.branch == default then return w.path end
  end
  return ""
end

-- Returns:
--   base       what a new branch builds on: the pane's branch, or its commit
--   repo       the repo's name on its forge, or ""
--   main       the path of the main checkout, or ""
--   worktrees  the main checkout, then the newest commit first:
--              { name, path, age, subject, hidden, changed }
--   branches   those without a worktree, the newest commit first:
--              { name, age, subject, hidden }
-- hidden is for the default branch, and for a worktree whose folder is gone.
-- changed is only ever true when the script was asked for changes.
function C.parse(text, now)
  local read = read_lines(text)
  local default = read.wt_default or read.origin_default
  local choices = {
    base = read.base, repo = forge_name(read.url), main = main_path(read.worktrees, default),
    worktrees = {}, branches = {},
  }

  local checkouts = {}
  for _, w in ipairs(read.worktrees) do
    if w.branch then checkouts[w.branch] = w end
  end

  local function add_worktree(w, age, subject)
    table.insert(choices.worktrees, w.path == choices.main and 1 or #choices.worktrees + 1, {
      name = w.branch, path = w.path, age = age, subject = subject,
      hidden = w.branch == default or w.prunable == true,
      changed = read.changed[w.path] == true,
    })
  end

  for _, ref in ipairs(read.refs) do
    local age, checkout = short_age(now - ref.time), checkouts[ref.name]
    if checkout then
      add_worktree(checkout, age, ref.subject)
      checkouts[ref.name] = nil
    else
      choices.branches[#choices.branches + 1] = {
        name = ref.name, age = age, subject = ref.subject, hidden = ref.name == default,
      }
    end
  end
  -- A branch without a commit has no ref.
  for _, w in ipairs(read.worktrees) do
    if w.branch and checkouts[w.branch] == w then add_worktree(w, "", "") end
  end
  return choices
end

return C
