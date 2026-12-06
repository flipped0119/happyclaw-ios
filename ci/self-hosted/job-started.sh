#!/bin/bash
# Runner hook (ACTIONS_RUNNER_HOOK_JOB_STARTED) for the self-hosted Mac.
#
# Choosing a runner in the workflow is not a security boundary: anyone opening a pull request
# from a fork can edit `runs-on` to target this machine. This hook runs from a directory outside
# the checked-out code before any job step and refuses every job that could carry code from
# outside this repository.
#
#   job-started.sh               hook mode (reads GITHUB_* from the runner)
#   job-started.sh --self-test   offline tests of the acceptance rules
set -euo pipefail

TRUSTED_REPO="flipped0119/happyclaw-apple"
TRUSTED_ACTORS="${HC_TRUSTED_ACTORS:-flipped0119}"
JQ="$(command -v jq || echo /opt/homebrew/bin/jq)"

is_trusted_actor() {
  local actor="$1" t
  [ -n "$actor" ] || return 1
  for t in $(printf '%s' "$TRUSTED_ACTORS" | tr ',' ' '); do
    [ "$actor" = "$t" ] && return 0
  done
  return 1
}

# check <repo> <event> <event_path> <actor> [triggering_actor]:
# prints the rejection reason, empty when accepted.
check() {
  local repo="$1" event="$2" event_path="$3" actor="${4:-}" triggering="${5:-}" head_repo
  if [ "$repo" != "$TRUSTED_REPO" ]; then
    echo "repository ${repo:-unknown} is not $TRUSTED_REPO"
    return 0
  fi
  if ! is_trusted_actor "$actor"; then
    echo "actor '${actor:-unknown}' is not trusted for the self-hosted runner"
    return 0
  fi
  if [ -n "$triggering" ] && ! is_trusted_actor "$triggering"; then
    echo "triggering actor '${triggering}' is not trusted for the self-hosted runner"
    return 0
  fi
  case "$event" in
    push|workflow_dispatch|schedule)
      # Only people with write access can push branches/tags or dispatch workflows here.
      ;;
    pull_request)
      if [ ! -x "$JQ" ]; then echo "jq not available to inspect the pull request"; return 0; fi
      if [ ! -f "$event_path" ]; then echo "event payload missing"; return 0; fi
      head_repo="$("$JQ" -r '.pull_request.head.repo.full_name // ""' "$event_path" 2>/dev/null || true)"
      if [ "$head_repo" != "$TRUSTED_REPO" ]; then
        echo "pull request from fork '${head_repo:-unknown}' must run on GitHub-hosted runners"
      fi
      ;;
    *)
      echo "event '${event:-unknown}' is not allowed on the self-hosted runner"
      ;;
  esac
}

self_test() {
  local dir pass=0
  dir="$(mktemp -d)"
  trap 'rm -rf "$dir"' RETURN
  printf '{"pull_request":{"head":{"repo":{"full_name":"%s"}}}}' "$TRUSTED_REPO" > "$dir/same.json"
  printf '{"pull_request":{"head":{"repo":{"full_name":"someone/happyclaw-apple"}}}}' > "$dir/fork.json"
  printf '{"pull_request":{"head":{"repo":null}}}' > "$dir/deleted.json"
  printf 'not json' > "$dir/bad.json"
  expect() {
    local want="$1"; shift
    local got
    got="$(check "$@")"
    if { [ "$want" = accept ] && [ -n "$got" ]; } || { [ "$want" = reject ] && [ -z "$got" ]; }; then
      echo "FAIL: check $* => '${got}' (expected ${want})" >&2
      exit 1
    fi
    pass=$((pass + 1))
  }
  local me=flipped0119
  TRUSTED_ACTORS="$me"
  expect accept "$TRUSTED_REPO" push "" "$me"
  expect accept "$TRUSTED_REPO" push "" "$me" "$me"
  expect accept "$TRUSTED_REPO" workflow_dispatch "" "$me"
  expect accept "$TRUSTED_REPO" schedule "" "$me"
  expect accept "$TRUSTED_REPO" pull_request "$dir/same.json" "$me"
  expect reject "$TRUSTED_REPO" pull_request "$dir/fork.json" "$me"
  expect reject "$TRUSTED_REPO" pull_request "$dir/deleted.json" "$me"
  expect reject "$TRUSTED_REPO" pull_request "$dir/bad.json" "$me"
  expect reject "$TRUSTED_REPO" pull_request "$dir/missing.json" "$me"
  expect reject "$TRUSTED_REPO" pull_request_target "$dir/same.json" "$me"
  expect reject "$TRUSTED_REPO" issue_comment "" "$me"
  expect reject "$TRUSTED_REPO" workflow_run "" "$me"
  expect reject "someone/happyclaw-apple" push "" "$me"
  expect reject "" push "" "$me"
  expect reject "$TRUSTED_REPO" push "" "collaborator"
  expect reject "$TRUSTED_REPO" push "" ""
  expect reject "$TRUSTED_REPO" pull_request "$dir/same.json" "collaborator"
  expect reject "$TRUSTED_REPO" push "" "$me" "collaborator"
  expect reject "$TRUSTED_REPO" push "" "flipped0119x"
  TRUSTED_ACTORS="alice, $me"
  expect accept "$TRUSTED_REPO" push "" "$me"
  expect accept "$TRUSTED_REPO" push "" "alice"
  expect reject "$TRUSTED_REPO" push "" "bob"
  echo "ci/self-hosted/job-started.sh self-test passed (${pass} cases)."
}

if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit 0
fi

reason="$(check "${GITHUB_REPOSITORY:-}" "${GITHUB_EVENT_NAME:-}" "${GITHUB_EVENT_PATH:-}" \
  "${GITHUB_ACTOR:-}" "${GITHUB_TRIGGERING_ACTOR:-}")"
if [ -n "$reason" ]; then
  echo "::error::Self-hosted runner refuses this job: $reason" >&2
  exit 1
fi

# Job logs of this public repository are public: keep the Mac's home directory out of them.
echo "::add-mask::$HOME"
echo "Self-hosted runner accepted ${GITHUB_EVENT_NAME} job for ${GITHUB_REPOSITORY}"
