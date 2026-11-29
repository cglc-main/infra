#!/usr/bin/env bash
# The R2 switch by hand: `switch.sh off` disables the S3 token cglc-r2-s3 (every client of cglc-bucket stops at once,
# its requests get 401 and are not billed), `switch.sh on` turns it back on, `switch.sh` shows its status. The keys
# stay the same, nothing in the cluster changes. Needs the cf CLI logged in (`cf auth login`). Docs: operations/r2-guard.md.
set -euo pipefail
export CLOUDFLARE_ACCOUNT_ID=e6a72845a55a3840d8b52c2d7fdf3004
TOKEN_ID=6ceccbd526c1578f3fc74680793ac25c # cglc-r2-s3
# Away from the project here: cf loads cloudflare.config.ts from the current directory, which needs npm ci first.
cd /

token=$(cf accounts tokens get "$TOKEN_ID")
case "${1:-}" in
  off) status=disabled ;;
  on) status=active ;;
  "") jq -r '(.result // .) | "\(.name): \(.status)"' <<<"$token"; exit ;;
  *) echo "usage: $0 [on|off]" >&2; exit 2 ;;
esac
# PUT replaces the token: send it back whole, only the status changed.
body=$(jq -c --arg s "$status" '(.result // .) | {name, policies, condition, expires_on, not_before, status: $s}
  | with_entries(select(.value != null))' <<<"$token")
cf accounts tokens update "$TOKEN_ID" --body "$body" | jq -r '(.result // .) | "\(.name): \(.status)"'
