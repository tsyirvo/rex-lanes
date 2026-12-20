#!/usr/bin/env bash
#
# The worktree modal. init.lua gives the text of picker.sh and this file to
# bash -c, so a remote host needs no copy. The floating terminal starts in the
# repo:
#
#   bash -c "$(cat picker.sh modal.sh)" lanes MODE CLIENT BUNDLE [ARG...]
#
#   new CLIENT BUNDLE rex             pick or type a branch, pick an agent, create
#   new CLIENT BUNDLE list AGENT...   or open its session or tab
#   remove CLIENT BUNDLE              pick a worktree, `wt remove` it, close its session or tab
#   create CLIENT BUNDLE NAME BASE AGENT   create the worktree of a branch, open its session or tab
#
# lanes_new_native runs these without a window, and reads what they print:
#
#   choices CLIENT BUNDLE rex | list AGENT...   worktrees, branches and agents, as JSON
#   kind CLIENT BUNDLE NAME                     what branch_kind says
#   open CLIENT BUNDLE PATH NAME MAIN REPO [AGENT]   the result of lanes_open
#
# CLIENT is the Rex client that opened the modal, or "" if it is not known.
# BUNDLE is Lua that defines lanes_open and lanes_close (see init.lua). They run
# on this machine with `rex do`, and they switch that client to the session or tab.
#
# The agent list has the agents that Rex supports (rex) or the given commands
# (list), then "terminal only". An agent shows only if its program is on PATH.
#
# Kept to bash 3.2, the one macOS ships: an empty array is never expanded.

set -uo pipefail

dim()  { printf '\033[2m%s\033[0m\n' "$*"; }
hold() { printf '\n\033[31m%s\033[0m\n\033[2mpress any key to close\033[0m' "$*"; read -rsn1; exit 1; }

# Nobody can press a key in a terminal without a window.
case ${1-} in
  choices | kind | open) hold() { printf '%s\n' "$*"; exit 1; } ;;
esac

for tool in wt fzf jq git rex; do
  command -v "$tool" >/dev/null 2>&1 || hold "$tool not found on PATH"
done
# Linux distributions have a different program with the name rex, a Perl tool.
# Find this problem here, before the script makes a worktree.
rex client ls >/dev/null 2>&1 || hold "The rex on PATH ($(command -v rex)) can't reach Rex. Is it the Rex CLI?"

# shellcheck disable=SC2054 # --with-nth=1,2 is one argument
FZF_OPTS=("${FZF_LOOK[@]}" --delimiter=$'\t' --with-nth=1,2)

# The `wt list --format=json` layout this script reads.
WT_SCHEMA=2

# Runs an action from the bundle.
rexdo() { rex ${CLIENT:+-C "$CLIENT"} "do" - --action "$@" <<<"$BUNDLE"; }

# Reads the repo with one `wt list`. Sets WORKTREES, one line per worktree:
# branch, path (with ~), "main" or "", absolute path. Sets MAIN to the main
# checkout's path, REPO to the forge's name for the repo ("" without a forge),
# and DEFAULT_BRANCH to the repo's default branch ("" if wt can't tell).
load() {
  local json
  json=$(command wt list --format=json 2>/dev/null) || hold "wt list failed"
  local schema
  schema=$(jq -r '.schema // "none"' <<<"$json")
  [[ $schema == "$WT_SCHEMA" ]] \
    || hold "Lanes reads schema $WT_SCHEMA of wt list's JSON, but this wt prints schema $schema. Update Lanes or WorkTrunk."
  WORKTREES=$(jq -r --arg home "$HOME" '
    .items[] | select(.worktree != null and .branch != null)
    | [.branch, (.worktree.path | sub("^" + $home; "~")),
       (if .worktree.main then "main" else "" end), .worktree.path]
    | @tsv' <<<"$json")
  REPO=$(jq -r '.repo.forge.name // empty' <<<"$json")
  DEFAULT_BRANCH=$(jq -r '.repo.default_branch // empty' <<<"$json")
  MAIN=$(awk -F'\t' '$3 == "main" { print $4; exit }' <<<"$WORKTREES")
}

path_of() { awk -F'\t' -v b="$1" '$1 == b { print $4; exit }' <<<"$WORKTREES"; }

# The agent commands to offer, one per line: the agents Rex supports, or the
# configured list, each only when its program is on PATH. Rex names an agent
# by its command (claude, codex, opencode, pi). A name that is not a command
# fails the PATH check and is left out, so it can never be offered broken.
agents() {
  local a
  if [[ $AGENT_SOURCE == rex ]]; then
    rex skill status --json 2>/dev/null | jq -r '.harnesses[]?.id' 2>/dev/null
  else
    for a in ${AGENT_LIST[@]+"${AGENT_LIST[@]}"}; do printf '%s\n' "$a"; done
  fi | while IFS= read -r a; do
    if [[ -n $a ]] && command -v "${a%% *}" >/dev/null 2>&1; then printf '%s\n' "$a"; fi
  done
}

pick_agent() {
  local name=$1 choice
  choice=$({ agents | awk '{ print $0 "\t" }'; printf '\tterminal only\n'; } \
    | fzf "${FZF_OPTS[@]}" --no-sort \
      --prompt='agent ❯ ' \
      --header="Agent for $name · ↵ pick · esc cancel") || return 1
  printf '%s' "${choice%%$'\t'*}"
}

choices() {
  local list base branches
  list=$(command wt list --format=json 2>/dev/null) || hold "wt list failed"
  base=$(base_ref)
  branches=$(git for-each-ref refs/heads --sort=-committerdate \
    --format='%(refname:lstrip=2)%09%(worktreepath)%09%(committerdate:unix)%09%(subject)')
  jq -nc --arg schema "$WT_SCHEMA" --arg base "$base" --argjson list "$list" \
    --arg branches "$branches" --arg agents "$(agents)" '
    def short_age:
      ((now - tonumber) / 60 | floor) as $minutes
      | if $minutes < 60 then "\([$minutes, 0] | max)m"
        elif $minutes < 1440 then "\($minutes / 60 | floor)h"
        elif $minutes < 10080 then "\($minutes / 1440 | floor)d"
        elif $minutes < 525600 then "\($minutes / 10080 | floor)w"
        else "\($minutes / 525600 | floor)y" end;
    if ($list.schema | tostring) != $schema then error("unexpected wt list schema") else . end
    | ($list.repo.default_branch // "") as $default
    | [$list.items[] | select(.worktree != null and .branch != null)] as $worktrees
    | [$branches | split("\n")[] | split("\t")
       | { name: .[0], free: (.[1] == ""), age: (.[2] | short_age), subject: (.[3:] | join(" ")), hidden: (.[0] == $default) }] as $refs
    | (INDEX($refs[]; .name)) as $ref
    | {
        base: $base,
        repo: ($list.repo.forge.name // ""),
        main: ([$worktrees[] | select(.worktree.main) | .worktree.path][0] // ""),
        worktrees: [$worktrees[] | {
          name: .branch, path: .worktree.path, hidden: (.branch == $default),
          age: ($ref[.branch].age // ""), subject: ($ref[.branch].subject // ""),
          changed: ([.worktree.changes | .staged, .modified, .untracked, .renamed, .deleted, .conflicted] | any)
        }],
        branches: [$refs[] | select(.free) | del(.free)],
        agents: ($agents | split("\n") | map(select(. != "")))
      }' 2>&1 || exit 1
}

# Opens the session or tab for a worktree. Without an agent, a missing one comes
# back as needs_agent: ask for one, then try again with it ("" = none).
open_session() {
  local path=$1 name=$2 out agent
  local args=(lanes_open "path=$path" "branch=$name" "main=$MAIN" "repo=$REPO")
  [[ $# -gt 2 ]] && args+=("agent=$3")
  out=$(rexdo "${args[@]}") || hold "Could not switch to the session or tab for $name (see above).
If the session is in the sidebar, turn on Rex → Settings → Rex Server → Remote Control to switch to it automatically."
  if jq -e '.needs_agent == true' >/dev/null 2>&1 <<<"$out"; then
    agent=$(pick_agent "$name") || exit 0
    open_session "$path" "$name" "$agent"
  fi
}

# A new branch builds on what the focused pane has checked out: its branch,
# or its commit on a detached HEAD. This shell runs in that pane's directory.
base_ref() {
  local base
  base=$(git branch --show-current)
  [[ -n $base ]] || base=$(git rev-parse HEAD) || return 1
  printf '%s' "$base"
}

# Creates the worktree of a branch and opens its session or tab.
create() {
  local name=$1 base=$2 agent=$3 out path
  # wt checks out a branch that exists here or on a remote, and makes a
  # tracking branch for a remote one.
  local switch_args=("$name" --no-cd --format=json)
  [[ $(branch_kind "$name") == new ]] && switch_args+=(--create --base "$base")

  # Hooks run here, where their output is visible: wt prints them on stderr
  # and only the JSON result on stdout. --no-cd: this shell is not the one
  # that will live in the worktree.
  dim "wt switch ${switch_args[*]}"
  out=$(command wt switch "${switch_args[@]}") \
    || hold "wt switch failed (see above)"
  path=$(jq -r '.path // empty' <<<"$out")
  [[ -n $path ]] || hold "WorkTrunk reported no worktree for $name"
  open_session "$path" "$name" "$agent"
}

new() {
  local version_problem name path agent base
  version_problem=$(fzf_version_problem)
  [[ -z $version_problem ]] || hold "$version_problem"
  load

  base=$(base_ref) || hold "Can't tell which commit to branch from"

  name=$(pick_branch "$base" "$WORKTREES" "$DEFAULT_BRANCH") || exit 0

  path=$(path_of "$name")
  if [[ -n $path ]]; then
    # Existing worktree: switch to its session or tab. An agent is asked for
    # only when one has to be built.
    open_session "$path" "$name"
    return
  fi

  [[ $(branch_kind "$name") == invalid ]] && hold "Not a valid branch name: $name"
  agent=$(pick_agent "$name") || exit 0
  create "$name" "$base" "$agent"
}

remove() {
  local cands sel name path
  load
  cands=$(awk -F'\t' '$3 != "main"' <<<"$WORKTREES")
  [[ -n $cands ]] || { dim "No worktrees to remove besides the main checkout."; sleep 1.5; exit 0; }

  sel=$(fzf "${FZF_OPTS[@]}" \
      --prompt='remove worktree ❯ ' \
      --header='↵ remove · refused with uncommitted changes · an unmerged branch is kept · esc cancel' \
      --preview='git -C {4} -c color.status=always status --short --branch; echo; git -C {4} log --oneline --color=always -8' \
      --preview-window=down,50% \
      <<<"$cands") || exit 0
  name=${sel%%$'\t'*}
  path=$(path_of "$name")

  # -C main: wt never has to move this shell out of the worktree it deletes.
  # Without --foreground, wt runs its checks and hooks here, moves the worktree
  # to its trash and returns; freeing the disk space carries on in the
  # background, so nobody waits for it. wt says itself when it keeps a branch.
  dim "wt remove $name"
  command wt remove -C "$MAIN" "$name" || hold "wt remove failed (see above)"

  # Shown before the session closes: the modal may live in that session.
  printf '\n\033[32m✓ Removed %s\033[0m\n' "$name"
  sleep 1

  rexdo lanes_close "path=$path" "branch=$name" "main=$MAIN" "repo=$REPO" >/dev/null \
    || hold "Removed $name, but could not close its Rex session or tab"
}

CLIENT=${2-} BUNDLE=${3-}

# A remote server knows the app by a different ID. Without -C, Rex uses the only
# connected app.
if [[ -n $CLIENT ]] && ! rex client inspect "$CLIENT" >/dev/null 2>&1; then CLIENT=; fi

case ${1-} in
  new | choices)
    mode=$1
    AGENT_SOURCE=${4-rex}
    shift $(($# < 4 ? $# : 4))
    AGENT_LIST=("$@")
    "$mode" ;;
  remove) remove ;;
  create)
    load
    create "$4" "$5" "$6" ;;
  kind) branch_kind "$4" ;;
  open)
    args=(lanes_open "path=$4" "branch=$5" "main=$6" "repo=$7" quiet=true)
    [[ $# -gt 7 ]] && args+=("agent=$8")
    rexdo "${args[@]}" ;;
  *) hold "usage: new CLIENT BUNDLE rex | new CLIENT BUNDLE list AGENT... | remove CLIENT BUNDLE" ;;
esac
