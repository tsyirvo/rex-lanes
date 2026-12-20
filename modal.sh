#!/usr/bin/env bash
#
# The part of Lanes that runs on the pane's machine, in the pane's directory.
# init.lua gives the text of this file to bash -c, so a remote host needs no copy:
#
#   bash -c "$(cat modal.sh)" lanes MODE CLIENT BUNDLE [ARG...]
#
# Without a window. init.lua reads what these print:
#
#   choices rex | list AGENT...          worktrees, branches and agents, as JSON
#   kind NAME                            invalid, local, remote or new
#   open PATH NAME MAIN REPO [AGENT]     the result of lanes_open
#
# In a floating terminal, which shows wt and its hooks:
#
#   create NAME BASE AGENT MAIN REPO     create a worktree, open its session or tab
#   remove NAME PATH MAIN REPO           remove a worktree, close its session or tab
#
# CLIENT is the Rex client that opened the modal, or "" if it is not known.
# BUNDLE is Lua that defines lanes_open and lanes_close (see init.lua). They run
# on this machine with `rex do`, and they switch that client to the session or tab.
#
# Kept to bash 3.2, the one macOS ships: an empty array is never expanded.

set -uo pipefail

MODE=${1-} CLIENT=${2-} BUNDLE=${3-}
shift $(($# < 3 ? $# : 3))

dim() { printf '\033[2m%s\033[0m\n' "$*"; }

# Nobody can press a key in a terminal without a window.
hold() {
  case $MODE in
    create | remove) printf '\n\033[31m%s\033[0m\n\033[2mpress any key to close\033[0m' "$*"; read -rsn1 ;;
    *) printf '%s\n' "$*" ;;
  esac
  exit 1
}

for tool in wt jq git rex; do
  command -v "$tool" >/dev/null 2>&1 || hold "$tool not found on PATH"
done
# Linux distributions have a different program with the name rex, a Perl tool.
# Find this problem here, before the script makes a worktree.
rex client ls >/dev/null 2>&1 || hold "The rex on PATH ($(command -v rex)) can't reach Rex. Is it the Rex CLI?"

# A remote server knows the app by a different ID. Without -C, Rex uses the only
# connected app.
if [[ -n $CLIENT ]] && ! rex client inspect "$CLIENT" >/dev/null 2>&1; then CLIENT=; fi

# The `wt list --format=json` layout this script reads.
WT_SCHEMA=2

# Runs an action from the bundle.
rexdo() { rex ${CLIENT:+-C "$CLIENT"} "do" - --action "$@" <<<"$BUNDLE"; }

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

choices() {
  local list schema base branches
  git rev-parse --git-dir >/dev/null 2>&1 || hold "not a git repository: $PWD"
  list=$(command wt list --format=json 2>/dev/null) || hold "wt list failed"
  schema=$(jq -r '.schema // "none"' <<<"$list")
  [[ $schema == "$WT_SCHEMA" ]] \
    || hold "Lanes reads schema $WT_SCHEMA of wt list's JSON, but this wt prints schema $schema. Update Lanes or WorkTrunk."

  # A new branch builds on what the focused pane has checked out: its branch,
  # or its commit on a detached HEAD.
  base=$(git branch --show-current)
  [[ -n $base ]] || base=$(git rev-parse HEAD) || hold "Can't tell which commit to branch from"

  # lstrip=2, not refname:short: a tag with the same name makes the short form
  # heads/NAME, which is not the branch's name.
  branches=$(git for-each-ref refs/heads --sort=-committerdate \
    --format='%(refname:lstrip=2)%09%(worktreepath)%09%(committerdate:unix)%09%(subject)')

  # On standard input, because a long list of branches doesn't fit in an argument.
  printf '%s\n%s' "$list" "$(jq -Rs . <<<"$branches")" \
    | jq -sc --arg base "$base" --arg agents "$(agents "$@")" '
    def short_age:
      ((now - tonumber) / 60 | floor) as $minutes
      | if $minutes < 60 then "\([$minutes, 0] | max)m"
        elif $minutes < 1440 then "\($minutes / 60 | floor)h"
        elif $minutes < 10080 then "\($minutes / 1440 | floor)d"
        elif $minutes < 525600 then "\($minutes / 10080 | floor)w"
        else "\($minutes / 525600 | floor)y" end;
    def lines: split("\n") | map(select(. != ""));
    .[0] as $list
    | ($list.repo.default_branch // "") as $default
    | [.[1] | lines[] | split("\t") | {
        name: .[0], free: (.[1] == ""), age: (.[2] | short_age),
        subject: (.[3:] | join(" ")), hidden: (.[0] == $default)
      }] as $branches
    | INDEX($branches[]; .name) as $by_name
    | {
        base: $base,
        repo: ($list.repo.forge.name // ""),
        main: ([$list.items[].worktree | select(.main?) | .path][0] // ""),
        worktrees: [$list.items[] | select(.worktree != null and .branch != null) | {
          name: .branch, path: .worktree.path, hidden: (.branch == $default),
          age: ($by_name[.branch].age // ""), subject: ($by_name[.branch].subject // ""),
          changed: ([.worktree.changes | .staged, .modified, .untracked, .renamed, .deleted, .conflicted] | any)
        }],
        branches: [$branches[] | select(.free) | del(.free)],
        agents: ($agents | lines)
      }'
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

# Without an agent, a missing session or tab comes back as needs_agent. init.lua
# does the switch, which then needs no Remote Control.
open() {
  local args=("path=$1" "branch=$2" "main=$3" "repo=$4" quiet=true)
  [[ $# -gt 4 ]] && args+=("agent=$5")
  rexdo lanes_open "${args[@]}"
}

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
  rexdo lanes_open "path=$path" "branch=$name" "main=$main" "repo=$repo" "agent=$agent" >/dev/null \
    || hold "Could not switch to the session or tab for $name (see above).
If the session is in the sidebar, turn on Rex → Settings → Rex Server → Remote Control to switch to it automatically."
}

remove() {
  local name=$1 path=$2 main=$3 repo=$4
  # -C main: wt never has to move this shell out of the worktree it deletes.
  # Without --foreground, wt runs its checks and hooks here, moves the worktree
  # to its trash and returns; freeing the disk space carries on in the
  # background, so nobody waits for it. wt says itself when it keeps a branch.
  dim "wt remove $name"
  command wt remove -C "$main" "$path" || hold "wt remove failed (see above)"

  # Shown before the session closes: the modal may live in that session.
  printf '\n\033[32m✓ Removed %s\033[0m\n' "$name"
  sleep 1

  rexdo lanes_close "path=$path" "branch=$name" "main=$main" "repo=$repo" >/dev/null \
    || hold "Removed $name, but could not close its Rex session or tab"
}

case $MODE in
  choices | kind | open | create | remove) "$MODE" "$@" ;;
  *) hold "unknown mode: $MODE" ;;
esac
