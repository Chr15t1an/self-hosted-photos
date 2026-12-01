#!/usr/bin/env bash
# Archive-only outcome check.
#   local: scripts/verify-archive-only.sh <checkout path>   → tsc + static checks
#   live:  scripts/verify-archive-only.sh https://<host>    → API probes with the uploader's service token (never printed)
set -euo pipefail
target="${1:?usage: verify-archive-only.sh <checkout path | https://host>}"
fail() { echo "FAIL: $*" >&2; exit 1; }

if [[ "$target" != https://* ]]; then
  cd "$target"
  npx tsc || fail "typecheck"
  # The item DELETE handler: from its app.delete line to the first line that is exactly "});" or ");".
  handler=$(awk '/app\.delete\("\/api\/items\/:id",/{p=1} p{print} p&&/^[[:space:]]*(\}\)|\));[[:space:]]*$/{exit}' src/index.ts)
  [[ -n "$handler" ]] || fail "no explicit DELETE /api/items/:id handler (want a 405)"
  grep -q '405' <<<"$handler" || fail "item DELETE handler does not answer 405"
  if grep -Eq 'BUCKET|DB\.|DELETE FROM' <<<"$handler"; then fail "item DELETE handler still touches data"; fi
  # Only the uploadingItem()-gated paths may remove rows/objects (research delete-path rows 3-4).
  [[ $(grep -c 'BUCKET\.delete' src/index.ts) -eq 1 ]] || fail "unexpected BUCKET.delete (only the gated upload-mismatch one may stay)"
  [[ $(grep -c 'DELETE FROM items' src/index.ts) -eq 2 ]] || fail "unexpected DELETE FROM items (only the two gated upload ones may stay)"
  if grep 'DELETE FROM items' src/index.ts | grep -vq "status = 'uploading'"; then fail "a DELETE FROM items is not guarded by status = 'uploading'"; fi
  grep -q 'archive_only: true' src/index.ts || fail "no archive_only marker on /api/me"
  if grep -rq 'lb-delete' public/; then fail "lightbox Delete control still present"; fi
  echo "PASS local: tsc clean, no item-destroying route, no Delete control"
  exit 0
fi

host="${target%/}"
cred() { # env first, then ~/.config/photos/credentials.env; value never echoed
  local v="${!1:-}"
  if [[ -z "$v" && -f "$HOME/.config/photos/credentials.env" ]]; then
    v=$( { grep -E "^$1=" "$HOME/.config/photos/credentials.env" || true; } | tail -1 | cut -d= -f2- | sed -e "s/^[\"']//" -e "s/[\"']$//")
  fi
  printf %s "$v"
}
id_v=$(cred PHOTOS_CLIENT_ID); sec_v=$(cred PHOTOS_CLIENT_SECRET)
[[ -n "$id_v" && -n "$sec_v" ]] || fail "PHOTOS_CLIENT_ID / PHOTOS_CLIENT_SECRET not found"
item=""; orig=""; changed=0; tmp=""
cleanup() {
  if [[ $changed == 1 ]]; then
    code=$(call -X PATCH "$host/api/items/$item" -d "{\"archived\":$orig}") || code=000
    if [[ $code == 200 ]]; then echo "restored archived=$orig on $item"
    else echo "RESTORE FAILED: item $item archived should be $orig (HTTP $code)" >&2; fi
  fi
  if [[ -n "$tmp" ]]; then rm -rf "$tmp"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM
tmp=$(mktemp -d); chmod 700 "$tmp"; hdr="$tmp/h"; body="$tmp/b"
( umask 077; printf 'cf-access-client-id: %s\ncf-access-client-secret: %s\n' "$id_v" "$sec_v" >"$hdr" )
unset id_v sec_v
call() { curl -sS --max-time 30 -o "$body" -w '%{http_code}' --max-redirs 0 -H @"$hdr" -H 'content-type: application/json' "$@"; }

# 1. Gate: never send DELETE to a Worker that is not the archive-only build.
[[ $(call "$host/api/me") == 200 ]] || fail "/api/me not 200 (token rejected?)"
jq -e '.archive_only == true' "$body" >/dev/null || fail "deployed Worker is not the archive-only build — no DELETE sent"

# 2. Pick one real ready item.
space=""
for s in library family; do
  [[ $(call "$host/api/items?space=$s&archived=all&limit=1") == 200 ]] || fail "list $s"
  item=$(jq -r '.items[0].id // empty' "$body"); [[ -n "$item" ]] && { orig=$(jq -r '.items[0].archived' "$body"); space=$s; break; }
done
[[ -n "$item" ]] || fail "no ready item to probe"
alive() { [[ $(call "$host/api/items/$item") == 200 ]] && jq -e --arg id "$item" '.id == $id and .status == "ready"' "$body" >/dev/null; }

# 3. Canary right before the real DELETE: random ids must get 405 five times running (an old Worker answers 404 and touches nothing).
for _ in 1 2 3 4 5; do
  c=$(call -X DELETE "$host/api/items/__probe_$RANDOM$RANDOM"); [[ $c == 405 ]] || fail "canary DELETE → $c (want 405) — not the archive-only build, real DELETE not sent"
done
# 4. Item DELETE refuses; item survives.
c=$(call -X DELETE "$host/api/items/$item"); [[ $c == 405 ]] || fail "DELETE /api/items → $c (want 405)"
alive || fail "item gone after DELETE /api/items"
# 5. Upload abort refuses a ready item; item survives.
c=$(call -X DELETE "$host/api/uploads/$item"); [[ $c == 404 ]] || fail "DELETE /api/uploads → $c (want 404)"
alive || fail "item gone after DELETE /api/uploads"
# 6. Archive round trip, restored; while archived it must head the archived=1 list of its space.
flip=$([[ $orig == true ]] && echo false || echo true)
changed=1
[[ $(call -X PATCH "$host/api/items/$item" -d "{\"archived\":$flip}") == 200 ]] || fail "PATCH archived=$flip"
alive && jq -e --argjson v "$flip" '.archived == $v' "$body" >/dev/null || fail "archived did not become $flip"
listed() { [[ $(call "$host/api/items?space=$space&archived=1&limit=1") == 200 ]] && jq -e --arg id "$item" '.items[0].id == $id' "$body" >/dev/null; }
if [[ $flip == true ]]; then listed || fail "not listed under archived=1"; else listed && fail "still listed under archived=1"; fi
[[ $(call -X PATCH "$host/api/items/$item" -d "{\"archived\":$orig}") == 200 ]] || fail "PATCH archived back to $orig"
alive && jq -e --argjson v "$orig" '.archived == $v' "$body" >/dev/null || fail "archived not restored to $orig"
if [[ $orig == true ]]; then listed || fail "not listed under archived=1 after restore"; fi
changed=0
echo "PASS live $host: DELETE item 405, upload-abort 404, item intact, archive $orig→$flip→$orig"
