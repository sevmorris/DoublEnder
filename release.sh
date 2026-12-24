#!/usr/bin/env zsh
# release.sh — Build, sign, notarize, package, and publish a DoublEnder release.
#
# Usage: ./release.sh <version> [--allow-red-ci] [--generated-notes] [--skip-tests]
#   e.g. ./release.sh 1.6.30lr
#
# When the private Cloud overlay (project.cloud.yml) is present, also publishes
# DoublEnder Cloud at the matching numeric version so in-app updaters prompt
# across both flavours.
#
# Requires: xcodebuild, xcodegen, hdiutil, gh (GitHub CLI), git, codesign, xcrun,
#   python3 with dmgbuild, and gcloud signed in with access to the download
#   bucket; preflight checks each. prune-deployments (mrk's bin/) is used, when
#   on PATH, to prune the Pages deployments.
# The Cloud step has its own requirements (see scripts/release-cloud-from-local.sh).

set -euo pipefail

REPO="sevmorris/DoublEnder"
# The Local download permalink: the file the in-app update fetches,
# overwritten by every release.
PERMALINK_BUCKET="gs://doublender-downloads"
PERMALINK="$PERMALINK_BUCKET/DoublEnder.dmg"

# ── Args ──────────────────────────────────────────────────────────────────────
# One positional argument (the version) plus optional flags in any position.
# Anything else — including no arguments, or a second positional that isn't a
# flag — still fails with usage, as it did before the flags existed.
ALLOW_RED_CI=0
ALLOW_GENERATED_NOTES=0
SKIP_TESTS=0
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --allow-red-ci)    ALLOW_RED_CI=1 ;;
        --generated-notes) ALLOW_GENERATED_NOTES=1 ;;
        --skip-tests)      SKIP_TESTS=1 ;;
        *)                 ARGS+=("$arg") ;;
    esac
done

if [[ ${#ARGS[@]} -ne 1 ]]; then
    echo "Usage: $0 <version> [--allow-red-ci] [--generated-notes] [--skip-tests]"
    echo "  e.g. $0 1.0.0"
    echo ""
    echo "  --allow-red-ci     Release even when CI has failed for HEAD. An unfinished"
    echo "                     CI run never stops a release, with or without this."
    echo "  --generated-notes  Release without a curated release-notes file,"
    echo "                     generating notes from commit subjects instead."
    echo "  --skip-tests       Skip the test suite (not recommended; use only when"
    echo "                     tests are known-broken and you need an emergency release)."
    exit 1
fi

VERSION="${ARGS[1]}"
TAG="v${VERSION}"
SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="$SCRIPT_DIR"
PROJECT="$PROJECT_DIR/DoublEnder.xcodeproj"
SCHEME="DoublEnder"
APP_NAME="DoublEnder"
DERIVED_DATA="/tmp/doublender_build_${VERSION}"
APP_PATH="$DERIVED_DATA/Build/Products/Release/${APP_NAME}.app"
DMG="/tmp/${APP_NAME}-${TAG}.dmg"
APP_ZIP="/tmp/${APP_NAME}-${TAG}-app.zip"
MOUNT="/tmp/doublender_verify_${VERSION}"
NOTES_FILE="$PROJECT_DIR/release-notes/${TAG}.md"
TEST_LOG="/tmp/doublender_test_${VERSION}.log"
SIGN_IDENTITY="Developer ID Application: Seven Morris (T9RLNAXPWU)"
# notarytool keychain profile, shared by every sibling release script. A profile
# cannot be exported, so a new Mac needs it created again under this name:
#   xcrun notarytool store-credentials notarytool --apple-id <email> --team-id T9RLNAXPWU
# Set NOTARY_PROFILE to use another (a Mac still holding the old WoWoNotary one);
# the Cloud release reads the same variable.
NOTARY_PROFILE="${NOTARY_PROFILE:-notarytool}"
ENTITLEMENTS="$PROJECT_DIR/DoublEnder/DoublEnder.entitlements"

# ── Helpers ───────────────────────────────────────────────────────────────────
step()  { echo "\n▶ $*"; }
ok()    { echo "  ✓ $*"; }
fail()  { echo "\n  ✗ $*" >&2; exit 1; }
warn()  { echo "  ! $*" >&2; }

# Temp files only: the version and build-number bumps are committed before the
# build, so a failure leaves nothing uncommitted to revert. ${VAR:-} keeps
# `set -u` quiet on an early exit. A failure between attach and detach would
# leave the image mounted, so detach before removing the mount point.
cleanup() {
    if [[ -d "${MOUNT:-}" ]]; then
        hdiutil detach "$MOUNT" -quiet 2>/dev/null || true
        rm -rf -- "$MOUNT" || true
    fi
    [[ -d "${DERIVED_DATA:-}" ]] && rm -rf -- "$DERIVED_DATA" || true
    [[ -f "${DMG:-}" ]]          && rm -f  -- "$DMG"          || true
    [[ -f "${APP_ZIP:-}" ]]      && rm -f  -- "$APP_ZIP"      || true
    [[ -f "${TEST_LOG:-}" ]]     && rm -f  -- "$TEST_LOG"     || true
}
# A zsh EXIT trap does not fire on a signal, so Ctrl-C or a closed terminal
# during the long notarization wait used to leave the version bump sitting in
# the working tree — the same stranded-bump state that blocked two releases on
# 2026-09-16, which the deferred commit only fixed for an ordinary failure.
# These handlers exit and let the EXIT trap do the cleanup, exactly once.
trap 'exit 130' INT
trap 'exit 143' TERM
# POSIX_TRAPS makes the EXIT trap the shell's rather than the current
# function's. Without it zsh puts the trap aside on entering any function, and a
# command that fails there under `set -e` exits the script without running it,
# stranding whatever the cleanup was meant to undo. On 2026-11-14 that left
# DoublEnder's project.pbxproj Cloud-shaped after a test failed inside a
# function of its Cloud scripts. Every step here runs at top level today; this
# covers the first helper that does not. zsh reads the option when the trap is
# set, so it must come first.
setopt POSIX_TRAPS
trap cleanup EXIT

# ── Preflight ─────────────────────────────────────────────────────────────────
step "Preflight checks"
for cmd in xcodebuild xcodegen hdiutil gh git codesign xcrun python3 gcloud; do
    command -v $cmd &>/dev/null || fail "'$cmd' not found in PATH"
done
python3 -c "import dmgbuild" 2>/dev/null \
    || fail "python3 module 'dmgbuild' not installed — run: python3 -m pip install dmgbuild"
# Importing dmgbuild does not prove it can run. On 2026-09-16 a pyenv Python
# built against Xcode 27's macOS 27 SDK, on macOS 26.7, imported it and then
# segfaulted on its first subprocess — dmgbuild's hdiutil call — and every DMG
# that day went out without its installer window.
python3 -c "import subprocess; subprocess.run(['/usr/bin/true'], check=True)" &>/dev/null \
    || fail "$(command -v python3) cannot start a subprocess, so dmgbuild would crash — rebuild that Python against an SDK no newer than this macOS"
ok "Tools present"

# True when this user's console session is locked. Reads IOKit's console-user
# records for our uid rather than taking the first: with more than one user
# logged in, the first record need not be ours.
screen_locked() {
    local plist i uid
    plist=$(ioreg -n Root -d1 -a 2>/dev/null) || return 1
    for i in 0 1 2 3 4 5 6 7; do
        uid=$(plutil -extract "IOConsoleUsers.$i.kCGSSessionUserIDKey" raw -o - - <<<"$plist" 2>/dev/null) || return 1
        [[ "$uid" == "$(id -u)" ]] || continue
        [[ "$(plutil -extract "IOConsoleUsers.$i.CGSSessionScreenIsLocked" raw -o - - <<<"$plist" 2>/dev/null)" == true ]]
        return
    done
    return 1
}

# A missing profile used to surface at the notarization step, after a clean
# build — which is how a new Mac found out. Asking costs one API call.
# A locked screen reads as a missing profile: notarytool keeps its credentials
# in the data-protection keychain, which locks with the screen. On 2026-09-24 a
# release stopped here at 4 a.m. and was sent looking for a profile that was
# there all along. Asked only once the check has failed, so it can never stop a
# release that would otherwise go ahead.
if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" &>/dev/null; then
    screen_locked && fail "The screen is locked, so notarytool cannot read its keychain profile '$NOTARY_PROFILE' — unlock the Mac and re-run"
    fail "notarytool profile '$NOTARY_PROFILE' is missing, rejected or unreachable — create it with: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <email> --team-id T9RLNAXPWU"
fi
ok "notarytool profile '$NOTARY_PROFILE' works"

# The permalink is written after the GitHub release is public, so a gcloud that
# is signed out, expired or signed in as another account would fail there: the
# release would be on GitHub, telling every copy of the app to update, while the
# permalink its update fetches still served the previous build, and
# neither the Cloud release nor the pruning would run. Describing the bucket
# costs one API call and proves the credentials reach it.
gcloud storage buckets describe "$PERMALINK_BUCKET" --format='value(name)' &>/dev/null \
    || fail "gcloud cannot reach $PERMALINK_BUCKET — check the account in 'gcloud auth list', or sign in with: gcloud auth login"
ok "gcloud reaches $PERMALINK_BUCKET"

cd "$PROJECT_DIR"

if [[ -n "$(git status --porcelain)" ]]; then
    fail "Working tree is dirty — commit or stash changes before releasing"
fi
ok "Working tree clean"

# Resolve the tracked remote/branch. Fall back to `origin` + current branch
# when no upstream is configured; the push step sets it on the first release,
# so subsequent runs resolve cleanly.
if UPSTREAM=$(git rev-parse --abbrev-ref '@{upstream}' 2>/dev/null); then
    REMOTE="${UPSTREAM%%/*}"
    BRANCH="${UPSTREAM#*/}"
else
    REMOTE="origin"
    BRANCH=$(git branch --show-current)
fi

# Releases are cut from main, and only from main. Work happens on branches
# that reach main when the owner merges them, and a release from one of those
# would publish unmerged code as "latest" — nothing else in this preflight
# asks which branch it is releasing from. Both the branch checked out and the
# branch the push lands on have to be main: a session branch that tracks main
# would otherwise push its own commits straight onto it.
CURRENT_BRANCH=$(git branch --show-current)
if [[ "$CURRENT_BRANCH" != "main" || "$BRANCH" != "main" ]]; then
    fail "Releases are cut from main only — HEAD is on '${CURRENT_BRANCH:-a detached HEAD}' and would push to $REMOTE/$BRANCH. Switch to main and re-run"
fi
ok "Releasing from main"

# ── HEAD guard ────────────────────────────────────────────────────────────────
# The check above asks about the branch once, and nothing below used to ask
# again: the release's commits went onto whatever was checked out when they ran,
# and the push sent that HEAD to $BRANCH. On 2026-12-10, while ClipHack 1.34.6
# was notarizing, another session ran `git switch -c` in the same clone. The
# release commits went onto the new branch, and its HEAD was pushed to main with
# the tag. That branch had no commits of its own, so main got exactly the two
# release commits; had it carried any work, the work would have gone to main.
#
# So the starting commit is recorded here, and assert_head_unmoved runs before
# the version bump, before each commit this script makes, and before the tag and
# push. It stops unless HEAD is still on $BRANCH, at the starting commit plus the
# commits this script made and nothing else. The tag and the push then name that
# commit by its SHA rather than HEAD, so a change after the last check cannot be
# published either. A stop here is an ordinary `fail`. This script's EXIT trap
# puts no edit back, so each check runs before its step's first edit, never
# between the edits and the commit.
#
# Each commit also names its files (`git commit -m … -- <paths>`) and stages
# nothing first. A bare `git commit` takes the whole index, so a change someone
# else had staged in the meantime would have gone out inside a release commit
# and on to main. Named paths leave it staged, and still theirs.
RELEASE_START=$(git rev-parse HEAD)
RELEASE_HEAD=$RELEASE_START   # the last commit this script made, until then the start
RELEASE_COMMITS=0             # how many commits this script has made
assert_head_unmoved() {
    local on head count base on_name moved
    on=$(git symbolic-ref --quiet HEAD 2>/dev/null) || on=""
    head=$(git rev-parse --verify --quiet HEAD 2>/dev/null) || head=""
    count=$(git rev-list --count "${RELEASE_START}..HEAD" 2>/dev/null) || count=""
    base=$(git rev-parse --verify --quiet "HEAD~${RELEASE_COMMITS}" 2>/dev/null) || base=""
    on_name="branch ${on#refs/heads/}"
    [[ -n "$on" ]] || on_name="a detached HEAD"
    if [[ "$on" != "refs/heads/$BRANCH" ]]; then
        moved="HEAD left $BRANCH: it is on $on_name now"
    elif [[ "$head" == "$RELEASE_HEAD" && "$count" == "$RELEASE_COMMITS" && "$base" == "$RELEASE_START" ]]; then
        return 0
    elif ! git merge-base --is-ancestor "$RELEASE_START" HEAD 2>/dev/null; then
        moved="$BRANCH was reset or rewritten: it no longer contains the commit this release started from"
    elif (( ${count:-0} > RELEASE_COMMITS )); then
        moved="$BRANCH gained $(( ${count:-0} - RELEASE_COMMITS )) commit(s) this release did not make"
    else
        moved="$BRANCH was rewritten: it is not at the last commit this release made"
    fi
    echo "      started at:  $RELEASE_START on $BRANCH" >&2
    echo "      expected:    $RELEASE_HEAD, after $RELEASE_COMMITS commit(s) of this release's own" >&2
    echo "      found:       ${head:-no commit} on $on_name" >&2
    if (( RELEASE_COMMITS )); then
        echo "      This release's own commits, up to ${RELEASE_HEAD[1,12]}, are local and unpushed; drop them before re-running." >&2
    fi
    fail "$moved, so this release will not $1. Something else is using this clone; nothing has been pushed. Re-run once the clone is settled"
}
# Run straight after each commit this script makes, so the next check expects it.
record_release_commit() {
    RELEASE_COMMITS=$(( RELEASE_COMMITS + 1 ))
    RELEASE_HEAD=$(git rev-parse HEAD)
}
ok "Starting from $RELEASE_START"

# The remote's tags are the record, not this clone's. A clone that has not seen
# a release — made on another Mac, or one whose tag push failed — passes a
# local-only check, then builds, notarizes and pushes the branch before the tag
# is refused, as re-runs of ClipHack and WaxOnWaxOff did on 2026-09-16. Fetching
# first lets the checks below see every published tag, and a local tag that
# disagrees with the remote makes the fetch itself fail.
git fetch --tags "$REMOTE" \
    || fail "Could not fetch tags from $REMOTE — a tag reported as rejected above points at different commits here and on $REMOTE"
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    fail "Tag $TAG already exists — has this version been released?"
fi
ok "Tag $TAG is available"

# The push after the build is a fast-forward or nothing, so a remote branch with
# commits this one lacks would fail it after the notarization. Stop now instead.
if git rev-parse -q --verify "refs/remotes/$REMOTE/$BRANCH" >/dev/null \
        && ! git merge-base --is-ancestor "$REMOTE/$BRANCH" HEAD; then
    fail "$REMOTE/$BRANCH has commits that HEAD lacks — pull before releasing"
fi
ok "HEAD contains everything on $REMOTE/$BRANCH"

# The checks above cover the public tree only. With the private overlay present,
# the Cloud release that follows builds from the overlay's files too, and they
# live in a separate repo sharing this working tree (decloud), which the dirty
# check and the fetch above never see. Uncommitted overlay edits would ship in
# the Cloud build without being recorded anywhere; an overlay behind its remote
# (a second Mac missing a change pushed from the first) would ship stale Cloud
# code without a word; a feature branch would ship unmerged code; and unpushed
# commits would ship code the overlay's remote doesn't have. Only tracked files
# count: every public file is untracked from the overlay's side.
if [[ -f "$PROJECT_DIR/project.cloud.yml" ]]; then
    OVERLAY_GIT_DIR="${DECLOUD_GIT_DIR:-$HOME/Projects/DoublEnder-cloud.git}"
    if [[ ! -d "$OVERLAY_GIT_DIR" ]]; then
        warn "No overlay repo at ${OVERLAY_GIT_DIR/#$HOME/~} — the Cloud overlay's state can't be checked"
    else
        OG=(git --git-dir="$OVERLAY_GIT_DIR" --work-tree="$PROJECT_DIR")
        [[ -z "$("${OG[@]}" status --porcelain --untracked-files=no)" ]] \
            || fail "The Cloud overlay has uncommitted changes — commit them (decloud commit) or set them aside before releasing"
        [[ "$("${OG[@]}" branch --show-current)" == "main" ]] \
            || fail "The Cloud overlay is on '$("${OG[@]}" branch --show-current)', not main — run: decloud switch main"
        "${OG[@]}" fetch --quiet origin \
            || fail "Could not fetch the Cloud overlay's remote"
        OVERLAY_BEHIND=$("${OG[@]}" rev-list --count HEAD..origin/main)
        OVERLAY_AHEAD=$("${OG[@]}" rev-list --count origin/main..HEAD)
        (( OVERLAY_BEHIND == 0 )) \
            || fail "The Cloud overlay is $OVERLAY_BEHIND commit(s) behind origin/main — run: decloud pull"
        (( OVERLAY_AHEAD == 0 )) \
            || fail "The Cloud overlay has $OVERLAY_AHEAD unpushed commit(s) — run: decloud push"
        ok "Cloud overlay clean, on main, and in sync with origin/main"
    fi
fi

# ── Version ordering ────────────────────────────────────────────────────────────────────────
# Nothing here stopped a release going backwards. On 2026-09-03 Magic Backup
# Machine published v1.3.9 on top of v1.4.2 — two sessions releasing from one
# clone, neither aware of the other. GitHub served the older build as "latest"
# from that moment, and because the update checker compares numerically, every
# client already on 1.4.2 read 1.3.9 as older and reported itself up to date.
# The release could not reach anyone.
#
# Tags are the record of what is actually published, and what "latest" keys on,
# so they are what this compares against. Set ALLOW_DOWNGRADE=1 to override.
step "Checking version ordering"
version_core() { printf '%s' "${1%%[-+]*}"; }
HIGHEST_TAG=$(git tag --list 'v[0-9]*' --sort=-v:refname | head -1 | sed 's/^v//')
if [[ -n "$HIGHEST_TAG" ]]; then
    NEW_CORE=$(version_core "$VERSION")
    REF_CORE=$(version_core "$HIGHEST_TAG")
    # Numeric cores only: `sort -V` places 1.7.0 ahead of 1.7.0-rc.1, backwards
    # from semver, and comparing raw strings would block any release that
    # follows its own release candidate.
    if [[ "$NEW_CORE" != "$REF_CORE" ]] \
       && [[ "$(printf '%s\n%s\n' "$NEW_CORE" "$REF_CORE" | sort -V | head -1)" == "$NEW_CORE" ]]; then
        if [[ "${ALLOW_DOWNGRADE:-0}" != "0" ]]; then
            warn "$VERSION sorts below tag v$HIGHEST_TAG — continuing, ALLOW_DOWNGRADE is set"
        else
            fail "$VERSION sorts below the highest tag v$HIGHEST_TAG. Publishing it would leave GitHub serving an older build as 'latest', and clients on $HIGHEST_TAG would be told they are up to date. Set ALLOW_DOWNGRADE=1 to override."
        fi
    fi
fi
ok "Version $VERSION does not go backwards"


# ── Shared-file gate ──────────────────────────────────────────────────────────
# Several files here are vendored copies kept byte-identical with the sibling
# app repos — these projects are deliberately independent, so there is no shared
# package to depend on. The failure mode that costs something is silent drift: a
# fix lands in one repo and the others keep the bug, which is exactly how the
# FFmpeg process hardening reached WaxOnWaxOff and left two latent crashes in
# ClipHack. Release day is when someone is looking, so it is when to say so.
#
# Absent siblings are not drift — a fresh clone or a CI checkout has none, and
# the check passes quietly. Only a content mismatch stops the release.
step "Checking shared files against sibling repos"
"$PROJECT_DIR/scripts/check-shared.sh" \
    || fail "Shared files have drifted from the sibling repos — reconcile them before releasing"
ok "Shared files in sync"

# ── Release-notes gate ────────────────────────────────────────────────────────
# The notes are read much later, at the GitHub-release step — by which point the
# branch and the tag have both been pushed. Failing there would strand a pushed
# tag with no release behind it, so the absence has to be caught here, while
# nothing has been mutated and nothing has left the machine.
#
# Without this, a forgotten notes file is invisible: the curated path announces
# itself, the generated path says nothing, and both end on the same "Release
# published" line. Shipping auto-generated notes becomes a silent default rather
# than a decision.
if [[ -f "$NOTES_FILE" ]]; then
    ok "Curated notes present: release-notes/${TAG}.md"
elif (( ALLOW_GENERATED_NOTES )); then
    echo "\n  ⚠ --generated-notes — publishing $TAG without curated notes" >&2
    echo "      expected:  release-notes/${TAG}.md" >&2
    echo "      notes will be generated from commit subjects since the last tag" >&2
    ok "Generated notes accepted"
else
    echo "      expected:  release-notes/${TAG}.md" >&2
    fail "No curated notes for $TAG — write that file, or re-run with --generated-notes"
fi

# ── Cloud release-notes gate ──────────────────────────────────────────────────
# With the private overlay present, this run also publishes DoublEnder Cloud at
# the same numeric version (1.6.30lr → 1.6.30cr), the derivation the Cloud
# library makes. Its notes live in the overlay, at
# DoublEnderCloud/release-notes/v<cloud version>.md: what differs for Cloud,
# plus a pointer to the Local notes. Nothing publishes them — a Cloud release
# is a DMG and a version manifest — so they are the only record of what each
# Cloud build changed, and a record left for later tends not to get written.
# The Cloud step runs after this release is public, so a check there would come
# too late; this one runs before anything is built or pushed. --generated-notes
# waives it along with the Local file.
if [[ -f "$PROJECT_DIR/project.cloud.yml" ]]; then
    CLOUD_VERSION="${${VERSION#v}%%[^0-9.]*}cr"
    CLOUD_NOTES="DoublEnderCloud/release-notes/v${CLOUD_VERSION}.md"
    if [[ -f "$PROJECT_DIR/$CLOUD_NOTES" ]]; then
        ok "Cloud notes present: $CLOUD_NOTES"
    elif (( ALLOW_GENERATED_NOTES )); then
        warn "--generated-notes — releasing v${CLOUD_VERSION} without Cloud notes ($CLOUD_NOTES)"
    else
        echo "      expected:  $CLOUD_NOTES (private overlay)" >&2
        fail "No Cloud notes for v${CLOUD_VERSION} — write that file in the overlay, or re-run with --generated-notes"
    fi
fi

# ── CI gate ───────────────────────────────────────────────────────────────────
# Refuse to cut a release from a commit CI has already failed, and never wait for
# CI: a run with no result yet gets a warning, and the release carries on. That is
# the owner's decision, for ClipHack on 2026-12-23 and for every app the next day.
# Until then an unfinished run stopped the release too, and runs were spending 45
# to 75 minutes, or a whole night, in GitHub's queue. The test suite below still
# runs on this Mac before anything is built. What it gives up is the macOS
# versions this Mac does not have, which only CI covers; a failure there now shows
# up after the release, so look at the run then. Don't put the wait back in.
#
# Often there is no run at all: from 2026-12-24 only DoublEnder and WaxOn/WaxOff
# start CI on every push, and the other apps' ci.yml is started by hand.
#
# This sits at the end of preflight deliberately: everything below mutates or
# costs real time — the test suite runs, the version is bumped and committed, a
# clean Release build runs, the app and the DMG are notarized, and the branch and
# tag are pushed. A red CI should cost the operator an API call or two, not a
# notarization round-trip.
#
# HEAD is the right SHA to check. The working-tree-clean assertion above
# guarantees HEAD fully describes what will be built, and the commits this script
# makes later (the version bump, and any docs rewrite) do not exist yet — so no
# run can exist for them. They reach CI only when the push below triggers a fresh
# run.
#
# The filter is on the workflow's path, not its name: `name:` is a field inside
# ci.yml that can be edited without anyone thinking about this gate. It is also
# not optional — an unfiltered head_sha query also returns GitHub's built-in
# "pages build and deployment" run, which is green on commits where CI is red.
#
# Multiple CI runs can exist for one SHA (a pull_request run and a push run, for
# instance). The most recent by created_at wins.
#
# The same block in every sibling release.sh with a CI workflow, apart from the
# name of the repository variable. Change them together.
RELEASE_SHA=$(git rev-parse HEAD)
step "Verifying CI for $RELEASE_SHA"

# `gh` itself is already proven present by the tool loop above; authentication is not.
CI_STATUS=""; CI_CONCLUSION=""; CI_URL=""; CI_PROBLEM=""; CI_PENDING=""; CI_RUN=""
if ! gh auth status &>/dev/null; then
    CI_PROBLEM="gh is not authenticated (run 'gh auth login')"
elif ! CI_RUN=$(gh api "repos/${REPO}/actions/runs?head_sha=${RELEASE_SHA}&per_page=100" \
        --jq '[.workflow_runs[] | select(.path == ".github/workflows/ci.yml")]
              | sort_by(.created_at) | last | select(. != null)
              | "\(.status)\t\(.conclusion)\t\(.html_url)\t\(.id)"' 2>/dev/null); then
    CI_PROBLEM="could not query GitHub Actions — check network access and repository permissions"
elif [[ -z "$CI_RUN" ]]; then
    CI_PENDING="no CI run exists for this commit"
else
    IFS=$'\t' read -r CI_STATUS CI_CONCLUSION CI_URL CI_RUN_ID <<<"$CI_RUN"
    if [[ "$CI_STATUS" != "completed" || "$CI_CONCLUSION" != "success" ]]; then
        # The run's own word is not enough. It has no conclusion until its last
        # job ends, so one macOS can have failed while another still waits for a
        # runner, and a cancelled run says only that. Nor does "failure" mean a
        # test failed: when GitHub has no Mac to give a job, it cancels the job
        # and concludes the run a failure. ClipHack's five runs around its 1.41.0
        # all ended that way on 2026-12-24, with every job that ran green. The
        # jobs tell these apart. One that never got a runner is cancelled with no
        # runner and no steps; one cut off part-way has both, and still counts as
        # a failure when the run says so.
        if ! CI_JOBS=$(gh api "repos/${REPO}/actions/runs/${CI_RUN_ID}/jobs?per_page=100" \
                --jq 'def names: map(.name) | join(", ");
                      def no_runner: .conclusion == "cancelled"
                          and (.runner_id // 0) == 0 and (.steps // [] | length) == 0;
                      .jobs
                      | map(select(.conclusion == "failure" or .conclusion == "timed_out")) as $failed
                      | map(select(no_runner)) as $waiting
                      | map(select((no_runner or .conclusion == "success" or .conclusion == "skipped") | not)) as $other
                      | if ($failed | length) > 0 then "failed\t\($failed | names)"
                        elif ($waiting | length) > 0 and ($other | length) == 0 then "no-runner\t\($waiting | names)"
                        else "none\t-" end' 2>/dev/null); then
            CI_PROBLEM="could not query GitHub Actions — check network access and repository permissions"
        else
            IFS=$'\t' read -r CI_VERDICT CI_JOB_NAMES <<<"$CI_JOBS"
            if [[ "$CI_VERDICT" == "failed" ]]; then
                CI_PROBLEM="a CI job failed: ${CI_JOB_NAMES}"
            elif [[ "$CI_STATUS" != "completed" ]]; then
                CI_PENDING="CI has not finished — status '${CI_STATUS}', nothing failed so far"
            elif [[ "$CI_CONCLUSION" == "cancelled" ]]; then
                CI_PENDING="the CI run was cancelled, with nothing failed"
            elif [[ "$CI_CONCLUSION" == "failure" && "$CI_VERDICT" == "no-runner" ]]; then
                CI_PENDING="GitHub had no runner for ${CI_JOB_NAMES}, and nothing that ran failed"
            else
                CI_PROBLEM="CI concluded '${CI_CONCLUSION}'"
            fi
        fi
    fi
fi

if [[ -n "$CI_PROBLEM" ]]; then
    if (( ALLOW_RED_CI )); then
        echo "\n  ⚠ --allow-red-ci — releasing past a failed CI gate" >&2
        echo "      commit:  $RELEASE_SHA" >&2
        echo "      reason:  $CI_PROBLEM" >&2
        [[ -n "$CI_URL" ]] && echo "      run:     $CI_URL" >&2
        ok "CI gate overridden"
    else
        echo "      commit:  $RELEASE_SHA" >&2
        [[ -n "$CI_URL" ]] && echo "      run:     $CI_URL" >&2
        fail "$CI_PROBLEM — refusing to release $TAG; re-run with --allow-red-ci to override"
    fi
elif [[ -n "$CI_PENDING" ]]; then
    warn "$CI_PENDING; releasing without it"
    [[ -n "$CI_URL" ]] && warn "$CI_URL"
    ok "CI has not failed for $RELEASE_SHA"
else
    ok "CI green for $RELEASE_SHA"
    ok "$CI_URL"
fi

# ── Tests ─────────────────────────────────────────────────────────────────────
# The one test run every release is sure to have had, since the gate above does
# not wait for CI. It is also the one with the Xcode that builds the release,
# but only on this Mac's architecture: the x86_64 slice runs in CI alone.
# FilmStrip's step, with its escape hatch. These are the public tests; the Cloud
# overlay's are scripts/verify-cloud.sh's.
#
# The version bump regenerates the project from project.yml before the build,
# so the tests run on a regenerated one too. Preflight proved the tree clean,
# so restoring project.pbxproj on failure discards only what this generate
# wrote, and leaves nothing committed and nothing to undo.
step "Running unit tests"
if (( SKIP_TESTS )); then
    warn "Skipping tests (--skip-tests)"
else
    xcodegen generate --quiet
    if ! xcodebuild test \
        -project "$PROJECT" \
        -scheme "$SCHEME" \
        -destination 'platform=macOS,arch=arm64' \
        -quiet > "$TEST_LOG" 2>&1; then
        git checkout -- DoublEnder.xcodeproj/project.pbxproj 2>/dev/null || true
        cat "$TEST_LOG" >&2
        fail "Tests failed — fix before releasing, or pass --skip-tests for an emergency release"
    fi
    ok "Tests passed"
fi

# ── Version bump ──────────────────────────────────────────────────────────────
step "Bumping version to $VERSION"
# The last moment a moved HEAD costs nothing: what is built below is what CI and
# the tests saw. It is also the check before this step's commit, and comes
# before the first edit rather than between the edits and the commit because
# this script's EXIT trap puts no edit back: a stop there would strand the
# bump. The HEAD guard in preflight says why it is here at all.
assert_head_unmoved "bump and commit the version"
CURRENT=$(awk -F'"' '/^[[:space:]]+MARKETING_VERSION:/ {print $2; exit}' "$PROJECT_DIR/project.yml")
if [[ -z "$CURRENT" ]]; then
    fail "Could not read MARKETING_VERSION from project.yml"
fi
# Only the project.yml rewrite is conditional. The docs rewrite below always
# runs: when the version had already been bumped by hand, the old `else` skipped
# the whole block, leaving README and docs/ pointing at the previous release with
# nothing reporting it.
if [[ "$CURRENT" == "$VERSION" ]]; then
    ok "project.yml already at $VERSION"
else
    ESC_CURRENT=$(printf '%s' "$CURRENT" | sed 's/[.[\*^$]/\\&/g')
    ESC_VERSION=$(printf '%s'  "$VERSION" | sed 's/[.[\*^$]/\\&/g')
    sed -i '' "s/MARKETING_VERSION: \"${ESC_CURRENT}\"/MARKETING_VERSION: \"${ESC_VERSION}\"/g" \
        "$PROJECT_DIR/project.yml"
    ok "project.yml $CURRENT → $VERSION"
fi

# README version badge: match any X.Y.Z[suffix] so the pattern succeeds
# even when the badge carries a different suffix than the version currently
# in project.yml (e.g. bumping suffix from "lr"→"cr" or across releases
# where the README was left stale).  Handle both the HTML (<strong>) and
# Markdown (**) variants so either format rewrites cleanly.
sed -i '' "s|\*\*Version:\*\* [0-9][0-9.]*[a-z]*|**Version:** ${VERSION}|g" "$PROJECT_DIR/README.md" "$PROJECT_DIR/docs/THEORY_OF_OPERATION.md"
sed -i '' "s|<strong>Version:</strong> [0-9][0-9.]*[a-z]*|<strong>Version:</strong> ${VERSION}|g" "$PROJECT_DIR/README.md"
# Patterns accept an optional trailing letter suffix (e.g. "lr") so that
# "DoublEnder-v1.6.18lr.dmg" or "Download v1.6.18lr" rewrite cleanly on
# the next bump. The suffix matches the convention public DoublEnder
# ("lr") and Cloud ("cr") share — see settings.base MARKETING_VERSION.
sed -i '' "s|DoublEnder-v[0-9][0-9.]*[a-z]*\.dmg|DoublEnder-${TAG}.dmg|g" "$PROJECT_DIR/README.md"
sed -i '' "s|DoublEnder-v[0-9][0-9.]*[a-z]*\.dmg|DoublEnder-${TAG}.dmg|g" "$PROJECT_DIR/docs/index.html"
sed -i '' "s|Download v[0-9][0-9.]*[a-z]*|Download ${TAG}|g" "$PROJECT_DIR/docs/index.html"

# Sanity-check: nothing should still reference the old version.
if grep -E "DoublEnder-v[0-9]+\.[0-9]+\.[0-9]+[a-z]*\.dmg" \
        "$PROJECT_DIR/README.md" "$PROJECT_DIR/docs/index.html" \
        | grep -v "${TAG}\.dmg" >/dev/null 2>&1; then
    fail "Stale version references remain after rewrite — check sed patterns"
fi

xcodegen generate --quiet
VERSION_FILES=(project.yml README.md docs/index.html docs/THEORY_OF_OPERATION.md
    DoublEnder.xcodeproj/project.pbxproj)
if [[ -n "$(git status --porcelain -- "${VERSION_FILES[@]}")" ]]; then
    git commit -m "Bump version to $VERSION" -- "${VERSION_FILES[@]}"
    record_release_commit
    ok "Committed version bump for $VERSION"
else
    ok "Version files already current"
fi

step "Bumping build number"
# Before the edit, for the reason given at the version bump above.
assert_head_unmoved "bump and commit the build number"
BUILD_NUM=$(awk -F'"' '/CURRENT_PROJECT_VERSION:/ {print $2; exit}' "$PROJECT_DIR/project.yml")
NEXT_BUILD=$((BUILD_NUM + 1))
sed -i '' "s/CURRENT_PROJECT_VERSION: \"${BUILD_NUM}\"/CURRENT_PROJECT_VERSION: \"${NEXT_BUILD}\"/" \
    "$PROJECT_DIR/project.yml"
xcodegen generate --quiet
git commit -m "Bump build number to ${NEXT_BUILD}" -- project.yml DoublEnder.xcodeproj/project.pbxproj
record_release_commit
ok "Build number ${BUILD_NUM} → ${NEXT_BUILD} (committed)"

# ── Build ─────────────────────────────────────────────────────────────────────
step "Building (clean, Release)"
rm -rf "$DERIVED_DATA"
# -destination 'generic/platform=macOS' is load-bearing: without it xcodebuild
# auto-selects the FIRST matching destination (on an Apple Silicon Mac that is
# {platform:macOS, arch:arm64}) and narrows the build to that one arch, silently
# overriding ARCHS = "arm64 x86_64". That shipped an arm64-only binary while the
# README promised Intel support — Intel Macs could not launch it at all, since
# Rosetta translates x86_64 to arm64 and never the reverse. "generic" means
# "Any Mac", which builds the universal binary the settings already asked for.
xcodebuild \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -derivedDataPath "$DERIVED_DATA" \
    -destination 'generic/platform=macOS' \
    -quiet
[[ -d "$APP_PATH" ]] || fail "Build did not produce $APP_PATH"

# Fail loudly rather than shipping a single-arch build again.
BUILT_ARCHS=$(lipo -archs "$APP_PATH/Contents/MacOS/${APP_NAME}")
for required in arm64 x86_64; do
    [[ " $BUILT_ARCHS " == *" $required "* ]] \
        || fail "Universal build check failed: expected arm64 + x86_64, got '$BUILT_ARCHS'"
done
ok "Build complete (universal: $BUILT_ARCHS)"

# ── Sign ──────────────────────────────────────────────────────────────────────
step "Codesigning app"
codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH" 2>&1 | tail -3
ok "Codesigning complete"

# ── Verify app version ────────────────────────────────────────────────────────
step "Verifying built app version"
BUILT_VERSION=$(defaults read "$APP_PATH/Contents/Info.plist" CFBundleShortVersionString)
[[ "$BUILT_VERSION" == "$VERSION" ]] || \
    fail "App version mismatch: expected $VERSION, got $BUILT_VERSION"
ok "App reports $BUILT_VERSION"

# The macOS this release needs, read from the app as built, for the notes'
# "Requires macOS" line and the update check's marker below. Read here, before
# notarizing, so a build without it stops before anything leaves the machine.
MIN_MACOS=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)
[[ "$MIN_MACOS" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] \
    || fail "Built app has no usable LSMinimumSystemVersion ('${MIN_MACOS}') — the release notes and the update check need it"
ok "Requires macOS $MIN_MACOS"

# ── Notarize app ──────────────────────────────────────────────────────────────
step "Notarizing app"
# Stapling the DMG alone leaves the app unstapled once it is dragged out, which
# is the only form anyone actually runs. Gatekeeper still passes it — it falls
# back to asking Apple — but that needs a working network on first launch. So
# the app gets its own notarization round trip and its own ticket here, before
# the DMG is built around it; the DMG is then stapled separately below.
#
# The ticket covers this exact cdhash, so this has to run after codesigning and
# before the app is copied into the DMG.
rm -f "$APP_ZIP"
ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"
xcrun notarytool submit "$APP_ZIP" --wait --keychain-profile "$NOTARY_PROFILE" \
    || fail "App notarization failed"
xcrun stapler staple "$APP_PATH" || fail "Stapling the app failed"
xcrun stapler validate "$APP_PATH" >/dev/null || fail "App has no valid stapled ticket"
rm -f "$APP_ZIP"
ok "App notarized and stapled"

# ── Create DMG ────────────────────────────────────────────────────────────────
# Built with dmgbuild rather than bare hdiutil so the installer window is laid
# out: background art with an arrow, the app and the Applications alias pinned
# to its endpoints, chrome hidden. dmgbuild writes the .DS_Store directly, so
# this needs no Finder, no GUI session and no automation permission — styling a
# mounted image with AppleScript would make releases fail for environment
# reasons rather than code ones.
#
# Two PATH subtleties, both load-bearing:
#   * python3 is resolved BEFORE the PATH override, so we keep the interpreter
#     that actually has dmgbuild installed rather than Xcode's bundled one.
#   * /bin is prepended for the child, because dmgbuild shells out to bare
#     `sync` and a personal ~/bin/sync would otherwise shadow the system one
#     and abort the build.
#
# There is no fallback to bare hdiutil, deliberately. One was added on
# 2026-09-16 for what looked like dmgbuild crashing on a new Mac; the crash was
# the Python interpreter (see preflight), and the fallback shipped that day's
# DMGs without their installer window while still reporting a styled one.
# A DMG without its window is a failed release, not a degraded one.
step "Creating DMG"
rm -f "$DMG"
DMG_BACKGROUND="$PROJECT_DIR/tools/dmg/dmg-background-doublender.png"
[[ -f "$DMG_BACKGROUND" ]] \
    || fail "Missing DMG background: ${DMG_BACKGROUND#$PROJECT_DIR/} — regenerate with tools/dmg/make-background.py"
PY_BIN=$(command -v python3)
PATH="/bin:/usr/bin:$PATH" "$PY_BIN" -m dmgbuild \
    -s "$PROJECT_DIR/tools/dmg/dmg-settings.py" \
    -D app="$APP_PATH" \
    -D background="$DMG_BACKGROUND" \
    "Install ${APP_NAME}" \
    "$DMG" >/dev/null \
    || fail "dmgbuild failed (exit $?) — no DMG was built"
[[ -f "$DMG" ]] || fail "dmgbuild did not produce $DMG"
ok "Created $(du -sh $DMG | cut -f1) styled DMG"

# ── Notarize ──────────────────────────────────────────────────────────────────
step "Notarizing DMG"
# NOTARY_PROFILE is defined at the top and proven usable in preflight.

# The image itself is signed, not only the app inside it. An unsigned DMG
# reports "no usable signature" to spctl even with a valid ticket stapled, so
# the wrapper can never be assessed — a download that looks unsigned to
# Gatekeeper while the app within it is perfectly notarized. Signing has to
# precede submission; stapling afterwards leaves the signature intact.
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG" \
    || fail "Signing the DMG failed"

xcrun notarytool submit "$DMG" --wait --keychain-profile "$NOTARY_PROFILE"
xcrun stapler staple "$DMG"
ok "Notarization complete"

# ── Verify DMG ────────────────────────────────────────────────────────────────
step "Verifying DMG contents"
rm -rf "$MOUNT"
mkdir "$MOUNT"
hdiutil attach "$DMG" -mountpoint "$MOUNT" -quiet -nobrowse
DMG_VERSION=$(defaults read "$MOUNT/${APP_NAME}.app/Contents/Info.plist" CFBundleShortVersionString)
# Check the ticket on the copy that actually ships, not on the build product
# we stapled — those are the two that can drift apart. Captured before the
# detach so the volume is never left mounted on a failure.
if xcrun stapler validate "$MOUNT/${APP_NAME}.app" >/dev/null 2>&1; then
    DMG_APP_STAPLED=1
else
    DMG_APP_STAPLED=0
fi
# The installer window is these two files: the .DS_Store carrying the layout and
# the background art it points at. Without them the image opens as a plain folder.
DMG_DSSTORE=( "$MOUNT"/.DS_Store(N) )
DMG_BGART=( "$MOUNT"/.background.*(N) )
hdiutil detach "$MOUNT" -quiet
[[ "$DMG_APP_STAPLED" == 1 ]] || \
    fail "App inside the DMG carries no notarization ticket"
[[ "$DMG_VERSION" == "$VERSION" ]] || \
    fail "DMG version mismatch: expected $VERSION, got $DMG_VERSION"
(( ${#DMG_DSSTORE} && ${#DMG_BGART} )) || \
    fail "DMG has no installer window layout (.DS_Store and .background.* are not both present)"
ok "DMG contains $DMG_VERSION, with its installer window layout"

# ── Tag and push ──────────────────────────────────────────────────────────────
step "Tagging and pushing"
# The tag and the push name the commit the HEAD guard has just vouched for, not
# HEAD, which anything else in this clone can move (see the guard in preflight).
# The braces matter: zsh reads "$RELEASE_HEAD:r…" as the :r modifier.
assert_head_unmoved "tag and push $TAG"
git tag "$TAG" "$RELEASE_HEAD"
# REMOTE and BRANCH were resolved in preflight. One atomic push: the branch and
# the tag land together or not at all. As two pushes, a refused tag left the
# release commit on the branch with nothing tagging it. On failure nothing has
# been published, so the tag made just above is removed and a re-run starts clean.
if ! git push --atomic "$REMOTE" "${RELEASE_HEAD}:refs/heads/$BRANCH" "refs/tags/$TAG"; then
    git tag -d "$TAG" >/dev/null
    fail "Push to $REMOTE failed and nothing was published — the local $TAG tag has been removed"
fi
# `push -u` sets no upstream when the source is a SHA, so a clone that had none
# (the fallback in preflight) gets it here, and later runs resolve it as before.
if [[ -z "${UPSTREAM:-}" ]]; then
    git branch --quiet --set-upstream-to="$REMOTE/$BRANCH" "$BRANCH" \
        || warn "Could not set $BRANCH to track $REMOTE/$BRANCH — set it with: git branch -u $REMOTE/$BRANCH $BRANCH"
fi
ok "Pushed $TAG to $REMOTE/$BRANCH"

# ── GitHub release ────────────────────────────────────────────────────────────
step "Creating GitHub release"
# Every release says which macOS it needs: a line people read, and a marker the
# app's update check reads, which GitHub does not render. A Mac below it is told
# so instead of being offered a DMG whose app will not open there.
REQUIRES_FOOTER="

---
Requires macOS ${MIN_MACOS} or later.
<!-- minimum-macos: ${MIN_MACOS} -->"
# A curated description at release-notes/v<version>.md wins over the generated
# commit list. Use it when the release needs prose the log can't produce —
# licensing notes, a known-gap disclosure, an explanation of what changed and
# what deliberately didn't. Without one, fall back to subjects since the last tag.
#
# NOTES_FILE is defined with the other paths and its absence is gated in
# preflight, so reaching the generated branch here means --generated-notes was
# passed deliberately.
if [[ -f "$NOTES_FILE" ]]; then
    ok "Using curated notes: release-notes/${TAG}.md"
    gh release create "$TAG" "$DMG" \
        --repo "$REPO" \
        --title "${APP_NAME} ${TAG}" \
        --notes "$(<"$NOTES_FILE")${REQUIRES_FOOTER}"
else
    # grep -v exits 1 when it filters everything (e.g. first release with only this tag),
    # and set -e would abort — use `|| true` to keep going with an empty PREV_TAG.
    # App tags only: a non-release tag (a dependency release, a checkpoint) made
    # after the last release would otherwise be taken as it and silently shorten
    # these notes.
    PREV_TAG=$(git tag --list 'v[0-9]*' --sort=-creatordate | grep -v "^${TAG}$" | head -1 || true)
    if [[ -n "$PREV_TAG" ]]; then
        CHANGES=$(git log "${PREV_TAG}..HEAD" --pretty=format:"- %s" \
            | grep -v "^- Bump version" \
            | grep -v "^- Bump build number" \
            | grep -v "^- docs:" || true)
    else
        CHANGES=$(git log --pretty=format:"- %s" \
            | grep -v "^- Bump version" \
            | grep -v "^- Bump build number" \
            | grep -v "^- docs:" || true)
    fi
    [[ -n "$CHANGES" ]] || CHANGES="- Initial release"
    RELEASE_NOTES="### Changes
${CHANGES}"
    gh release create "$TAG" "$DMG" \
        --repo "$REPO" \
        --title "${APP_NAME} ${TAG}" \
        --notes "${RELEASE_NOTES}${REQUIRES_FOOTER}"
fi
ok "Release published"

# ── Publish GCS permalink ─────────────────────────────────────────────────────
step "Publishing GCS download permalink"
# Short TTL (60s) instead of no-cache — mirrors release-cloud-lib.sh. The
# short TTL keeps a freshly published build from being shadowed by a cached
# prior one for GCS's default 1 hour, while staying CACHEABLE: "no-cache"
# pushes the object off Google's fast media-serving path and anonymous
# downloads crawl at ~150 KB/s (~130x slower; the DMG looks hung). Verified
# empirically 2026-07-10 by A/B on the same object.
gcloud storage cp "$DMG" "$PERMALINK" \
    --cache-control="public, max-age=60"
gcloud storage objects update "$PERMALINK" \
    --add-acl-grant=entity=AllUsers,role=READER
ok "GCS permalink updated → DoublEnder.dmg (max-age=60)"

# ── Cloud release ─────────────────────────────────────────────────────────────
if [[ -f "$PROJECT_DIR/project.cloud.yml" ]]; then
    LOCAL_BUILD=$(awk -F'"' '/CURRENT_PROJECT_VERSION:/ {print $2; exit}' "$PROJECT_DIR/project.yml")
    "$PROJECT_DIR/scripts/release-cloud-from-local.sh" "$VERSION" "$LOCAL_BUILD"
else
    step "Skipping Cloud release"
    ok "No project.cloud.yml — restore private overlay to publish Cloud with Local releases"
fi

# ── Remove old releases (keep the ${KEEP_RELEASES} most recent) ───────────────
KEEP_RELEASES=5
step "Removing old releases (keeping ${KEEP_RELEASES} most recent)"
# Filtered to v* so non-release tags (build-dependency releases, checkpoints)
# are never in scope for pruning by date alone.
# Never prune the newest release for each minimum macOS that a later release
# left behind: it is the last version a Mac on that macOS can run. The update
# check stops there, and the docs and release notes send those users to it
# (WaxOnWaxOff 2.14.1 for macOS 14). Read from the minimum-macos marker every
# release's notes end with, newest first; a release from before the marker
# carries none and is pruned as before. The newest release overall is listed
# too, harmlessly, since KEEP_RELEASES already keeps it.
# The protection is only as good as the query behind it. That query used to end
# in `|| true`, so when it failed (no network, a rate limit, an expired token)
# PROTECTED_TAGS came back empty and the loop below pruned with nothing
# protected. ClipHack v1.27.1, the last build for macOS 14, lost its page that
# way or some other way nobody could reconstruct. So the answer has to prove
# itself: every release this script publishes ends with the marker, so the one
# published moments ago must be listed. The query gets three tries, a few
# seconds apart, in case GitHub's list lags behind the release just created.
# Without that proof nothing is pruned this time, and the next release prunes.
PROTECTED_TAGS=""
for attempt in 1 2 3; do
    if PROTECTED_TAGS=$(gh api "repos/${REPO}/releases?per_page=100" \
            --jq '.[] | select(.tag_name | test("^v[0-9]")) | [.published_at, .tag_name, (((.body // "") | capture("<!-- minimum-macos: (?<m>[0-9.]+) -->") | .m) // "")] | @tsv' \
            | sort -r | awk -F'\t' '$3 != "" && !seen[$3]++ { print $2 }') \
       && grep -qxF -- "$TAG" <<<"$PROTECTED_TAGS"; then
        break
    fi
    PROTECTED_TAGS=""
    if (( attempt < 3 )); then sleep 5; fi
done
OLD_TAGS=$(gh release list --repo "$REPO" --limit 100 --json tagName \
    --jq '.[].tagName' | grep -E '^v[0-9]' | tail -n +$((KEEP_RELEASES + 1)) || true)
if [[ -z "$PROTECTED_TAGS" ]]; then
    warn "Could not confirm which releases are the last for an older macOS, so no release pages were pruned this time (the release itself is published)"
elif [[ -z "$OLD_TAGS" ]]; then
    ok "No old releases to remove"
else
    while IFS= read -r old_tag; do
        if grep -qxF -- "$old_tag" <<<"$PROTECTED_TAGS"; then
            ok "Kept $old_tag: the newest release for its minimum macOS"
            continue
        fi
        # Prunes the release page and its asset, NOT the git tag. The tag is the
        # only durable pointer to what shipped: without it a version is
        # unbuildable from a clean clone and unreachable from its own history.
        # A release page is a convenience; a tag is the record.
        gh release delete "$old_tag" --repo "$REPO" --yes 2>/dev/null || true
        ok "Pruned release page for $old_tag (tag kept)"
    done <<< "$OLD_TAGS"
fi

# ── Remove old Pages deployments ─────────────────────────────────────────────
# Delegated to prune-deployments (mrk's bin/, on PATH) rather than kept as a
# copy here, as mrk-push does. The copy this replaced deleted every deployment
# but the newest, which is wrong precisely when this runs: the push above has
# just started a Pages deployment, so the newest can still be queued, building
# or failed while the one serving the site is the older, successful one it then
# deleted — taking the published pages offline until the new build finished, or
# indefinitely if it failed. prune-deployments always protects the most recent
# successful deployment and keeps ten, as the repo-standards skill asks. The
# release is published by now, so a missing tool or a failed prune is reported
# rather than failing the run.
step "Removing old Pages deployments"
if ! command -v prune-deployments &>/dev/null; then
    warn "prune-deployments is not on PATH (it ships in mrk's bin/) — Pages deployments were not pruned"
elif ! prune-deployments --repo "$REPO" --keep 10; then
    warn "Pruning Pages deployments reported errors — the release itself is published"
fi

# ── Clean up temp files ───────────────────────────────────────────────────────
step "Cleaning up"
rm -rf "$MOUNT" "$DERIVED_DATA"
rm -f "$DMG"
ok "Temp files removed"

RELEASE_URL="https://github.com/${REPO}/releases/tag/${TAG}"
echo "\n✓ ${APP_NAME} ${TAG} released successfully."
echo "  $RELEASE_URL"
open "$RELEASE_URL"
