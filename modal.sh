#!/usr/bin/env bash
#
# The part of Lanes that runs on the pane's machine, in the pane's directory.
# init.lua gives the text of this file to bash -c, so a remote host needs no copy:
#
#   bash -c "$(cat modal.sh)" lanes MODE BUNDLE [ARG...]
#
# Without a window. init.lua reads what these print:
#
#   choices [changes]                    worktrees and branches, for choices.lua
#   target NAME AGENTS                   invalid, local, remote or new, then agents
#   find PATH NAME MAIN REPO AGENTS      the result of lanes_open, then agents
#   open PATH NAME MAIN REPO AGENT       the result of lanes_open
#
# AGENTS is `rex` or `list AGENT...`. The agents on PATH follow the first line,
# one per line.
#
# In a floating terminal, which shows wt and its hooks:
#
#   create NAME BASE AGENT MAIN REPO     create a worktree, open its session or tab
#   remove PATH MAIN                     remove a worktree, close its session or tab
#
# BUNDLE is Lua that defines lanes_open and lanes_close (see init.lua). They run
# on this machine with `rex do`, and they switch the app that shows the modal to
# the session or tab.
#
# Kept to bash 3.2, the one macOS ships: an empty array is never expanded.

set -uo pipefail

MODE=${1-} BUNDLE=${2-}
shift $(($# < 2 ? $# : 2))

dim() { printf '\033[2m%s\033[0m\n' "$*"; }

# Nobody can press a key in a terminal without a window.
hold() {
  case $MODE in
    create | remove) printf '\n\033[31m%s\033[0m\n\033[2mpress any key to close\033[0m' "$*"; read -rsn1 ;;
    *) printf '%s\n' "$*" ;;
  esac
  exit 1
}

# choices can run with the PATH of the Rex server, which has only the system's
# programs, so it needs nothing but git.
if [[ $MODE != choices ]]; then
  for tool in wt jq git rex; do
    command -v "$tool" >/dev/null 2>&1 || hold "$tool not found on PATH"
  done
fi
# Linux distributions have a different program with the name rex, a Perl tool.
# Find this problem here, before the script makes a worktree. The other modes
# skip the check, because the person waits for them with nothing on screen.
case $MODE in
  find | open | create | remove)
    rex client ls >/dev/null 2>&1 || hold "The rex on PATH ($(command -v rex)) can't reach Rex. Is it the Rex CLI?" ;;
esac

# Runs an action from the bundle.
rexdo() { rex "do" - --action "$@" <<<"$BUNDLE"; }

# The same, for the app that shows the modal. Each server gives an app a
# different ID, so init.lua can't pass one that a remote server knows. Without
# -C, Rex refuses to choose when two apps are connected, such as the remote
# machine's own app and the one in use.
rexdo_here() {
  local app
  app=$(rex block inspect "${REX_BLOCK-}" --json 2>/dev/null | jq -r '.block.owner // empty')
  rex ${app:+-C "$app"} "do" - --action "$@" <<<"$BUNDLE"
}

# The agent commands to offer, one per line: the agents Rex supports (rex), or
# the given commands (list), each only when its program is on PATH. Rex names an
# agent by its command (claude, codex, opencode, pi). A name that is not a
# command fails the PATH check and is left out, so it can never be offered broken.
agents() {
  local source=$1 agent
  shift
  if [[ $source == rex ]]; then
    rex skill status --json 2>/dev/null | jq -r '.harnesses[]?.id' 2>/dev/null
  elif [[ $# -gt 0 ]]; then
    printf '%s\n' "$@"
  fi | while IFS= read -r agent; do
    if command -v "${agent%% *}" >/dev/null 2>&1; then printf '%s\n' "$agent"; fi
  done
}

# Prints a line for the path when its worktree has uncommitted changes.
changed() {
  local status
  status=$(git --no-optional-locks -C "$1" status --porcelain --untracked-files=normal 2>/dev/null)
  [[ -z $status ]] || printf 'changed %s\n' "$1"
}

all_changed() {
  local line
  git worktree list --porcelain | {
    while IFS= read -r line; do
      [[ $line == "worktree "* ]] || continue
      changed "${line#worktree }" &
    done
    wait
  }
}

# Not `wt list`: after each commit on the default branch, it compares every
# branch with that branch again, which takes seconds. The palette waits for this.
choices() {
  local base
  base=$(git branch --show-current 2>/dev/null) || hold "not a git repository: $PWD"
  # A new branch builds on what the focused pane has checked out: its branch,
  # or its commit on a detached HEAD.
  [[ -n $base ]] || base=$(git rev-parse HEAD) || hold "Can't tell which commit to branch from"
  printf 'base %s\n' "$base"

  exec 3< <(git worktree list --porcelain)
  exec 4< <(git config --get-regexp '^(worktrunk\.default-branch|remote\.origin\.url)$')
  exec 5< <([[ ${1-} != changes ]] || all_changed)
  git for-each-ref --sort=refname --sort=-committerdate \
    --format='ref %(committerdate:unix) %(refname):%(symref) %(subject)' \
    refs/heads refs/remotes/origin/HEAD || hold "Can't list the branches"
  cat <&3
  cat <&4
  cat <&5
}

kind() {
  local name=$1
  if ! git check-ref-format --branch "$name" >/dev/null 2>&1; then
    echo invalid
  elif git show-ref --quiet --verify "refs/heads/$name"; then
    echo local
  elif [[ -n $(git for-each-ref --count=1 --format=x "refs/remotes/*/$name") ]]; then
    echo remote
  else
    echo new
  fi
}

target() {
  local name=$1
  shift
  exec 3< <(agents "$@")
  kind "$name"
  cat <&3
}

# init.lua does the switch, which then needs no Remote Control.
lane() { rexdo lanes_open "path=$1" "branch=$2" "main=$3" "repo=$4" quiet=true "${@:5}"; }

# Without an agent, a missing session or tab comes back as needs_agent.
find() {
  exec 3< <(agents "${@:5}")
  lane "${@:1:4}" || exit 1
  cat <&3
}

open() { lane "${@:1:4}" "agent=$5"; }

create() {
  local name=$1 base=$2 agent=$3 main=$4 repo=$5 out path
  # wt checks out a branch that exists here or on a remote, and makes a
  # tracking branch for a remote one.
  local switch_args=("$name" --no-cd --format=json)
  [[ $(kind "$name") == new ]] && switch_args+=(--create --base "$base")

  # Hooks run here, where their output is visible: wt prints them on stderr
  # and only the JSON result on stdout. --no-cd: this shell is not the one
  # that will live in the worktree.
  dim "wt switch ${switch_args[*]}"
  out=$(command wt switch "${switch_args[@]}") \
    || hold "wt switch failed (see above)"
  path=$(jq -r '.path // empty' <<<"$out")
  [[ -n $path ]] || hold "WorkTrunk reported no worktree for $name"
  rexdo_here lanes_open "path=$path" "branch=$name" "main=$main" "repo=$repo" "agent=$agent" >/dev/null \
    || hold "Could not switch to the session or tab for $name (see above).
If the session is in the sidebar, turn on Rex → Settings → Rex Server → Remote Control to switch to it automatically."
}

remove() {
  local path=$1 main=$2
  # -C main: wt never has to move this shell out of the worktree it deletes.
  # Without --foreground, wt runs its checks and hooks here, moves the worktree
  # to its trash and returns; freeing the disk space carries on in the
  # background, so nobody waits for it. wt says itself when it keeps a branch.
  dim "wt remove $path"
  command wt remove -C "$main" "$path" || hold "wt remove failed (see above)"

  # Shown before the session closes: the modal may live in that session.
  printf '\n\033[32m✓ Removed %s\033[0m\n' "$path"
  sleep 1

  rexdo_here lanes_close "path=$path" "main=$main" >/dev/null \
    || hold "Removed $path, but could not close its Rex session or tab"
}

case $MODE in
  choices | target | find | open | create | remove) "$MODE" "$@" ;;
  *) hold "unknown mode: $MODE" ;;
esac
