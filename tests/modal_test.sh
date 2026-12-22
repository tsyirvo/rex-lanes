#!/usr/bin/env bash
#
# Tests for modal.sh, with real git and wt and a fake rex. Run from the repo root:
#
#   /bin/bash tests/modal_test.sh

set -uo pipefail

ROOT=$PWD
command -v wt >/dev/null || { echo "wt not found on PATH"; exit 1; }
command -v jq >/dev/null || { echo "jq not found on PATH"; exit 1; }

WORK=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

# Nothing from the machine's git or wt configuration may reach a test, nor the
# repo-specific variables that git sets for its hooks, such as GIT_INDEX_FILE.
# shellcheck disable=SC2046 # one variable name per word
unset $(git rev-parse --local-env-vars)
export HOME=$WORK/home XDG_CONFIG_HOME=$WORK/home/.config
export GIT_CONFIG_GLOBAL=$WORK/home/.gitconfig GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
mkdir -p "$HOME" "$WORK/bin"

cat >"$WORK/bin/rex" <<'FAKE'
#!/usr/bin/env bash
case "$1 ${2-}" in
  "client ls"|"client inspect") exit 0 ;;
  "skill status") echo '{}'; exit 0 ;;
esac
cat >/dev/null
echo "$*" >>"$FAKE_DIR/rex.log"
echo '{}'
FAKE
chmod +x "$WORK/bin/rex"
export PATH=$WORK/bin:$PATH

passed=0 failed=0 sequence=0

fail() { echo "    $*"; exit 1; }
eq() { [[ $1 == "$2" ]] || fail "${3-value}: expected [$2], got [$1]"; }
has() { [[ $1 == *"$2"* ]] || fail "${3-value}: expected [$2] in [$1]"; }
lacks() { [[ $1 != *"$2"* ]] || fail "${3-value}: unexpected [$2] in [$1]"; }

test_case() {
  sequence=$((sequence + 1))
  local dir=$WORK/$sequence
  mkdir -p "$dir/fake"
  export FAKE_DIR=$dir/fake
  REPO=$dir/repo
  if (
    git init -q -b main "$REPO" && cd "$REPO" && git commit -q --allow-empty -m init || exit 1
    "$2"
  ); then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $1"
  fi
}

# Runs modal.sh from directory FROM, as init.lua does. Sets MODAL_STATUS and
# MODAL_OUTPUT.
run_modal() {
  local from=$1 mode=$2
  shift 2
  MODAL_OUTPUT=$(cd "$from" && "$BASH" -c "$(cat "$ROOT/modal.sh")" \
    lanes "$mode" "" BUNDLE "$@" </dev/null 2>&1)
  MODAL_STATUS=$?
}

# Creates a worktree for NAME from the pane in directory FROM.
create() {
  local name=$1 from=${2-$REPO}
  run_modal "$from" create "$name" "$(git -C "$from" branch --show-current)" "" "$REPO" repo
  eq "$MODAL_STATUS" 0 "modal status, output: $MODAL_OUTPUT"
}

# Prints what the jq filter finds in the choices.
choice() {
  run_modal "${2-$REPO}" choices list
  [[ $MODAL_STATUS == 0 ]] || fail "choices: $MODAL_OUTPUT"
  jq -r "$1" <<<"$MODAL_OUTPUT"
}

kind_of() { run_modal "$REPO" kind "$1"; echo "$MODAL_OUTPUT"; }

worktree_of() { echo "$REPO.${1//\//-}"; }
head_of() { git -C "$1" rev-parse HEAD; }
worktree_count() { git -C "$REPO" worktree list | wc -l | tr -d ' '; }
rex_calls() { cat "$FAKE_DIR/rex.log" 2>/dev/null; }

commit_on() {
  git -C "$REPO" switch -q -c "$1" && git -C "$REPO" commit -q --allow-empty -m "${2-work on $1}"
  git -C "$REPO" switch -q main
}

# Importing an existing branch

imports_a_branch_with_commits() {
  commit_on has-work
  local before; before=$(git rev-parse has-work)
  create has-work
  eq "$(head_of "$(worktree_of has-work)")" "$before" "worktree head"
  eq "$(git rev-parse has-work)" "$before" "branch"
  has "$(rex_calls)" "branch=has-work" "session"
  lacks "$MODAL_OUTPUT" "--create" "wt call"
}

imports_an_empty_branch_without_moving_it() {
  git branch empty
  git commit -q --allow-empty -m "main moves on"
  local before; before=$(git rev-parse empty)
  create empty
  eq "$(head_of "$(worktree_of empty)")" "$before" "worktree head"
}

imports_a_branch_with_a_slash() {
  commit_on feature/slashed
  create feature/slashed
  eq "$(git -C "$(worktree_of feature/slashed)" branch --show-current)" feature/slashed
}

imports_without_using_the_focused_pane_as_a_base() {
  git commit -q --allow-empty -m second
  git branch older HEAD~1
  git worktree add -q -b other "$REPO.other"
  git -C "$REPO.other" commit -q --allow-empty -m "on other"
  create older "$REPO.other"
  eq "$(head_of "$(worktree_of older)")" "$(git rev-parse main~1)" "worktree head"
}

tracks_a_remote_only_branch() {
  git init -q --bare "$REPO.origin"
  git remote add origin "$REPO.origin"
  commit_on remote-only
  git push -q origin remote-only
  git branch -qD remote-only
  git fetch -q origin
  create remote-only
  eq "$(git -C "$(worktree_of remote-only)" rev-parse --abbrev-ref '@{upstream}')" origin/remote-only
}

refuses_a_folder_that_is_in_the_way() {
  git branch blocked
  mkdir "$(worktree_of blocked)"
  echo keep >"$(worktree_of blocked)/file"
  run_modal "$REPO" create blocked main "" "$REPO" repo
  eq "$MODAL_STATUS" 1 "modal status"
  has "$MODAL_OUTPUT" "wt switch failed"
  eq "$(cat "$(worktree_of blocked)/file")" keep "the folder's file"
  eq "$(rex_calls)" "" "rex calls"
}

creates_a_new_branch_from_the_focused_pane() {
  git worktree add -q -b other "$REPO.other"
  git -C "$REPO.other" commit -q --allow-empty -m "on other"
  create stacked "$REPO.other"
  eq "$(head_of "$(worktree_of stacked)")" "$(git rev-parse other)" "worktree head"
}

opens_the_lane_with_the_chosen_agent() {
  run_modal "$REPO" create fresh main "codex --full-auto" "$REPO" forge-name
  has "$(rex_calls)" "lanes_open path=$(worktree_of fresh) branch=fresh main=$REPO repo=forge-name agent=codex --full-auto"
}

opening_a_worktree_prints_the_result_and_leaves_the_switch_to_init() {
  run_modal "$REPO" open "$REPO" main "$REPO" repo
  eq "$MODAL_OUTPUT" "{}" "output"
  has "$(rex_calls)" "quiet=true"
  lacks "$(rex_calls)" "agent="
  run_modal "$REPO" open "$REPO" main "$REPO" repo ""
  has "$(rex_calls)" "agent=" "no agent chosen"
}

# Removing

removes_a_worktree_and_closes_its_lane() {
  git worktree add -q -b merged "$REPO.merged"
  run_modal "$REPO.merged" remove "$REPO.merged" "$REPO"
  eq "$MODAL_STATUS" 0 "modal status, output: $MODAL_OUTPUT"
  eq "$(worktree_count)" 1 "worktrees"
  has "$(rex_calls)" "lanes_close path=$REPO.merged main=$REPO"
}

removes_the_selected_path_when_its_branch_moves() {
  git worktree add -q -b selected "$REPO.selected"
  git -C "$REPO.selected" switch -qc replacement
  git worktree add -q "$REPO.other" selected
  run_modal "$REPO" remove "$REPO.selected" "$REPO"
  eq "$MODAL_STATUS" 0 "modal status, output: $MODAL_OUTPUT"
  [[ ! -d $REPO.selected ]] || fail "selected worktree still exists"
  eq "$(git -C "$REPO.other" branch --show-current)" selected "other worktree's branch"
  has "$(rex_calls)" "lanes_close path=$REPO.selected"
}

keeps_a_worktree_with_uncommitted_changes() {
  git worktree add -q -b dirty "$REPO.dirty"
  echo work >"$REPO.dirty/file"
  run_modal "$REPO" remove "$REPO.dirty" "$REPO"
  eq "$MODAL_STATUS" 1 "modal status"
  eq "$(cat "$REPO.dirty/file")" work "the file"
  eq "$(rex_calls)" "" "rex calls"
}

# The choices

lists_branches_without_a_worktree_newest_first() {
  git worktree add -q -b attached "$REPO.attached"
  GIT_COMMITTER_DATE="2020-01-01T00:00:00" commit_on a-older
  GIT_COMMITTER_DATE="2021-01-01T00:00:00" commit_on z-newer
  eq "$(choice '[.branches[].name] | join(",")')" z-newer,a-older "branches"
  eq "$(choice '[.worktrees[].name] | join(",")')" main,attached "worktrees"
}

describes_a_choice_by_its_last_commit() {
  GIT_COMMITTER_DATE="$(($(date +%s) - 3 * 86400)) +0000" commit_on three-days "a	tabbed subject"
  eq "$(choice '.branches[0] | .age + "|" + .subject')" "3d|a tabbed subject"
}

marks_a_worktree_with_uncommitted_changes() {
  git worktree add -q -b dirty "$REPO.dirty"
  echo work >"$REPO.dirty/file"
  eq "$(choice '[.worktrees[] | select(.changed) | .name] | join(",")')" dirty
}

hides_the_default_branch_whatever_its_name() {
  eq "$(choice '[.worktrees[] | select(.hidden) | .name] | join(",")')" main "worktrees"
  git branch trunk
  wt config state default-branch set trunk >/dev/null 2>&1
  eq "$(choice '[.worktrees[], .branches[] | select(.hidden) | .name] | join(",")')" trunk "after the change"
}

bases_a_new_branch_on_the_focused_pane() {
  git worktree add -q -b other "$REPO.other"
  eq "$(choice .base "$REPO.other")" other "branch"
  git -C "$REPO.other" switch -q --detach
  eq "$(choice .base "$REPO.other")" "$(head_of "$REPO.other")" "detached HEAD"
  eq "$(choice .main "$REPO.other")" "$REPO" "main checkout"
}

lists_a_checkout_without_a_commit() {
  git switch -q --orphan no-commits
  eq "$(choice '.worktrees[0] | .name + "|" + .subject + "|" + .age')" "no-commits||"
}

offers_a_worktree_with_a_deleted_folder_only_for_removal() {
  git worktree add -q -b gone "$REPO.gone"
  rm -rf "$REPO.gone"
  eq "$(choice '.worktrees[] | select(.name == "gone") | "\(.hidden)|\(.age)|\(.path)"')" "true||$REPO.gone"
  run_modal "$REPO" remove "$REPO.gone" "$REPO"
  eq "$MODAL_STATUS" 0 "modal status, output: $MODAL_OUTPUT"
  eq "$(worktree_count)" 1 "worktrees"
}

finds_the_main_checkout_on_a_detached_head() {
  git switch -q --detach
  eq "$(choice .main)" "$REPO"
}

lists_a_branch_by_its_name_when_a_tag_shares_it() {
  commit_on shared
  git tag shared shared
  eq "$(choice '.branches[].name')" shared
}

offers_only_agents_on_path() {
  run_modal "$REPO" choices list "git --flag" no-such-agent
  eq "$(jq -r '.agents | join(",")' <<<"$MODAL_OUTPUT")" "git --flag"
}

refuses_an_unknown_wt_schema() {
  mkdir "$FAKE_DIR/bin"
  printf '#!/bin/sh\necho "{\\"schema\\": 99}"\n' >"$FAKE_DIR/bin/wt"
  chmod +x "$FAKE_DIR/bin/wt"
  PATH=$FAKE_DIR/bin:$PATH run_modal "$REPO" choices list
  eq "$MODAL_STATUS" 1 "modal status"
  has "$MODAL_OUTPUT" "this wt prints schema 99. Update Lanes or WorkTrunk."
}

refuses_a_folder_outside_a_repository() {
  run_modal "$HOME" choices list
  eq "$MODAL_STATUS" 1 "modal status"
  eq "$MODAL_OUTPUT" "not a git repository: $HOME"
}

tells_what_a_typed_name_is() {
  commit_on local-branch
  git update-ref refs/remotes/origin/remote-branch HEAD
  eq "$(kind_of local-branch)" local
  eq "$(kind_of remote-branch)" remote
  eq "$(kind_of fresh)" new
  eq "$(kind_of 'not..valid')" invalid
}

for name in \
  imports_a_branch_with_commits \
  imports_an_empty_branch_without_moving_it \
  imports_a_branch_with_a_slash \
  imports_without_using_the_focused_pane_as_a_base \
  tracks_a_remote_only_branch \
  refuses_a_folder_that_is_in_the_way \
  creates_a_new_branch_from_the_focused_pane \
  opens_the_lane_with_the_chosen_agent \
  opening_a_worktree_prints_the_result_and_leaves_the_switch_to_init \
  removes_a_worktree_and_closes_its_lane \
  removes_the_selected_path_when_its_branch_moves \
  keeps_a_worktree_with_uncommitted_changes \
  lists_branches_without_a_worktree_newest_first \
  describes_a_choice_by_its_last_commit \
  marks_a_worktree_with_uncommitted_changes \
  hides_the_default_branch_whatever_its_name \
  bases_a_new_branch_on_the_focused_pane \
  lists_a_checkout_without_a_commit \
  offers_a_worktree_with_a_deleted_folder_only_for_removal \
  finds_the_main_checkout_on_a_detached_head \
  lists_a_branch_by_its_name_when_a_tag_shares_it \
  offers_only_agents_on_path \
  refuses_an_unknown_wt_schema \
  refuses_a_folder_outside_a_repository \
  tells_what_a_typed_name_is
do
  test_case "$name" "$name"
done

echo "$passed passed, $failed failed"
[[ $failed -eq 0 ]]
