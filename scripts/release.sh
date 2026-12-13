#!/bin/bash
set -Eeuo pipefail

# Releases are fully scripted: nothing may open a pager or editor and wait for input.
export PAGER=cat GIT_PAGER=cat GH_PAGER=cat EDITOR=true VISUAL=true GIT_EDITOR=true GH_EDITOR=true

# End-to-end release of the Digia Engage Video Engine for iOS (the DigiaVideoEngine pod)
# to the Digia CocoaPods spec repo.
#
# Usage:
#   ./scripts/release.sh [flags] <version>
#
# Examples:
#   ./scripts/release.sh --dry-run 0.1.0     # simulate in a throwaway clone, touch nothing
#   ./scripts/release.sh --no-commit 0.1.0   # bump + test + lint here, then stop
#   ./scripts/release.sh 0.1.0               # the real thing
#
# Live mode commits and pushes the release files, pushes two tags on the release commit:
# video-engine-<version> (the tag DigiaVideoEngine.podspec points at) and the plain SemVer tag
# <version>, which is what a SwiftPM `from: "<version>"` dependency resolves. It then creates a
# GitHub Release and pushes the podspec to the Digia spec repo. None of that can be undone.
#
# CocoaPods trunk went read-only on 2026-12-02, so it is not used.

readonly EXPECTED_BRANCH="${RELEASE_BRANCH:-main}"
readonly COMPONENT="Digia Engage Video Engine (iOS)"
readonly POD_NAME="DigiaVideoEngine"
readonly PODSPEC="DigiaVideoEngine.podspec"
readonly SCHEME="DigiaVideoEngine"
readonly CHANGELOG="CHANGELOG.md"
readonly TAG_PREFIX="video-engine-"
readonly SPEC_REPO_SLUG="Digia-Technology-Private-Limited/digia-podspecs"
readonly SPEC_REPO_URL="https://github.com/$SPEC_REPO_SLUG.git"
readonly -a RELEASE_FILES=("$PODSPEC" "$CHANGELOG")

VERSION=""
DRY_RUN=0
NO_COMMIT=0
ALLOW_DIRTY=0
SKIP_TESTS=0
SKIP_CHANGELOG_CHECK=0
BRANCH=""
BASE_VERSION=""
GH_REPO=""
SPEC_REPO=""       # local name of the registered spec repo whose URL is $SPEC_REPO_URL
RELEASE_COMMIT=""
RELEASE_URL=""
NOTES_FILE=""
RUN_DIR=""
WORK_DIR=""        # where bump/test/lint run: the checkout, or a disposable clone for --dry-run
STEP_NUMBER=0
CURRENT_STEP="Startup"
NEXT_STEP="Fix the reported problem and rerun the release command."

usage() {
  sed -n '/^# Usage:/,/^# GitHub Release and pushes/p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Flags:
  --dry-run               Simulate everything in a disposable clone; no writes, no publish.
  --no-commit             Bump, test and lint in this checkout, then stop.
  --allow-dirty           Skip the clean-tree guard (only with --dry-run or --no-commit).
  --skip-changelog-check  Proceed when CHANGELOG.md has no [Unreleased] or [<version>] section.
  --skip-tests            Skip the xcodebuild test run.
  -h, --help              Show this help.

Environment:
  IOS_TEST_DESTINATION    xcodebuild destination for the tests (default: first available iPhone simulator).
  RELEASE_BRANCH          Release from a branch other than main.

Before running:
  - main must match origin/main and the tree must be clean.
  - gh must be authenticated, and the Digia spec repo registered with CocoaPods:
      pod repo add digia https://github.com/Digia-Technology-Private-Limited/digia-podspecs.git
    (any local name works; the script finds it by URL).
EOF
}

cleanup() { [ -z "$RUN_DIR" ] || rm -rf "$RUN_DIR"; }
trap cleanup EXIT

fail() {
  echo "" >&2
  echo "✗ Failed during: $CURRENT_STEP" >&2
  echo "  $1" >&2
  echo "  Next: $NEXT_STEP" >&2
  exit 1
}

on_error() {
  local status=$1 line=$2
  trap - ERR
  echo "" >&2
  echo "✗ Failed during: $CURRENT_STEP (exit $status, line $line)" >&2
  echo "  Next: $NEXT_STEP" >&2
  exit "$status"
}
trap 'on_error $? $LINENO' ERR

run_step() {
  local label=$1 next=$2
  shift 2
  STEP_NUMBER=$((STEP_NUMBER + 1))
  CURRENT_STEP=$label
  NEXT_STEP=$next
  echo ""
  echo "[$STEP_NUMBER] $label"
  "$@"
  echo "✓ $label"
}

run_quietly() {
  local log=$1
  shift
  if ! "$@" > "$log" 2>&1; then
    echo "Command failed: $*" >&2
    tail -n 40 "$log" >&2
    fail "See the log above ($log)."
  fi
}

# ── SemVer ────────────────────────────────────────────────────────────────────

validate_semver() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]]
}

# 0 when $1 > $2 under SemVer precedence.
semver_is_greater() {
  local a=$1 b=$2 a_core b_core a_pre="" b_pre="" i max x y
  local -a ai bi
  a_core=${a%%-*}; b_core=${b%%-*}
  [[ "$a" == *-* ]] && a_pre=${a#*-}
  [[ "$b" == *-* ]] && b_pre=${b#*-}
  IFS=. read -ra ai <<< "$a_core"
  IFS=. read -ra bi <<< "$b_core"
  for i in 0 1 2; do
    ((10#${ai[$i]} != 10#${bi[$i]})) && { ((10#${ai[$i]} > 10#${bi[$i]})); return; }
  done
  [ -z "$a_pre" ] && [ -z "$b_pre" ] && return 1
  [ -z "$a_pre" ] && return 0
  [ -z "$b_pre" ] && return 1
  IFS=. read -ra ai <<< "$a_pre"
  IFS=. read -ra bi <<< "$b_pre"
  max=${#ai[@]}; [ "${#bi[@]}" -gt "$max" ] && max=${#bi[@]}
  for ((i = 0; i < max; i++)); do
    [ "$i" -ge "${#ai[@]}" ] && return 1
    [ "$i" -ge "${#bi[@]}" ] && return 0
    x=${ai[$i]}; y=${bi[$i]}
    [ "$x" = "$y" ] && continue
    if [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]]; then ((10#$x > 10#$y)); return; fi
    [[ "$x" =~ ^[0-9]+$ ]] && return 1
    [[ "$y" =~ ^[0-9]+$ ]] && return 0
    [[ "$x" > "$y" ]]; return
  done
  return 1
}

greatest_remote_version() {
  local ref v best=""
  while read -r _ ref; do
    v=${ref#refs/tags/}
    [[ "$v" == "$TAG_PREFIX"* ]] || continue
    v=${v#"$TAG_PREFIX"}
    validate_semver "$v" || continue
    if [ -z "$best" ] || semver_is_greater "$v" "$best"; then best=$v; fi
  done <<< "$1"
  echo "$best"
}

# ── Preflight ─────────────────────────────────────────────────────────────────

podspec_version() { sed -nE "s/^[[:space:]]*s\\.version[[:space:]]*=[[:space:]]*'([^']*)'.*/\\1/p" "$1" | head -n 1; }

find_spec_repo() {
  local list
  list=$(LANG=en_US.UTF-8 pod repo list 2>/dev/null) || fail "'pod repo list' failed."
  SPEC_REPO=$(awk -v url="$SPEC_REPO_URL" '
    /^[^ -].*[^ ]$/ && $0 !~ /^- / { name = $0 }
    /- URL:/ && $3 == url { print name; exit }
  ' <<< "$list")
  [ -n "$SPEC_REPO" ] || fail "No CocoaPods spec repo with URL $SPEC_REPO_URL is registered. Run: pod repo add digia $SPEC_REPO_URL"
  echo "    Spec repo: $SPEC_REPO"
}

# As in the core scripts: the changelog may carry uncommitted edits (the release commit takes
# them), but nothing else may be changed, staged or untracked, and the version file must match HEAD.
assert_no_unrelated_changes() {
  local path
  [ "$ALLOW_DIRTY" -eq 0 ] || { echo "    --allow-dirty: skipping clean worktree checks." >&2; return 0; }
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case " ${RELEASE_FILES[*]} " in *" $path "*) ;; *) fail "Tracked change '$path' is outside the release files. Commit, stash or restore it first." ;; esac
  done < <(git diff --name-only HEAD --; git diff --cached --name-only --)
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    fail "Untracked path '$path' could contaminate the release. Commit, ignore or remove it first."
  done < <(git ls-files --others --exclude-standard)
  git diff --quiet HEAD -- "$PODSPEC" \
    || fail "$PODSPEC has local changes. It must match HEAD; run: git checkout -- $PODSPEC"
}

validate_preflight() {
  local cmd path remote_head remote_tags latest top_section origin_url
  for cmd in awk cp curl git gh grep pod ruby sed mktemp xcodebuild xcrun; do
    command -v "$cmd" >/dev/null 2>&1 || fail "Required command '$cmd' is not on PATH."
  done
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "Not a git worktree."

  BRANCH=$(git branch --show-current)
  if [ "$ALLOW_DIRTY" -eq 1 ]; then
    [ "$BRANCH" = "$EXPECTED_BRANCH" ] || echo "    ⚠️  --allow-dirty: on '$BRANCH', not '$EXPECTED_BRANCH'." >&2
  else
    [ "$BRANCH" = "$EXPECTED_BRANCH" ] || fail "Releases run from '$EXPECTED_BRANCH'; on '${BRANCH:-detached HEAD}'. (RELEASE_BRANCH=<branch> overrides.)"
  fi
  origin_url=$(git remote get-url origin) || fail "Remote 'origin' is not configured."
  GH_REPO=$(sed -E 's#^(git@[^:]+:|ssh://git@[^/]+/|https://[^/]+/)##; s#\.git$##' <<< "$origin_url")
  [[ "$GH_REPO" == */* ]] || fail "Cannot derive owner/repo from origin '$origin_url'."
  git var GIT_AUTHOR_IDENT >/dev/null 2>&1 || fail "Git author identity is not configured."
  for path in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do
    [ ! -e "$(git rev-parse --git-path "$path")" ] || fail "A git operation is in progress ($path)."
  done
  assert_no_unrelated_changes

  git show "HEAD:$PODSPEC" > "$RUN_DIR/head.podspec"
  BASE_VERSION=$(podspec_version "$RUN_DIR/head.podspec")
  [ -n "$BASE_VERSION" ] || fail "No s.version in HEAD:$PODSPEC."
  validate_semver "$BASE_VERSION" || fail "HEAD version '$BASE_VERSION' is not SemVer."
  # Equal is allowed: the version may already be bumped in the files but never released.
  if [ "$VERSION" != "$BASE_VERSION" ]; then
    semver_is_greater "$VERSION" "$BASE_VERSION" || fail "$VERSION must be greater than the current version $BASE_VERSION."
  fi

  top_section=$(grep -m 1 -E '^## \[[^]]+\]' "$CHANGELOG" | sed -E 's/^## \[([^]]+)\].*/\1/' || true)
  if [ "$top_section" != "Unreleased" ] && [ "$top_section" != "$VERSION" ]; then
    if [ "$SKIP_CHANGELOG_CHECK" -eq 1 ]; then
      echo "    ⚠️  --skip-changelog-check: top section is [$top_section], proceeding." >&2
    else
      fail "Top CHANGELOG.md section is [$top_section]; expected [Unreleased] or [$VERSION]."
    fi
  fi

  git show-ref --verify --quiet "refs/tags/$TAG_PREFIX$VERSION" && fail "Local tag $TAG_PREFIX$VERSION already exists."
  git show-ref --verify --quiet "refs/tags/$VERSION" && fail "Local tag $VERSION (the SwiftPM tag) already exists."
  remote_tags=$(git ls-remote --tags --refs origin)
  grep -q "refs/tags/$TAG_PREFIX$VERSION\$" <<< "$remote_tags" && fail "Remote tag $TAG_PREFIX$VERSION already exists."
  grep -q "refs/tags/$VERSION\$" <<< "$remote_tags" && fail "Remote tag $VERSION (the SwiftPM tag) already exists."
  latest=$(greatest_remote_version "$remote_tags")
  if [ -n "$latest" ]; then
    echo "    Latest released tag: $TAG_PREFIX$latest"
    semver_is_greater "$VERSION" "$latest" || fail "$VERSION must be greater than the latest released $latest."
  else
    echo "    No $TAG_PREFIX* tag on origin yet: this is the first release."
  fi

  if [ "$DRY_RUN" -eq 0 ] && [ "$NO_COMMIT" -eq 0 ]; then
    git fetch --quiet origin "$BRANCH"
    remote_head=$(git ls-remote origin "refs/heads/$BRANCH" | awk '{print $1}')
    [ "$(git rev-parse HEAD)" = "$remote_head" ] || fail "Local $BRANCH does not match origin/$BRANCH."
    gh auth status >/dev/null 2>&1 || fail "gh is not authenticated (gh auth login)."
    find_spec_repo
    if gh api "repos/$SPEC_REPO_SLUG/contents/$POD_NAME/$VERSION" >/dev/null 2>&1; then
      fail "Spec repo $SPEC_REPO_SLUG already contains $POD_NAME $VERSION."
    fi
  fi
}

# ── Work area ─────────────────────────────────────────────────────────────────

prepare_work_dir() {
  if [ "$DRY_RUN" -eq 1 ]; then
    WORK_DIR="$RUN_DIR/clone"
    git clone --quiet --local "$PWD" "$WORK_DIR"
    # Release files may be dirty with --allow-dirty: take the working-tree copies.
    local f
    for f in "${RELEASE_FILES[@]}"; do cp "$f" "$WORK_DIR/$f"; done
    # The tests look for the Test Kit in a parent directory; make the workspace's visible to the clone.
    local d=$PWD
    while [ "$d" != "/" ]; do
      d=$(dirname "$d")
      if [ -d "$d/testkit" ]; then ln -s "$d/testkit" "$RUN_DIR/testkit"; break; fi
    done
  else
    WORK_DIR=$PWD
  fi
}

# ── Bump ──────────────────────────────────────────────────────────────────────

bump_release_files() {
  local spec="$WORK_DIR/$PODSPEC" log="$WORK_DIR/$CHANGELOG" tmp="$RUN_DIR/bump.tmp" count
  count=$(grep -Ec "^[[:space:]]*s\\.version[[:space:]]*=[[:space:]]*'[^']*'" "$spec" || true)
  [ "$count" -eq 1 ] || fail "Expected exactly one s.version in $PODSPEC; found $count."

  awk -v v="$VERSION" '/^[[:space:]]*s[.]version[[:space:]]*=/ { sub(/\047[^\047]*\047/, "\047" v "\047") } { print }' "$spec" > "$tmp"
  cp "$tmp" "$spec"

  if grep -q '^## \[Unreleased\]' "$log"; then
    awk -v h="## [$VERSION] - $(date +%Y-%m-%d)" '!done && /^## \[Unreleased\]/ {print h; done=1; next} {print}' "$log" > "$tmp"
    cp "$tmp" "$log"
  fi
  [ "$(podspec_version "$spec")" = "$VERSION" ] || fail "s.version in $PODSPEC is not $VERSION after the bump."
  grep -q "^## \[$VERSION\]" "$log" || [ "$SKIP_CHANGELOG_CHECK" -eq 1 ] || fail "CHANGELOG.md has no [$VERSION] heading after the bump."
}

assert_only_release_files_changed() {
  local path changed
  while IFS= read -r changed; do
    [ -n "$changed" ] || continue
    path=${changed:3}
    case " ${RELEASE_FILES[*]} " in *" $path "*) ;; *) fail "Unexpected change outside the release files: $path" ;; esac
  done < <(cd "$WORK_DIR" && git status --porcelain --untracked-files=no)
}

# The podspec must point at the tag this script is about to push, or `pod install` finds nothing.
validate_podspec_metadata() {
  local json="$RUN_DIR/podspec.json" name version tag
  pod ipc spec "$WORK_DIR/$PODSPEC" > "$json"
  name=$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["name"]' "$json")
  version=$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["version"]' "$json")
  tag=$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0])).dig("source","tag").to_s' "$json")
  [ "$name" = "$POD_NAME" ] || fail "Podspec name is '$name', expected $POD_NAME."
  [ "$version" = "$VERSION" ] || fail "Podspec version is '$version', expected $VERSION."
  [ "$tag" = "$TAG_PREFIX$VERSION" ] || fail "Podspec source tag is '$tag', expected $TAG_PREFIX$VERSION."
}

run_tests() {
  local destination=${IOS_TEST_DESTINATION:-} simulator
  if [ "$SKIP_TESTS" -eq 1 ]; then echo "    ⚠️  --skip-tests: not running unit tests." >&2; return 0; fi
  if [ -z "$destination" ]; then
    simulator=$(xcrun simctl list devices available | awk -F'[()]' '/iPhone/ { print $2; exit }')
    [ -n "$simulator" ] || fail "No available iPhone simulator; set IOS_TEST_DESTINATION."
    destination="id=$simulator"
  fi
  echo "    Destination: $destination"
  ( cd "$WORK_DIR" && run_quietly "$RUN_DIR/xcodebuild-test.log" \
      xcodebuild test -scheme "$SCHEME" -destination "$destination" -derivedDataPath "$RUN_DIR/derived" )
  assert_only_release_files_changed
}

lint_podspec() {
  ( cd "$WORK_DIR" && run_quietly "$RUN_DIR/pod-lint.log" \
      env LANG=en_US.UTF-8 pod lib lint "$PODSPEC" --allow-warnings --validation-dir="$RUN_DIR/pod-validation" )
  assert_only_release_files_changed
}

# ── Live-only steps ───────────────────────────────────────────────────────────

create_release_notes() {
  NOTES_FILE="$RUN_DIR/release-notes.md"
  awk -v h="## [$VERSION] -" '
    index($0, h) == 1 { on = 1; next }
    on && /^## \[/ { on = 0 }
    on { print }
  ' "$CHANGELOG" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' > "$NOTES_FILE"
  grep -q '^- ' "$NOTES_FILE" || fail "The [$VERSION] changelog section has no bullets; refusing to create an empty GitHub Release."
}

commit_release_files() {
  git add -- "${RELEASE_FILES[@]}"
  git diff --cached --check
  [ -z "$(git diff --name-only)" ] || fail "Unstaged tracked changes remain."
  if git diff --cached --quiet; then
    # Version and changelog were already final in HEAD: release that commit as is.
    echo "    Release files already match HEAD; no release commit needed."
  else
    git commit --quiet -m "chore: release $VERSION"
  fi
  RELEASE_COMMIT=$(git rev-parse HEAD)
}

push_release_commit() {
  git push origin "$BRANCH"
  [ "$(git ls-remote origin "refs/heads/$BRANCH" | awk '{print $1}')" = "$RELEASE_COMMIT" ] \
    || fail "origin/$BRANCH does not point at $RELEASE_COMMIT."
}

create_and_push_tag() {
  local tag
  for tag in "$TAG_PREFIX$VERSION" "$VERSION"; do
    git tag "$tag" "$RELEASE_COMMIT"
    git push origin "refs/tags/$tag"
    [ "$(git ls-remote origin "refs/tags/$tag" | awk '{print $1}')" = "$RELEASE_COMMIT" ] \
      || fail "Remote tag $tag does not point at $RELEASE_COMMIT."
  done
}

create_github_release() {
  gh release create "$TAG_PREFIX$VERSION" --repo "$GH_REPO" --title "$POD_NAME $VERSION" \
    --notes-file "$NOTES_FILE" --verify-tag
  RELEASE_URL=$(gh release view "$TAG_PREFIX$VERSION" --repo "$GH_REPO" --json url --jq '.url')
}

push_spec_repo() {
  pod repo push "$SPEC_REPO" "$PODSPEC" --allow-warnings
}

verify_final_state() {
  [ "$(git ls-remote origin "refs/heads/$BRANCH" | awk '{print $1}')" = "$RELEASE_COMMIT" ] || fail "origin/$BRANCH moved."
  [ "$(git ls-remote origin "refs/tags/$TAG_PREFIX$VERSION" | awk '{print $1}')" = "$RELEASE_COMMIT" ] || fail "Remote tag $TAG_PREFIX$VERSION is wrong."
  [ "$(git ls-remote origin "refs/tags/$VERSION" | awk '{print $1}')" = "$RELEASE_COMMIT" ] || fail "Remote tag $VERSION is wrong."
  gh release view "$TAG_PREFIX$VERSION" --repo "$GH_REPO" >/dev/null
  gh api "repos/$SPEC_REPO_SLUG/contents/$POD_NAME/$VERSION/$PODSPEC" >/dev/null 2>&1 \
    || fail "Spec repo $SPEC_REPO_SLUG does not contain $POD_NAME/$VERSION/$PODSPEC."
  [ -z "$(git status --porcelain --untracked-files=no)" ] || fail "Tracked changes remain after the release."
}

# ── Modes ─────────────────────────────────────────────────────────────────────

run_validation() {
  run_step "Preflight validation" "Fix the reported prerequisite; nothing was changed." validate_preflight
  run_step "Prepare work area" "Check disk space and git access." prepare_work_dir
  run_step "Bump release files" "Fix $PODSPEC / $CHANGELOG." bump_release_files
  run_step "Validate podspec metadata" "Fix $PODSPEC (name, version, source tag)." validate_podspec_metadata
  run_step "Run unit tests" "Fix the failing tests; no commit exists yet." run_tests
  run_step "Lint podspec" "Fix the podspec or the sources it lists." lint_podspec
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) usage; return 0 ;;
      --dry-run) DRY_RUN=1 ;;
      --no-commit) NO_COMMIT=1 ;;
      --allow-dirty) ALLOW_DIRTY=1 ;;
      --skip-tests) SKIP_TESTS=1 ;;
      --skip-changelog-check) SKIP_CHANGELOG_CHECK=1 ;;
      -v|--version) [ $# -ge 2 ] || { usage >&2; return 2; }; VERSION=$2; shift ;;
      --*) echo "Unknown flag: $1" >&2; usage >&2; return 2 ;;
      *) [ -z "$VERSION" ] || { echo "Unexpected argument: $1" >&2; return 2; }; VERSION=$1 ;;
    esac
    shift
  done
  [ -n "$VERSION" ] || { usage >&2; return 2; }
  validate_semver "$VERSION" || { echo "Invalid version '$VERSION' (expected e.g. 0.1.1 or 0.2.0-beta.1)." >&2; return 2; }
  [ "$DRY_RUN" -eq 0 ] || [ "$NO_COMMIT" -eq 0 ] || { echo "--dry-run and --no-commit cannot be combined." >&2; return 2; }
  if [ "$ALLOW_DIRTY" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] && [ "$NO_COMMIT" -eq 0 ]; then
    echo "--allow-dirty is only valid with --dry-run or --no-commit." >&2
    return 2
  fi

  cd "$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
  RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/digia-video-engine-ios-release.XXXXXX")

  echo "$COMPONENT — release $VERSION"
  echo "Repository: $PWD"

  if [ "$DRY_RUN" -eq 1 ]; then
    echo "Dry run: bump, tests and lint run in a disposable clone; the checkout and remotes are untouched."
    run_validation
    echo ""
    echo "✓ Dry run passed. Run without --dry-run to release $VERSION."
    return 0
  fi

  if [ "$NO_COMMIT" -eq 1 ]; then
    echo "No-commit: release files are bumped and tested in this checkout; nothing is committed, tagged or published."
    run_validation
    echo ""
    echo "✓ $VERSION validated. Review 'git diff', then run the live release,"
    echo "  or 'git checkout -- ${RELEASE_FILES[*]}' to undo the bump."
    return 0
  fi

  echo "Live: this commits, pushes, tags $TAG_PREFIX$VERSION and $VERSION, creates a GitHub Release and pushes to the spec repo."
  run_validation
  run_step "Extract release notes" "Add bullets under the [$VERSION] changelog section." create_release_notes
  run_step "Commit release files" "Inspect 'git status' and 'git log -1', then rerun." commit_release_files
  run_step "Push release commit" "Resolve the push failure, then: git push origin $BRANCH" push_release_commit
  run_step "Create and push tags $TAG_PREFIX$VERSION and $VERSION" "Push them by hand: git push origin refs/tags/$TAG_PREFIX$VERSION refs/tags/$VERSION" create_and_push_tag
  run_step "Create GitHub Release" "Rerun: gh release create $TAG_PREFIX$VERSION --repo $GH_REPO --notes-file <notes> --verify-tag" create_github_release
  run_step "Push podspec to spec repo" "Rerun: pod repo push $SPEC_REPO $PODSPEC --allow-warnings" push_spec_repo
  run_step "Final state verification" "Inspect the remote branch, tag, release and spec repo." verify_final_state

  echo ""
  echo "✓ Released $COMPONENT $VERSION"
  echo "  Tags:     $TAG_PREFIX$VERSION (CocoaPods) and $VERSION (SwiftPM) at $RELEASE_COMMIT"
  echo "  Release:  $RELEASE_URL"
  echo "  Pod:      $POD_NAME $VERSION in $SPEC_REPO_SLUG"
  echo "  Next:     ios/core's DigiaEngage-source.podspec depends on '$POD_NAME ~> 0.1'; keep that range in step."
}

main "$@"
