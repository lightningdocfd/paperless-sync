#!/usr/bin/env bash
set -euo pipefail

# Succeeds only if the commit is on origin/main and its newest CI run there passed with every job run.
# Waits while that run is queued or running; anything else fails. Needs gh, jq and full git history.
#
# Usage: ./scripts/require-ci.sh COMMIT_SHA

SHA="${1:?usage: require-ci.sh COMMIT_SHA}"
WAIT_SECONDS="${CI_WAIT_SECONDS:-5400}"
APPEAR_SECONDS="${CI_APPEAR_SECONDS:-300}"
POLL_SECONDS="${CI_POLL_SECONDS:-30}"

die() {
    echo "✗ $*" >&2
    exit 1
}

git merge-base --is-ancestor "${SHA}" origin/main || die "${SHA} is not on origin/main."

SECONDS=0
while true; do
    state="unreadable"
    if runs="$(gh run list --workflow ci.yml --commit "${SHA}" --limit 50 \
        --json databaseId,event,headBranch,status,conclusion)"; then
        # Pull request runs test a merge commit, so only runs of the commit itself count.
        run="$(jq -r '[.[] | select(.event == "workflow_dispatch" or (.event == "push" and .headBranch == "main"))]
            | max_by(.databaseId) // empty | "\(.databaseId) \(.status) \(.conclusion)"' <<< "${runs}")"
        read -r id status conclusion <<< "${run}" || true
        if [[ -z "${run}" ]]; then
            state="missing"
        elif [[ "${status}" != "completed" ]]; then
            state="${status}"
        elif [[ "${conclusion}" != "success" ]]; then
            die "CI run ${id} for ${SHA} concluded '${conclusion}'. Re-run CI, then re-run this workflow."
        elif jobs="$(gh run view "${id}" --json jobs)"; then
            # A docs-only run reports success with the macOS jobs skipped.
            jq -e '.jobs | length > 0 and all(.conclusion == "success")' <<< "${jobs}" > /dev/null ||
                die "CI run ${id} did not run and pass every job. Start CI by hand on main, then re-run this."
            echo "CI run ${id} passed for ${SHA}."
            exit 0
        fi
    fi

    [[ "${state}" != "missing" ]] || ((SECONDS < APPEAR_SECONDS)) || die "No CI run on main for ${SHA}."
    ((SECONDS < WAIT_SECONDS)) || die "Gave up waiting for CI on ${SHA} (last state: ${state})."
    echo "Waiting for CI on ${SHA} (${state})."
    sleep "${POLL_SECONDS}"
done
