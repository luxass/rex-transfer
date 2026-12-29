-- POSIX sh fragments run on the checkout host. Git reads the real object store
-- as an alternate; even write-tree and bundle unbundle stay private in preview.
local M = {}

M.scratch = [[
tmp=$(mktemp -d /tmp/pi-transfer-checkout.XXXXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
objects=$(git rev-parse --path-format=absolute --git-path objects)
case "$objects" in *:*) fail 'Unsupported Git object path';; esac
mkdir "$tmp/objects"
export GIT_OBJECT_DIRECTORY="$tmp/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects"
]]

M.idle = [[
git_dir=$(git rev-parse --absolute-git-dir)
for state in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD REBASE_HEAD BISECT_START rebase-apply rebase-merge \
    sequencer index.lock HEAD.lock packed-refs.lock pi-transfer-pending; do
  [ ! -e "$git_dir/$state" ] || fail 'Checkout has an active Git operation'
done
]]

M.open = [[
cd "$ROOT"
[ -d .git ] && [ ! -L .git ] && [ ! -e .git/commondir ] || fail 'Expected a Git checkout at the destination'
[ "$(git rev-parse --show-toplevel)" = "$ROOT" ] || fail 'Destination checkout root changed'
export GIT_DIR="$ROOT/.git" GIT_WORK_TREE="$ROOT"
check_filters
]] .. M.idle .. [[
[ ! -e .git/info/sparse-checkout ] || fail 'Cannot reuse a sparse checkout'
[ -f .git/index ] && [ ! -L .git/index ] || fail 'Expected a regular Git index'
[ -z "$(git ls-files -u)" ] || fail 'Destination has unresolved files'
current=$(current_branch)
head=$(git rev-parse --verify HEAD)
[ -n "$current" ] && [ -n "$BRANCH" ] || fail 'Checkout reuse requires named branches'
git check-ref-format "refs/heads/$BRANCH"
case "$BRANCH" in -*|HEAD) fail 'Invalid source branch';; esac
[ ! -e ".git/refs/heads/$BRANCH.lock" ] || fail 'Destination branch is locked'
head_tree=$(git rev-parse "$head^{tree}")
]]

-- Do not trust stat-cache hits or assume-unchanged flags. Rebuild a private
-- index from the staged tree, then read the worktree including untracked files.
M.inspect = [[
export GIT_INDEX_FILE="$tmp/index"
cp .git/index "$GIT_INDEX_FILE"
git ls-files -v --stage >"$tmp/entries"
if grep -Eq '^([a-zS] |. 160000 )' "$tmp/entries"; then
  fail 'Cannot reuse a checkout with hidden index entries or submodules'
fi
staged=$(git write-tree)
rm "$GIT_INDEX_FILE"
git read-tree "$staged"
git add -A -- >/dev/null
work=$(git write-tree)
unset GIT_INDEX_FILE
]]

M.compare = [[
ref="refs/heads/$BRANCH"
switch=no
tip=$head
if [ "$current" != "$BRANCH" ]; then
  [ "$head_tree" = "$staged" ] && [ "$staged" = "$work" ] || fail 'Cannot switch a dirty checkout'
  if git show-ref --verify --quiet "$ref"; then
    switch=switch
    tip=$(git rev-parse --verify "$ref")
    owner=$(git for-each-ref --format='%(worktreepath)' "$ref")
    [ -z "$owner" ] || fail 'Source branch is in use by another worktree'
  else
    git merge-base "$head" "$BASE" >/dev/null || fail 'Different repository: no shared history'
    switch=create
    tip=$BASE
  fi
fi
git merge-base "$tip" "$BASE" >/dev/null || fail 'Different repository: no shared history'
counts=$(git rev-list --left-right --count "$tip...$BASE")
set -- $counts
ahead=$1
behind=$2
[ "$ahead" = 0 ] || [ "$behind" = 0 ] || fail "Merge required: $ahead local and $behind incoming commits"
final=$BASE
[ "$ahead" = 0 ] || final=$tip

# --no-renames checks both names. Keep the two index deltas separate: a
# working edit can undo a staged change without making either safe to replace.
paths() {
  git diff --no-ext-diff --no-textconv --no-renames --name-only "$1" "$2" -- >"$tmp/$3"
}
paths "$head" "$staged" staged
paths "$staged" "$work" working
git ls-files --others --exclude-standard >"$tmp/untracked"
awk 'FILENAME == ARGV[1] {newfile[$0]=1; next} !($0 in newfile)' "$tmp/untracked" "$tmp/working" >"$tmp/unstaged"
paths "$head" "$tip" switching
paths "$tip" "$final" forwarding
paths "$BASE" "$final" committed
paths "$BASE" "$TREE" incoming
git ls-files --others --ignored --exclude-standard >"$tmp/ignored"
cat "$tmp/staged" "$tmp/working" "$tmp/untracked" >"$tmp/local"
cat "$tmp/switching" "$tmp/forwarding" "$tmp/incoming" >"$tmp/changes"
# Reject Git C-quoted names rather than misinterpreting escapes as separators.
# Fold case conservatively for case-insensitive destination filesystems.
collisions() {
  awk '
    /^"/ { print "Unsupported quoted Git path"; exit }
    {
      path = tolower($0); sub(/\/$/, "", path)
      if (FILENAME == ARGV[1]) files[path] = 1
      else if (path in files || path in directories) { print $0; exit }
      while (sub(/\/[^\/]*$/, "", path)) {
        if (FILENAME == ARGV[1]) directories[path] = 1
        else if (path in files) { print $0; exit }
      }
    }
  ' "$tmp/$1" "$tmp/$2"
}
blocker=$(collisions ignored changes)
[ -z "$blocker" ] || fail "Incoming change overlaps an ignored path: $blocker"
blocker=$(collisions local changes)
[ -n "$blocker" ] || blocker=$(collisions committed incoming)
[ -z "$blocker" ] || fail "Both changed this file; automatic combination not attempted: $blocker"

# Compute both postconditions without updating HEAD, the real index or files.
# Two-tree read-tree carries disjoint entries through, never a three-way merge.
project() {
  git read-tree "$1"
  git read-tree -i -m "$head" "$final"
}
export GIT_INDEX_FILE="$tmp/projected"
project "$staged"
after_index=$(git write-tree)
project "$work"
git read-tree -i -m "$BASE" "$TREE"
after_work=$(git write-tree)
unset GIT_INDEX_FILE
git ls-tree -r "$after_work" >"$tmp/tree"
if grep -q '^160000 ' "$tmp/tree"; then fail 'Cannot transfer submodules into a checkout'; fi
if [ -n "$PREFIX" ]; then
  [ "$(git cat-file -t "$after_work:${PREFIX%/}")" = tree ] || fail 'Missing destination working directory'
fi
identity=$(ls -di .git)
fingerprint=$(printf '%s\n' "$ROOT" "$PREFIX" "$identity" "$current" "$head" "$BRANCH" "$tip" "$switch" \
  "$BASE" "$TREE" "$staged" "$work" "$after_index" "$after_work" | git hash-object --stdin)
]]

M.describe = [[
printf 'fingerprint=%s\nindex=%s\nwork=%s\nfinal=%s\n' "$fingerprint" "$after_index" "$after_work" "$final"
printf 'line=Reuse %s at %.12s\n' "$current" "$head"
if [ "$switch" = create ]; then
  printf 'line=Create %s at %.12s and switch from %s\n' "$BRANCH" "$BASE" "$current"
  printf 'action=Create %s, switch from %s and move\n' "$BRANCH" "$current"
elif [ "$switch" = switch ]; then
  printf 'line=Switch from %s to %s at %.12s\n' "$current" "$BRANCH" "$tip"
  printf 'action=Switch from %s to %s and move\n' "$current" "$BRANCH"
elif [ "$head_tree" != "$staged" ] || [ "$staged" != "$work" ]; then
  printf 'action=Keep local edits and move here\n'
elif [ "$behind" != 0 ]; then
  printf 'action=Fast-forward and move\n'
else
  printf 'action=Move here\n'
fi
if [ "$behind" != 0 ]; then
  printf 'line=Fast-forward %s by %s commits: %.12s..%.12s\n' "$BRANCH" "$behind" "$tip" "$BASE"
elif [ "$ahead" != 0 ]; then
  printf 'line=Keep %s local commits on %s at %.12s\n' "$ahead" "$BRANCH" "$tip"
fi
describe_paths() {
  awk -v label="$2" 'NR <= 20 {print "line=" label ": " $0} END {if (NR > 20) print "line=and " NR-20 " more"}' "$tmp/$1"
}
describe_paths staged 'Keep staged'
describe_paths unstaged 'Keep unstaged'
describe_paths untracked 'Keep untracked'
# Preserve the exact path set, not just the first 20 displayed entries.
awk '{print "untracked=" $0}' "$tmp/untracked"
describe_paths committed 'Keep committed'
describe_paths switching 'Switch branch'
describe_paths forwarding 'Fast-forward'
describe_paths incoming 'Apply incoming edit'
]]

M.revalidate = [[
[ "$fingerprint" = "$APPROVED" ] && [ "$final" = "$FINAL" ] && \
  [ "$after_index" = "$EXPECTED_INDEX" ] && [ "$after_work" = "$EXPECTED_WORK" ] || \
  fail 'Destination changed since preview; review again'
unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
]]

M.apply = [[
if [ "$switch" = create ]; then
  git switch -q --no-overwrite-ignore --no-track -c "$BRANCH" "$BASE"
elif [ "$switch" = switch ]; then
  git switch -q --no-overwrite-ignore "$BRANCH"
fi
[ "$(current_branch)" = "$BRANCH" ] && [ "$(git rev-parse HEAD)" = "$tip" ] || fail 'Branch changed during restore'
if [ "$behind" != 0 ]; then
  git read-tree -m -u "$tip" "$BASE"
  git update-ref "$ref" "$BASE" "$tip"
fi
# The real index now reflects the approved branch. Apply snapshot edits through
# a separate index so incoming files arrive unstaged, including on an ahead tip.
export GIT_INDEX_FILE="$tmp/incoming-index"
git read-tree "$final"
git update-index -q --refresh >/dev/null || [ "$?" = 1 ]
git read-tree -m -u "$BASE" "$TREE"
unset GIT_INDEX_FILE
]]

M.verify = [[
[ "$(current_branch)" = "$BRANCH" ] && [ "$(git rev-parse HEAD)" = "$FINAL" ] || fail 'Destination branch changed'
export GIT_INDEX_FILE="$tmp/verify"
cp .git/index "$GIT_INDEX_FILE"
[ "$(git write-tree)" = "$EXPECTED_INDEX" ] || fail 'Destination staging changed'
rm "$GIT_INDEX_FILE"
git read-tree "$EXPECTED_INDEX"
git read-tree -i -m "$BASE" "$TREE"
# A switch can remove .gitignore and expose thousands of pre-existing
# build artifacts. Check only the projected files and approved local extras.
git add -u -- >/dev/null
if [ -n "$LOCAL_EXTRAS" ]; then
  printf '%s\n' "$LOCAL_EXTRAS" | git --literal-pathspecs add -f --pathspec-from-file=-
fi
git diff --no-renames --name-only --diff-filter=D "$BASE" "$TREE" >"$tmp/deleted"
while IFS= read -r path; do
  [ ! -L "$path" ] && { [ ! -e "$path" ] || [ -d "$path" ]; } || fail 'Incoming deletion was not applied'
done <"$tmp/deleted"
[ "$(git write-tree)" = "$EXPECTED_WORK" ] || fail 'Destination files differ from preview'
if [ -n "$PREFIX" ]; then
  [ "$(cd "$ROOT/$PREFIX" && pwd -P)" = "$ROOT/${PREFIX%/}" ] || fail 'Unsafe destination working directory'
fi
]]

return M
