#!/usr/bin/env bash
# Chooses where the Apple build jobs run: the self-hosted Mac runner when its heartbeat says it is
# online and idle, nothing is already queued for it and the actor is trusted; otherwise the
# GitHub-hosted `xcode-27` runner. Needs no secrets.
#
# Inputs (environment):
#   HC_MINI_RUNNER        Repository variable written every ~60s by the heartbeat on the Mac
#                         (ci/self-hosted/heartbeat.sh): {"online":bool,"busy":bool,"ts":<unix s>}.
#                         Missing, unparsable or older than HEARTBEAT_MAX_AGE => hosted.
#   HEARTBEAT_MAX_AGE     Seconds (default 120).
#   ACTOR                 github.actor of the run.
#   TRUSTED_ACTORS        Space/comma separated logins allowed on the self-hosted runner
#                         (the runner's job-started hook enforces the same list).
#   GH_TOKEN              Workflow GITHUB_TOKEN with `actions: read`, used to count jobs already
#                         queued for the self-hosted runner. Optional.
#   RUNNER_PREFERENCE     Repository variable: auto (default) | hosted | self-hosted.
#                         `hosted` is a kill switch; `self-hosted` skips the heartbeat check.
#   SELF_HOSTED_LABEL     Runner label (default: hc-apple-mini).
#   SELF_HOSTED_ALLOWED   0 => always hosted for this workflow (default: 1).
#   NOT_ALLOWED_REASON    Reason reported when SELF_HOSTED_ALLOWED=0.
#
# Outputs (GITHUB_OUTPUT): runner (JSON for fromJSON), kind (self-hosted|hosted), reason.
#
# Usage:
#   bash ci/pick_runner.sh              # decide and write outputs
#   bash ci/pick_runner.sh --self-test  # offline decision-table tests
set -euo pipefail

LABEL="${SELF_HOSTED_LABEL:-hc-apple-mini}"
HOSTED_RUNNER='"xcode-27"'
SELF_HOSTED_RUNNER="[\"self-hosted\",\"${LABEL}\"]"
API="${GITHUB_API_URL:-https://api.github.com}"
MAX_AGE="${HEARTBEAT_MAX_AGE:-120}"

actor_trusted() {
  local actor="$1" list="$2" t
  [ -n "$actor" ] || return 1
  for t in $(printf '%s' "$list" | tr ',' ' '); do
    [ "$actor" = "$t" ] && return 0
  done
  return 1
}

# decide <preference> <heartbeat_json> <now> <queued:int|unknown> <allowed:0|1> <actor_trusted:0|1>
# Prints "<kind>\t<reason>".
decide() {
  local preference="${1:-auto}" heartbeat="$2" now="$3" queued="$4" allowed="${5:-1}" trusted="${6:-0}"
  if [ "$allowed" != "1" ]; then
    printf 'hosted\t%s\n' "${NOT_ALLOWED_REASON:-Self-hosted runner not allowed for this workflow}"
    return 0
  fi
  if [ "$trusted" != "1" ]; then
    printf 'hosted\tActor is not in the trusted list for the self-hosted runner (fork or collaborator)\n'
    return 0
  fi
  case "$preference" in
    hosted)
      printf 'hosted\tRUNNER_PREFERENCE=hosted (self-hosted runner disabled by repository variable)\n'
      return 0 ;;
    self-hosted)
      printf 'self-hosted\tRUNNER_PREFERENCE=self-hosted (forced, heartbeat not checked)\n'
      return 0 ;;
    auto|"") ;;
    *)
      printf 'hosted\tUnknown RUNNER_PREFERENCE=%s, falling back to GitHub-hosted\n' "$preference"
      return 0 ;;
  esac

  if [ -z "$heartbeat" ]; then
    printf 'hosted\tNo heartbeat (repository variable HC_MINI_RUNNER missing)\n'
    return 0
  fi
  local parsed online busy ts age
  if ! parsed="$(jq -r 'if (type == "object") and (.online | type == "boolean") and (.busy | type == "boolean") and (.ts | type == "number")
      then "\(.online) \(.busy) \(.ts | floor)" else error("bad") end' <<< "$heartbeat" 2>/dev/null)"; then
    printf 'hosted\tHeartbeat could not be parsed\n'
    return 0
  fi
  read -r online busy ts <<< "$parsed"
  age=$((now - ts))
  if [ "$age" -gt "$MAX_AGE" ]; then
    printf 'hosted\tHeartbeat is stale (%ss old, limit %ss)\n' "$age" "$MAX_AGE"
    return 0
  fi
  if [ "$age" -lt -60 ]; then
    printf 'hosted\tHeartbeat timestamp is in the future (%ss)\n' "$((-age))"
    return 0
  fi
  if [ "$online" != "true" ]; then
    printf 'hosted\tSelf-hosted runner %s is offline (heartbeat %ss old)\n' "$LABEL" "$age"
    return 0
  fi
  if [ "$busy" != "false" ]; then
    printf 'hosted\tSelf-hosted runner %s is busy (heartbeat %ss old)\n' "$LABEL" "$age"
    return 0
  fi
  if [ "$queued" = "unknown" ]; then
    printf 'self-hosted\tSelf-hosted runner %s is online and idle (heartbeat %ss old, queue length unknown)\n' "$LABEL" "$age"
  elif [ "$queued" -gt 0 ]; then
    printf 'hosted\tSelf-hosted runner %s is idle but %s job(s) are already queued or running on it\n' "$LABEL" "$queued"
  else
    printf 'self-hosted\tSelf-hosted runner %s is online and idle (heartbeat %ss old)\n' "$LABEL" "$age"
  fi
}

api_get() {
  local token="$1" path="$2"
  curl -fsS --max-time 15 --retry 2 --retry-delay 2 \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${API}${path}"
}

# Counts queued or running jobs from other workflow runs of this repository that target the
# self-hosted label (the heartbeat can lag by up to a minute).
count_queued_jobs() {
  local token="$1" repo="$2" current_run="${3:-}"
  local run_ids="" total=0 status body ids run_id n
  # Every request must succeed; any failure makes the queue length unknown.
  for status in queued in_progress; do
    body="$(api_get "$token" "/repos/${repo}/actions/runs?status=${status}&per_page=50")" || return 1
    ids="$(jq -r '.workflow_runs[].id' <<< "$body")" || return 1
    run_ids="${run_ids}${ids}"$'\n'
  done
  for run_id in $(printf '%s' "$run_ids" | sort -u); do
    [ "$run_id" = "$current_run" ] && continue
    body="$(api_get "$token" "/repos/${repo}/actions/runs/${run_id}/jobs?filter=latest&per_page=100")" || return 1
    n="$(jq --arg label "$LABEL" '[.jobs[] | select((.status == "queued" or .status == "waiting" or .status == "pending" or .status == "in_progress") and any(.labels[]?; . == $label))] | length' <<< "$body")" || return 1
    case "$n" in ''|*[!0-9]*) return 1 ;; esac
    total=$((total + n))
  done
  printf '%s\n' "$total"
}

emit() {
  local kind="$1" reason="$2" runner
  if [ "$kind" = "self-hosted" ]; then runner="$SELF_HOSTED_RUNNER"; else runner="$HOSTED_RUNNER"; fi
  echo "Selected ${kind} runner ${runner}: ${reason}"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
      echo "runner=${runner}"
      echo "kind=${kind}"
      echo "reason=${reason}"
    } >> "$GITHUB_OUTPUT"
  fi
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      echo "### Runner selection"
      echo ""
      echo "- Selected: \`${kind}\` → \`${runner}\`"
      echo "- Reason: ${reason}"
      if [ "$kind" = "self-hosted" ]; then
        echo "- Note: the heartbeat can lag by up to a minute, so another run may take the runner first; this job then waits in its queue."
      fi
    } >> "$GITHUB_STEP_SUMMARY"
  fi
}

main() {
  local preference="${RUNNER_PREFERENCE:-auto}"
  local allowed="${SELF_HOSTED_ALLOWED:-1}"
  local heartbeat="${HC_MINI_RUNNER:-}"
  local now trusted=0 queued="unknown" result
  now="$(date +%s)"
  actor_trusted "${ACTOR:-}" "${TRUSTED_ACTORS:-}" && trusted=1

  result="$(decide "$preference" "$heartbeat" "$now" unknown "$allowed" "$trusted")"
  # Only spend API calls on the queue when the heartbeat would pick the self-hosted runner.
  if [ "${result%%$'\t'*}" = "self-hosted" ] && [ "$preference" != "self-hosted" ] && [ -n "${GH_TOKEN:-}" ]; then
    queued="$(count_queued_jobs "$GH_TOKEN" "$GITHUB_REPOSITORY" "${GITHUB_RUN_ID:-}" || echo unknown)"
    result="$(decide "$preference" "$heartbeat" "$now" "$queued" "$allowed" "$trusted")"
  fi
  emit "${result%%$'\t'*}" "${result#*$'\t'}"
}

self_test() {
  local pass=0 now=1800000000
  check() {
    local expected="$1"; shift
    local got
    got="$(decide "$@")"
    if [ "${got%%$'\t'*}" != "$expected" ]; then
      echo "FAIL: decide $* => ${got} (expected ${expected})" >&2
      exit 1
    fi
    pass=$((pass + 1))
  }
  local fresh=$((now - 30))
  local idle="{\"online\":true,\"busy\":false,\"ts\":${fresh}}"
  local busy="{\"online\":true,\"busy\":true,\"ts\":${fresh}}"
  local offline="{\"online\":false,\"busy\":false,\"ts\":${fresh}}"
  local stale="{\"online\":true,\"busy\":false,\"ts\":$((now - 121))}"
  local edge="{\"online\":true,\"busy\":false,\"ts\":$((now - 120))}"
  local future="{\"online\":true,\"busy\":false,\"ts\":$((now + 600))}"

  check self-hosted auto "$idle" "$now" 0 1 1
  check self-hosted auto "$idle" "$now" unknown 1 1
  check self-hosted auto "$edge" "$now" 0 1 1
  check hosted auto "$idle" "$now" 2 1 1
  check hosted auto "$busy" "$now" 0 1 1
  check hosted auto "$offline" "$now" 0 1 1
  check hosted auto "$stale" "$now" 0 1 1
  check hosted auto "$future" "$now" 0 1 1
  check hosted auto "" "$now" 0 1 1
  check hosted auto "not json" "$now" 0 1 1
  check hosted auto '{"online":"true","busy":false,"ts":1}' "$now" 0 1 1
  check hosted auto '{"online":true,"busy":false}' "$now" 0 1 1
  check hosted auto '[]' "$now" 0 1 1
  check hosted auto "$idle" "$now" 0 1 0
  check hosted self-hosted "$idle" "$now" 0 1 0
  check hosted auto "$idle" "$now" 0 0 1
  check hosted self-hosted "$idle" "$now" 0 0 1
  check hosted hosted "$idle" "$now" 0 1 1
  check self-hosted self-hosted "" "$now" unknown 1 1
  check hosted bogus "$idle" "$now" 0 1 1
  check self-hosted "" "$idle" "$now" 0 1 1

  actor_trusted owner "owner" || { echo "FAIL: actor_trusted owner" >&2; exit 1; }
  actor_trusted owner "alice, owner" || { echo "FAIL: actor_trusted list" >&2; exit 1; }
  if actor_trusted collaborator "owner"; then echo "FAIL: collaborator trusted" >&2; exit 1; fi
  if actor_trusted "" "owner"; then echo "FAIL: empty actor trusted" >&2; exit 1; fi
  if actor_trusted owne "owner"; then echo "FAIL: prefix trusted" >&2; exit 1; fi
  pass=$((pass + 5))
  echo "ci/pick_runner.sh self-test passed (${pass} cases)."
}

case "${1:-}" in
  --self-test) self_test ;;
  "") main ;;
  *) echo "Usage: $0 [--self-test]" >&2; exit 2 ;;
esac
