#!/usr/bin/env bash
# Tests for commit-pins.sh. The same file in both repositories, like the library:
#   private  scripts/test-commit-pins.sh        -> scripts/lib/commit-pins.sh
#   public   .github/scripts/test-commit-pins.sh -> .github/scripts/commit-pins.sh
# COMMIT_PINS_LIB overrides the library, which is how a mutated copy is run against it.
#
# Every case builds a real git repository in a scratch directory: the check reads tags
# and the action.yml AT a tag, and a stub would only test the stub. No network.
#
# No version literal here either (see the library's header): versions are built by ver().
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
lib="${COMMIT_PINS_LIB:-}"
[ -n "$lib" ] || { [ -f "$here/lib/commit-pins.sh" ] && lib="$here/lib/commit-pins.sh"; }
[ -n "$lib" ] || lib="$here/commit-pins.sh"
. "$lib"
pass=0; fail=0
ck() { local l="$1"; shift; if "$@"; then pass=$((pass+1)); printf '  ok    %s\n' "$l"; else fail=$((fail+1)); printf '  FAIL  %s\n' "$l"; fi; }
has()  { grep -qF -- "$1" <<<"$out"; }
hasnt() { ! grep -qF -- "$1" <<<"$out"; }

ver() { printf 'v%s' "$1"; }
OLD="$(ver 1.25.0)"; CUR="$(ver 1.26.0)"; NEXT="$(ver 1.27.0)"
ACTION="initialcodess/logdrop-taint-ios-action"
RAW="raw.githubusercontent.com"
VAR="LOGDROP_ACTION""_SHA"
OTHER=$(printf 'ab%.0s' $(seq 20))

scratch="$(mktemp -d)"; trap 'rm -rf "$scratch"' EXIT
n=0
g() { git -C "$repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
action() {
    cat > "$repo/action.yml" <<YML
inputs:
  analyzer-version:
    description: which release
    default: "$1"
YML
}
readme()   { printf -- '- uses: %s@%s  # v1\n' "$ACTION" "$1" > "$repo/README.md"; }
examples() {
    mkdir -p "$repo/examples"
    # The variable's name is assembled, so this file is not itself a pin the check finds
    # when it scans the public tree it lives in.
    printf '%s=%s\nBASE="https://%s/%s/%s/examples"\n' \
        "$VAR" "$1" "$RAW" "$ACTION" "${2:-\$$VAR}" > "$repo/examples/README.md"
}
commit() { g add -A >/dev/null && g commit -qm "$1"; }

# A repository shaped like the real one: OLD released at R0, CUR released at R1 (the
# release job's own pin commit, still carrying the previous pins), then the human
# follow-up F that points every pin at R1. Sets $repo, $R0, $R1.
fresh() {
    n=$((n+1)); repo="$scratch/r$n"; mkdir -p "$repo"; g init -q
    action "$OLD"; readme "$OTHER"; examples "$OTHER"; commit "release OLD"
    R0="$(g rev-parse HEAD)"; g tag "$OLD"
    readme "$R0"; examples "$R0"; commit "follow-up OLD"
    action "$CUR"; commit "Pin CUR"
    R1="$(g rev-parse HEAD)"; g tag "$CUR"
    readme "$R1"; examples "$R1"; commit "follow-up CUR"
}
run() { out=$(commit_pins_check "$repo" "$@" 2>&1); rc=$?; }

fresh; run
ck "pins naming the release commit pass"            [ "$rc" = 0 ]
ck "and the message names that commit"              has "names $R1, the commit $CUR points to"

fresh; readme "$R0"; commit "stale README"; run
ck "a README pin naming the previous release fails" [ "$rc" = 1 ]
ck "it names the file and line"                     has "README.md:1 names $R0"
ck "it prints the exact value expected"             has "Expected every pin to be $R1"

fresh; examples "$R0"; commit "stale snippet"; run
ck "a stale LOGDROP_ACTION_SHA fails"               [ "$rc" = 1 ]
ck "it names the variable's line"                   has "examples/README.md:1 sets LOGDROP_ACTION_SHA to $R0"

# The Android lesson: a variable holding a tag LOOKS pinned, the URL still reads the
# variable.
fresh; examples "$CUR"; commit "tag in variable"; run
ck "LOGDROP_ACTION_SHA holding a tag fails"         [ "$rc" = 1 ]
ck "and says it is not a commit"                    has "to '$CUR', which is not a commit"

fresh; examples "$R1" "$CUR"; commit "fetch by tag"; run
ck "a fetch from a tag fails"                       [ "$rc" = 1 ]
ck "it names what it fetches from"                  has "fetches from '$CUR', which can move"
fresh; examples "$R1" "main"; commit "fetch by branch"; run
ck "a fetch from a branch fails"                    [ "$rc" = 1 ]
fresh; examples "$R1" "$R1"; commit "fetch by sha"; run
ck "a fetch naming the commit in the URL passes"    [ "$rc" = 0 ]

# EVERY pin, not some: one stale beside a correct one is still a failure.
fresh; printf -- '- uses: %s@%s\n- uses: %s@%s\n' "$ACTION" "$R1" "$ACTION" "$R0" > "$repo/README.md"
commit "one of two stale"; run
ck "one stale pin beside a correct one fails"       [ "$rc" = 1 ]
ck "it reports the stale one's line"                has "README.md:2 names $R0"

fresh; rm -rf "$repo/examples"; printf 'no pins\n' > "$repo/README.md"; commit "no pins"; run
ck "a tree with no pin at all fails"                [ "$rc" = 1 ]
ck "and says it matched nothing"                    has "carries no commit pin at all"

# THE GUARD. The release pushed its pin commit but has not moved its tag yet: the tag
# still names the commit before the pins. Reading it would print a wrong expectation.
fresh; action "$NEXT"; commit "Pin NEXT"; g tag "$NEXT" "$R1"; run
ck "a tag behind its own pin commit fails"          [ "$rc" = 1 ]
ck "it says re-run"                                 has "Re-run this check"
ck "it prints no expected value"                    hasnt "Expected"
ck "nor the commit the lagging tag names"           hasnt "$R1"

fresh; action "$NEXT"; commit "Pin NEXT, never tagged"; run
ck "a version with no tag fails"                    [ "$rc" = 1 ]
ck "it says there is no tag"                        has "no tag $NEXT"

# Annotated tags resolve to a tag object; the commit behind it is what a pin names.
fresh; g tag -d "$CUR" >/dev/null; g tag -a -m annotated "$CUR" "$R1"; run
ck "an annotated release tag passes"                [ "$rc" = 0 ]

# Files outside the action's tree: the private README copy.
fresh; ext="$repo.ext.md"
printf -- '- uses: %s@%s\n' "$ACTION" "$R1" > "$ext"; run "$ext"
ck "a correct extra file passes"                    [ "$rc" = 0 ]
printf -- '- uses: %s@%s\n' "$ACTION" "$R0" > "$ext"; run "$ext"
ck "a stale extra file fails"                       [ "$rc" = 1 ]
ck "it names the extra file"                        has "$ext:1 names $R0"
printf 'nothing\n' > "$ext"; run "$ext"
ck "an extra file with no pin fails"                [ "$rc" = 1 ]
run "$repo.missing"
ck "a missing extra file is refused"                [ "$rc" = 2 ]

out=$(commit_pins_check "$scratch/nope" 2>&1); ck "a directory that is not a checkout is refused" [ "$?" = 2 ]

# Before a release: the tree still installs the previous release, which is checked.
fresh; out=$(commit_pins_before_release "$repo" "$NEXT" 2>&1); rc=$?
ck "before a release, correct pins pass"            [ "$rc" = 0 ]
fresh; readme "$R0"; commit "stale"; out=$(commit_pins_before_release "$repo" "$NEXT" 2>&1); rc=$?
ck "before a release, a stale pin stops it"         [ "$rc" = 1 ]
ck "and prints the value expected"                  has "Expected every pin to be $R1"
# A re-run of a release that already pinned the tree but did not move its tag must not
# be stopped by the guard: it is the run that finishes the release.
fresh; action "$NEXT"; commit "Pin NEXT"; g tag "$NEXT" "$R1"
out=$(commit_pins_before_release "$repo" "$NEXT" 2>&1); rc=$?
ck "a re-run of the same release is not stopped"    [ "$rc" = 0 ]
ck "and says it is a re-run"                        has "re-run of that release"
out=$(commit_pins_before_release "$repo" "1.27.0" 2>&1)
ck "a version without the v is refused"             [ "$?" = 2 ]

cdir="$(mktemp -d)"
cat > "$cdir/caller.sh" <<CALLER
. "$lib"
commit_pins_check "/nonexistent" >/dev/null 2>&1
echo "the caller is still running"
CALLER
ck "sourcing it does not abort a caller with no set -e" \
  [ "$(bash "$cdir/caller.sh" 2>&1)" = "the caller is still running" ]
rm -rf "$cdir"

echo "  ---- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
