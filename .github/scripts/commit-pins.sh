#!/usr/bin/env bash
# Does every commit pin a customer copies name the commit of the current release?
#
#   commit_pins_check <public-checkout> [extra-file...]
#   commit_pins_before_release <public-checkout> <version-being-released> [extra-file...]
#
# THE SAME FILE LIVES IN TWO REPOSITORIES, byte for byte:
#   initialcodess/logdrop-taint-ios-action   .github/scripts/commit-pins.sh
#       run by .github/workflows/commit-pins.yml on every push to main, weekly, and by hand
#   initialcodess/LogDrop-iOS-Source-Analyzer   scripts/lib/commit-pins.sh
#       run by the release job BEFORE anything is published
# The public workflow cannot read the private repository and the release job runs only
# code from its own checkout, so neither can source the other's copy. Change both.
#
# WHAT A COMMIT PIN IS. The README hands customers
# `uses: initialcodess/logdrop-taint-ios-action@<40 hex>`, and examples/README.md fetches
# the installer and the panel script from raw.githubusercontent.com at
# `$LOGDROP_ACTION_SHA`, a 40-hex commit. Content at a commit never changes; a tag can
# move, and raw.githubusercontent.com serves a moved tag stale for minutes.
#
# WHAT "RIGHT" MEANS. The commit the tag v<action.yml analyzer-version default> points
# to: the commit the release job cut that release at. Not `v1`: `v1` must equal `main`
# (.github/workflows/v1-tag.yml), and a README cannot carry the hash of the commit that
# contains it. That is also why these pins are NOT rewritten by the release job
# (pin-public-tree.sh rewrites version strings only): the release commit is the one the
# job creates, so the pin naming it can only be written in a LATER commit, by a human.
# This check only tells you; it never rewrites anything.
#
# THE GUARD. Right after a release pushes its pin commit, and before it moves its tag
# onto that commit, the tag still names the commit BEFORE the pins. Reading the tag then
# would print a wrong "expected" value with full confidence. So the commit the tag names
# must itself install the version it is named after; if it does not, the release has
# not finished, the check fails, says re-run, and prints NO expected value.
#
# No version literal appears in this file or its test. The release job's
# pin-public-tree.sh rewrites every "v" + three dotted numbers in .sh and .yml files of
# the public tree, and its gate fails on any it did not rewrite; this file lives in
# that tree.
#
# DELIBERATELY NO `set -e`: sourced, so options set here would apply to the caller.
# Returns 0 agree, 1 disagree or cannot tell, 2 bad input.

# The analyzer-version default out of an action.yml on stdin.
_commit_pins_default() {
    sed -n '/^  analyzer-version:/,/default:/p' \
      | sed -nE 's/.*default:[[:space:]]*"(v[0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' \
      | head -1
}

# `file:line:match` for every pin-shaped string in the given files (or, with no files,
# every tracked file of the checkout).
_commit_pins_grep() {
    local tree="$1" rx="$2"; shift 2
    if [ "$#" -eq 0 ]; then
        git -C "$tree" grep -nIoE "$rx" -- . 2>/dev/null
    else
        grep -nHoE "$rx" "$@" 2>/dev/null
    fi
}

_commit_pins_scan() {
    # Prints one problem per line; prints `count <n>` last with the number of pins seen.
    local tree="$1" want="$2"; shift 2
    local hex='[0-9a-f]{40}'
    local hit file line value count=0

    # 1. The action named by commit: `uses: ...@<sha>` and `.../logdrop-taint-ios-action/<sha>/...`.
    while IFS= read -r hit; do
        [ -n "$hit" ] || continue
        file="${hit%%:*}"; hit="${hit#*:}"; line="${hit%%:*}"; value="${hit##*[@/]}"
        count=$((count + 1))
        [ "$value" = "$want" ] || echo "$file:$line names $value"
    done <<EOF
$(_commit_pins_grep "$tree" "logdrop-taint-ios-action[@/]$hex" "$@")
EOF

    # 2. The variable the fetch snippets interpolate. A variable holding a tag looks
    # pinned - the URL still reads $LOGDROP_ACTION_SHA - so its VALUE is checked.
    while IFS= read -r hit; do
        [ -n "$hit" ] || continue
        file="${hit%%:*}"; hit="${hit#*:}"; line="${hit%%:*}"; value="${hit#*:}"
        value="$(printf '%s' "$value" | sed -E 's/^LOGDROP_ACTION_SHA[[:space:]]*[:=][[:space:]]*["'"'"']?//')"
        count=$((count + 1))
        if ! printf '%s' "$value" | grep -qxE "$hex"; then
            echo "$file:$line sets LOGDROP_ACTION_SHA to '${value}', which is not a commit"
        elif [ "$value" != "$want" ]; then
            echo "$file:$line sets LOGDROP_ACTION_SHA to $value"
        fi
    done <<EOF
$(_commit_pins_grep "$tree" "LOGDROP_ACTION_SHA[[:space:]]*[:=][[:space:]]*[\"']?[^\"'[:space:]#;)]*" "$@")
EOF

    # 3. Every fetch from raw.githubusercontent.com names a commit or that variable.
    # Checking only the pins that turn up would let one snippet slip back to a tag while
    # the others keep the count happy.
    while IFS= read -r hit; do
        [ -n "$hit" ] || continue
        file="${hit%%:*}"; hit="${hit#*:}"; line="${hit%%:*}"; value="${hit##*/}"
        case "$value" in
            '$LOGDROP_ACTION_SHA'|'${LOGDROP_ACTION_SHA}') : ;;
            *) printf '%s' "$value" | grep -qxE "$hex" \
                 || echo "$file:$line fetches from '$value', which can move" ;;
        esac
    done <<EOF
$(_commit_pins_grep "$tree" "raw\.githubusercontent\.com/initialcodess/logdrop-taint-ios-action/[^/\"'[:space:])]+" "$@")
EOF

    echo "count $count"
}

commit_pins_check() {
    local tree="$1"; shift
    if ! git -C "$tree" rev-parse --git-dir >/dev/null 2>&1 || [ ! -f "$tree/action.yml" ]; then
        echo "commit_pins_check: '$tree' is not a checkout of the action" >&2; return 2
    fi
    local f
    for f in "$@"; do
        [ -f "$f" ] || { echo "commit_pins_check: no such file: '$f'" >&2; return 2; }
    done

    local version
    version="$(_commit_pins_default < "$tree/action.yml")"
    if [ -z "$version" ]; then
        echo "Could not read the analyzer-version default out of $tree/action.yml." >&2
        return 1
    fi

    local want
    want="$(git -C "$tree" rev-list -n1 "refs/tags/$version" 2>/dev/null)"
    if [ -z "$want" ]; then
        echo "action.yml installs $version, but there is no tag $version to compare against." >&2
        return 1
    fi

    local at_tag
    at_tag="$(git -C "$tree" show "$want:action.yml" 2>/dev/null | _commit_pins_default)"
    if [ "$at_tag" != "$version" ]; then
        echo "The release $version has not finished: the commit its tag names installs"
        echo "'${at_tag:-nothing readable}', not $version. The release moves that tag onto its pin"
        echo "commit as its last step. Re-run this check once it has. No expected value is"
        echo "printed, because the one this tag gives would be wrong."
        return 1
    fi

    local out problems count rc=0 scope label
    for scope in tree "$@"; do
        if [ "$scope" = tree ]; then
            out="$(_commit_pins_scan "$tree" "$want")"; label="the action's tree"
        else
            out="$(_commit_pins_scan "$tree" "$want" "$scope")"; label="$scope"
        fi
        count="$(printf '%s\n' "$out" | sed -n 's/^count //p')"
        problems="$(printf '%s\n' "$out" | grep -v '^count ' || true)"
        if [ -n "$problems" ]; then
            printf '%s\n' "$problems"
            rc=1
        fi
        # A check that matched nothing has checked nothing.
        if [ "${count:-0}" -eq 0 ]; then
            echo "$label carries no commit pin at all; a pattern that stopped matching reads as clean."
            rc=1
        fi
    done

    if [ "$rc" -ne 0 ]; then
        echo "Expected every pin to be $want, the commit $version points to."
        return 1
    fi
    echo "Every commit pin names $want, the commit $version points to."
    return 0
}

# Before a release publishes anything: the pins must name the PREVIOUS release, which
# is what action.yml still installs at that moment. A release that already moved the
# tree to its own version is a re-run of one that half-failed; holding it here would
# stop the re-run that finishes it, so that case passes and says why.
commit_pins_before_release() {
    local tree="$1" releasing="$2"; shift 2
    case "$releasing" in v[0-9]*.[0-9]*.[0-9]*) : ;; *)
        echo "commit_pins_before_release: '$releasing' is not a version tag" >&2; return 2 ;;
    esac
    if [ -f "$tree/action.yml" ] \
       && [ "$(_commit_pins_default < "$tree/action.yml")" = "$releasing" ]; then
        echo "The action already installs $releasing: this is a re-run of that release."
        echo "Its commit pins are checked after it finishes, by the action repository's workflow."
        return 0
    fi
    commit_pins_check "$tree" "$@"
}
