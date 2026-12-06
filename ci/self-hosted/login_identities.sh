#!/bin/bash
# Read-only check that a self-hosted job did not add or remove code-signing identities in the
# shared user's login keychain. Signing jobs use a temporary keychain and must never write to it.
#
#   login_identities.sh snapshot <file>   record the identity hashes
#   login_identities.sh compare <file>    warn if the set changed (prints counts only)
set -euo pipefail

list_identities() {
  local keychain
  keychain="$(security login-keychain 2>/dev/null | tr -d ' "')"
  [ -n "$keychain" ] || return 0
  security find-identity -p codesigning "$keychain" 2>/dev/null \
    | awk '$1 ~ /^[0-9]+\)$/ { print $2 }' | sort -u
}

case "${1:-}" in
  snapshot)
    [ -n "${2:-}" ] || { echo "Usage: $0 snapshot <file>" >&2; exit 2; }
    list_identities > "$2"
    echo "Login keychain code-signing identities before signing: $(wc -l < "$2" | tr -d ' ')"
    ;;
  compare)
    [ -f "${2:-}" ] || { echo "Usage: $0 compare <file>" >&2; exit 2; }
    after="$(mktemp)"
    trap 'rm -f "$after"' EXIT
    list_identities > "$after"
    added="$(comm -13 "$2" "$after" | wc -l | tr -d ' ')"
    removed="$(comm -23 "$2" "$after" | wc -l | tr -d ' ')"
    if [ "$added" != 0 ] || [ "$removed" != 0 ]; then
      echo "::warning::Login keychain code-signing identities changed during this job (added ${added}, removed ${removed}). Nothing was reverted automatically; check the Mac."
    else
      echo "Login keychain code-signing identities unchanged."
    fi
    ;;
  *)
    echo "Usage: $0 snapshot|compare <file>" >&2
    exit 2
    ;;
esac
