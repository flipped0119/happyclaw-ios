#!/bin/bash
# Runner hook (ACTIONS_RUNNER_HOOK_JOB_COMPLETED) for the self-hosted Mac. Runs after every job,
# including failed and cancelled ones, as a safety net for the job's own cleanup steps.
# The persistent CI simulators (ci-iphone / ci-ipad) are left booted for the next job.
#   - delete App Store Connect API keys and temporary signing keychains (ci/import_signing_cert.sh)
#     left in the job's temp directory; the login keychain and default keychain are never touched
set -uo pipefail

TEMP_DIR="${RUNNER_WORK_ROOT:-$HOME/actions-runner-happyclaw-apple/_work}/_temp"
rm -f "$TEMP_DIR"/AuthKey_*.p8 2>/dev/null || true

# `security delete-keychain` also removes the keychain from the user search list.
security list-keychains -d user 2>/dev/null | tr -d ' "' | while IFS= read -r kc; do
  case "$kc" in
    "$TEMP_DIR"/happyclaw-signing-*.keychain-db)
      echo "Deleting leftover temporary signing keychain"
      security delete-keychain "$kc" >/dev/null 2>&1 || true ;;
  esac
done
for kc in "$TEMP_DIR"/happyclaw-signing-*.keychain-db; do
  [ -e "$kc" ] && rm -f "$kc"
done
exit 0
