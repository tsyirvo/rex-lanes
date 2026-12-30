-- Tests for choices.lua and the choices mode of modal.sh together, with real
-- git. Run from the repo root with Lua 5.1:
--
--   lua tests/choices_test.lua

package.path = "./?.lua;" .. package.path
local C = require("choices")

local ROOT = assert(os.getenv("PWD"), "PWD is not set")

local function shell(command)
  local out = os.tmpname()
  local status = os.execute("(" .. command .. ") >" .. out .. " 2>&1")
  local f = assert(io.open(out))
  local text = f:read("*a")
  f:close()
  os.remove(out)
  return text, status == 0
end

local function sh(command)
  local text, ok = shell(command)
  if not ok then error(command .. "\n" .. text, 2) end
  return (text:gsub("%s+$", ""))
end

local WORK = sh("cd \"$(mktemp -d)\" && pwd -P")

-- Nothing from the machine's git configuration may reach a test, nor the
-- repo-specific variables that git sets for its hooks, such as GIT_INDEX_FILE.
local ENV = table.concat({
  "unset $(git rev-parse --local-env-vars);",
  "export HOME=" .. WORK, "GIT_CONFIG_GLOBAL=" .. WORK .. "/.gitconfig GIT_CONFIG_NOSYSTEM=1",
  "GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com",
  "GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com;",
}, " ")

local passed, failed, sequence = 0, 0, 0
local REPO

local function run(command) return sh(ENV .. "cd " .. REPO .. " && " .. command) end

local function test(name, fn)
  sequence = sequence + 1
  REPO = WORK .. "/" .. sequence .. "/repo"
  local ok, err = pcall(function()
    sh(ENV .. "git init -q -b main " .. REPO)
    run("git commit -q --allow-empty -m init && git config worktrunk.default-branch main")
    fn()
  end)
  if ok then
    passed = passed + 1
  else
    failed = failed + 1
    print("FAIL " .. name .. "\n     " .. tostring(err))
  end
end

local function eq(actual, expected, what)
  if actual ~= expected then
    error((what or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- What the script prints, run with the few programs a Rex server has on PATH.
local function read(from, args)
  return shell(ENV .. "script=$(cat " .. ROOT .. "/modal.sh); cd " .. (from or REPO)
    .. " && PATH=/usr/bin:/bin /bin/bash -c \"$script\" lanes choices '' '' " .. (args or ""))
end

local function choices(from, args)
  local text, ok = read(from, args)
  if not ok then error("choices: " .. text, 2) end
  return C.parse(text, os.time())
end

local function names(list, field)
  local found = {}
  for _, choice in ipairs(list) do
    if field == nil or choice[field] then found[#found + 1] = choice.name end
  end
  return table.concat(found, ",")
end

local function commit_on(branch, date, subject)
  run(("git switch -q -c %s && GIT_COMMITTER_DATE='%s' git commit -q --allow-empty -m '%s' && git switch -q main")
    :format(branch, date, subject or "work"))
end

test("branches without a worktree come newest first, then by name", function()
  commit_on("a-older", "2020-01-01T00:00:00")
  commit_on("z-newer", "2021-01-01T00:00:00")
  commit_on("b-newer", "2021-01-01T00:00:00")
  local c = choices()
  eq(names(c.branches), "b-newer,z-newer,a-older")
  eq(names(c.worktrees), "main")
end)

test("worktrees come newest first, after the main checkout", function()
  commit_on("a-older", "2020-01-01T00:00:00")
  commit_on("z-newer", "2099-01-01T00:00:00")
  run("git worktree add -q ../a a-older && git worktree add -q '../z z' z-newer")
  local c = choices()
  eq(names(c.worktrees), "main,z-newer,a-older")
  eq(c.worktrees[2].path, WORK .. "/" .. sequence .. "/z z")
  eq(names(c.branches), "")
end)

test("a choice is described by its last commit", function()
  commit_on("three-days", (os.time() - 3 * 86400) .. " +0000", "a\ttabbed: subject")
  local branch = choices().branches[1]
  eq(branch.age, "3d")
  eq(branch.subject, "a tabbed: subject")
end)

test("ages use one unit", function()
  local now = 1800000000
  for seconds, age in pairs({
    [-5] = "0m", [59 * 60] = "59m", [3600] = "1h", [86400] = "1d", [7 * 86400] = "1w", [365 * 86400] = "1y",
  }) do
    eq(C.parse(("ref %d refs/heads/b: work"):format(now - seconds), now).branches[1].age, age)
  end
end)

test("only a read with changes marks worktrees with uncommitted changes", function()
  run("git worktree add -q -b clean ../clean && git worktree add -q -b dirty '../dirty one' && touch '../dirty one/file'")
  eq(names(choices(nil, "changes").worktrees, "changed"), "dirty")
  eq(names(choices().worktrees, "changed"), "")
end)

test("the default branch is hidden, as wt knows it, else as origin has it", function()
  run("git branch trunk")
  eq(names(choices().worktrees, "hidden"), "main")
  run("git config worktrunk.default-branch trunk")
  eq(names(choices().branches, "hidden"), "trunk")
  eq(names(choices().worktrees, "hidden"), "")
  run("git config --unset worktrunk.default-branch && git update-ref refs/remotes/origin/main HEAD")
  run("git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main")
  eq(names(choices().worktrees, "hidden"), "main")
  eq(names(choices().branches), "trunk", "origin/HEAD is not a branch to pick")
end)

test("a new branch builds on the focused pane", function()
  run("git worktree add -q -b other ../other")
  eq(choices(REPO .. "/../other").base, "other")
  eq(choices(REPO .. "/../other").main, REPO)
  run("git -C ../other switch -q --detach")
  eq(choices(REPO .. "/../other").base, run("git rev-parse HEAD"))
end)

test("a checkout without a commit is listed", function()
  run("git switch -q --orphan no-commits")
  local worktree = choices().worktrees[1]
  eq(worktree.name, "no-commits")
  eq(worktree.age .. worktree.subject, "")
end)

test("a worktree with a deleted folder is hidden", function()
  run("git worktree add -q -b gone ../gone && rm -rf ../gone")
  local c = choices(nil, "changes")
  eq(names(c.worktrees, "hidden"), "main,gone")
  eq(names(c.worktrees, "changed"), "")
end)

test("the main checkout is found on a detached HEAD", function()
  run("git switch -q --detach")
  eq(choices().main, REPO)
end)

test("in a bare repository, the main checkout is the default branch's worktree", function()
  run("git clone -q --bare . ../bare && cd ../bare && git config worktrunk.default-branch main")
  run("cd ../bare && git worktree add -q -b a-first ../a-first && git worktree add -q ../trunk main")
  eq(choices(REPO .. "/../a-first").main, WORK .. "/" .. sequence .. "/trunk")
end)

test("a branch keeps its name when a tag shares it", function()
  commit_on("shared", "2021-01-01T00:00:00")
  run("git tag shared shared")
  eq(names(choices().branches), "shared")
end)

test("the repo has the name in origin's URL, but a folder gives none", function()
  eq(choices().repo, "", "no remote")
  run("git remote add origin x")
  for url, name in pairs({
    ["git@github.com:me/my-app.git"] = "my-app",
    ["https://gitlab.example.com/group/sub/my.app/"] = "my.app",
    ["ssh://git@host:2222/me/app.git"] = "app",
    ["/srv/git/app.git"] = "",
    ["file:///srv/git/app.git"] = "",
  }) do
    run("git remote set-url origin " .. url)
    eq(choices().repo, name, url)
  end
end)

test("a folder outside a repository is refused", function()
  local text, ok = read(WORK)
  eq(ok, false)
  eq(text, "not a git repository: " .. WORK .. "\n")
end)

os.execute("rm -rf '" .. WORK .. "'")

print(("%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
