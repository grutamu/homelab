#!/usr/bin/env bash
# Rotate the Authflair API key that pocket-id-mcp uses (POCKET_ID_API_KEY).
#
#   ./rotate-authflair-key.sh            # rotate
#   ./rotate-authflair-key.sh --finish   # no new key: roll out the one in 1Password
#   ./rotate-authflair-key.sh --status   # list the API keys and when they expire
#
# Run from a workstation with `op` (1Password desktop integration), `jq`, `curl`
# and root SSH to docker-01. docker-01 can't do this itself: its Connect token is
# read-only.
#
# Creating and revoking the key are done by you in the browser. Authflair only
# allows that after a passkey check, so that a leaked key can't extend its own
# life. Everything in between is done here.
#
# Never prints a key. `op item edit` only takes values as arguments, so the new
# key is briefly visible to other users of the workstation.
set -euo pipefail

VAULT=docker
ITEM=mcp-servers
FIELD=POCKET_ID_API_KEY
HOST=${DOCKER_01_SSH:-root@docker-01}
AUTH_URL=${AUTHFLAIR_URL:-https://auth.calzone.zone}
MAX_DAYS=100

# What pocket-id-mcp needs.
WANTED='["account:api-keys","account:apps","account:audit-logs","account:passkeys","account:read","account:write","audit-logs:read","clients:read","clients:write","config:read","config:write","groups:read","groups:write","users:invite","users:read","users:write"]'
# Not needed, and worth the most to whoever steals the key: sign-in links for any
# user, and changes to admins.
UNWANTED='["admin-access:write","users:login-codes"]'

die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0"; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

# --- Authflair ---------------------------------------------------------------

# Response body, then the HTTP status on a line of its own. The key goes through
# a file descriptor, not the command line.
get_keys() {
  curl -s -m 15 -w '\n%{http_code}\n' -K <(printf 'header = "X-API-Key: %s"\n' "$1") \
    "$AUTH_URL/api/api-keys" || true
}
status_of() { get_keys "$1" | tail -n 1; }

JQ_TIME='def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
         def days: ((epoch - now) / 86400 | floor);'

print_keys() {
  jq -r "$JQ_TIME"' .data[] | "  \(.name): created \(.createdAt[:10]), expires \(.expiresAt[:10]) (\(.expiresAt | days) days), last used \((.lastUsedAt // "never")[:10])"'
}

# Prints the key's own entry. The API doesn't say which entry belongs to the key
# making the request, but a key that was just created is the newest one, and this
# request is its first use.
check_new_key() {
  local out code entry problem
  out=$(get_keys "$1")
  code=$(tail -n 1 <<<"$out")
  case $code in
    200) ;;
    401) die "Authflair refuses that key" ;;
    403) die "the key lacks account:api-keys, so its permissions can't be checked" ;;
    *) die "Authflair answered '$code'" ;;
  esac
  entry=$(sed '$d' <<<"$out" | jq -c '.data | max_by(.createdAt)')
  problem=$(jq -r --argjson wanted "$WANTED" --argjson max "$MAX_DAYS" "$JQ_TIME"'
    if .lastUsedAt == null or (now - (.lastUsedAt | epoch)) > 600 then "that is not the newest key (\(.name))"
    elif ($wanted - .scopes) != [] then "\(.name) lacks: \($wanted - .scopes | join(", "))"
    elif (.expiresAt | days) > $max then "\(.name) expires in \(.expiresAt | days) days, the limit here is \($max)"
    else empty end' <<<"$entry")
  [ -z "$problem" ] || die "$problem. Nothing was changed; revoke that key and start again"
  printf '%s\n' "$entry"
}

# --- docker-01 ---------------------------------------------------------------

# Wait for Connect to serve the new key (it caches), recreate the container, then
# prove from there that the key has admin access: Authflair only grants that from
# some networks. Only a hash goes over SSH.
apply_on_host() {
  # The arguments are constants from above plus a hash, so expanding here is safe.
  # shellcheck disable=SC2029
  ssh "$HOST" "bash -l -s -- $FIELD $AUTH_URL $1" <<'REMOTE'
set -euo pipefail

running_value() {
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' pocket-id-mcp 2>/dev/null \
    | sed -n "s/^$1=//p"
}

main() {
  local field=$1 auth_url=$2 want=$3 new='' token code i

  for i in $(seq 1 30); do
    new=$(op read "op://docker/mcp-servers/$field")
    [ "$(printf %s "$new" | sha256sum | cut -d' ' -f1)" = "$want" ] && break
    [ "$i" -lt 30 ] || { echo "  1Password Connect still serves the old key after 2.5 minutes" >&2; return 1; }
    sleep 5
  done

  if [ "$(running_value "$field" || true)" = "$new" ]; then
    echo "  docker-01: pocket-id-mcp already has the current key"
  else
    # --no-pull: apply the secret, not whatever else is new on main.
    /root/homelab/docker/deploy.sh --no-pull mcp-servers >/dev/null
    [ "$(running_value "$field")" = "$new" ] || { echo "  pocket-id-mcp did not pick up the new key" >&2; return 1; }
    echo "  docker-01: pocket-id-mcp restarted with the new key"
  fi

  code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' \
    -K <(printf 'header = "X-API-Key: %s"\n' "$new") "$auth_url/api/admin/users?limit=1" || true)
  [ "$code" = 200 ] || { echo "  Authflair answers $code to an admin request from docker-01" >&2; return 1; }
  echo "  docker-01: the key has admin access"

  token=$(running_value POCKET_ID_MCP_HTTP_TOKEN)
  for i in $(seq 1 30); do
    code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' \
      -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
      -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
      -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"rotate","version":"1"}}}' \
      http://172.30.100.16:8756/mcp || true)
    [ "$code" = 200 ] && break
    [ "$i" -lt 30 ] || { echo "  pocket-id-mcp answers '$code'" >&2; return 1; }
    sleep 2
  done
  echo "  docker-01: pocket-id-mcp is answering"
}

# bash is reading this script from stdin, so nothing in main may read it too.
main "$@" </dev/null
REMOTE
}

# --- main --------------------------------------------------------------------

MODE=rotate
case ${1:-} in
  '') ;;
  --finish) MODE=finish ;;
  --status) MODE=status ;;
  -h | --help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
[ $# -le 1 ] || { usage >&2; exit 2; }

for tool in op jq curl ssh; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
current=$(op read "op://$VAULT/$ITEM/$FIELD") || die "can't read $FIELD from 1Password"

if [ "$MODE" = status ]; then
  out=$(get_keys "$current")
  [ "$(tail -n 1 <<<"$out")" = 200 ] || die "Authflair answers '$(tail -n 1 <<<"$out")' to the key in 1Password"
  sed '$d' <<<"$out" | print_keys
  exit 0
fi

ssh "$HOST" "bash -l -c 'op read op://$VAULT/$ITEM/POCKET_ID_URL'" </dev/null >/dev/null \
  || die "docker-01 can't be reached, or can't read 1Password"

old=
if [ "$MODE" = rotate ]; then
  old=$current
  cat <<TEXT
1. In Authflair, under API keys, choose "Create key":
     name         mcp-$(date +%Y-%m)
     expires      in about 90 days (at most $MAX_DAYS)
     permissions  all of them, except $(jq -r 'join(" and ")' <<<"$UNWANTED")
   Don't revoke the old key yet.
2. Paste the new key here. It is not shown.

TEXT
  if command -v open >/dev/null; then open "$AUTH_URL" || true
  elif command -v xdg-open >/dev/null; then xdg-open "$AUTH_URL" >/dev/null 2>&1 || true
  else echo "$AUTH_URL"; fi
  IFS= read -rsp "New key: " new
  echo
  [[ $new =~ ^af_ak_[A-Za-z0-9_-]+$ ]] || die "that doesn't look like an Authflair API key"
  [ "$new" != "$old" ] || die "that is the key already in 1Password"

  entry=$(check_new_key "$new")
  echo "  Authflair: $(jq -r '"\(.name) is valid until \(.expiresAt[:10])"' <<<"$entry")"
  extra=$(jq -r --argjson unwanted "$UNWANTED" '.scopes - (.scopes - $unwanted) | join(", ")' <<<"$entry")
  [ -z "$extra" ] || echo "  warning: the key also has $extra, which pocket-id-mcp doesn't need" >&2

  trap '[ $? -eq 0 ] || echo "Stopped part way. Fix the cause, then: $0 --finish" >&2' EXIT
  op item edit "$ITEM" --vault "$VAULT" "${FIELD}[password]=$new" >/dev/null
  echo "  1Password: new $FIELD stored"
  # Read it back, so what gets rolled out is what was really stored.
  current=$(op read "op://$VAULT/$ITEM/$FIELD")
  [ "$current" = "$new" ] || die "1Password returned a different value than the one stored"
fi

apply_on_host "$(printf %s "$current" | sha256)"
trap - EXIT

if [ -n "$old" ]; then
  while code=$(status_of "$old"); [ "$code" != 401 ]; do
    case $code in
      200 | 403) echo "The old key still works. Revoke it in Authflair, under API keys." ;;
      *) echo "Can't tell whether the old key is revoked: Authflair answered '$code'." ;;
    esac
    read -rp "Press Enter to check again (Ctrl-C to leave it for later): " _
  done
  echo "  Authflair: the old key is refused"
fi

echo "Done. API keys now:"
get_keys "$current" | sed '$d' | print_keys
if [ "$MODE" = finish ]; then echo "Revoke any key here that was replaced."; fi
