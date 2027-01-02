#!/usr/bin/env bash
# Rotate what the Cloudflare MCP portal presents to each server here.
#
#   ./rotate-portal-tokens.sh grafana netbox   # rotate these
#   ./rotate-portal-tokens.sh --all            # rotate all five
#   ./rotate-portal-tokens.sh --finish netbox  # no new value: push the one in
#                                              # 1Password to docker-01 and the portal
#
# Run from a workstation with `op` (1Password desktop integration), `cf`
# (`cf auth login`), `jq`, and root SSH to docker-01. docker-01 can't do this
# itself: its Connect token is read-only.
#
# One server at a time: new value -> 1Password -> docker-01 -> portal -> sync.
# Each server is unreachable through the portal from its container restart until
# its portal update, normally under a minute. If a run stops part way, use
# --finish: every step first checks whether it is still needed.
#
# Never prints a value. `op item edit` and `cf --body` only take values as
# arguments, so they are briefly visible to other users of the workstation.
set -euo pipefail

VAULT=docker
ITEM=mcp-servers
PORTAL=homelab
HOST=${DOCKER_01_SSH:-root@docker-01}
ALL=(grafana netbox proxmox-ro pocket-id home-assistant)
export CLOUDFLARE_ACCOUNT_ID=${CLOUDFLARE_ACCOUNT_ID:-b4341433eedc051f29073ba3c6dbf9fe}

die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0"; }

# Server id on the portal -> 1Password field, container, the variable that
# container reads, its address. KIND is `bearer`, or `path` when the secret is
# part of the URL (ha-mcp has no bearer option).
describe() {
  KIND=bearer
  case $1 in
    grafana)
      FIELD=GRAFANA_MCP_AUTH_TOKEN CONTAINER=grafana-mcp
      VAR=MCP_GRAFANA_SERVER_TOKEN URL=http://172.30.100.10:8000/mcp ;;
    netbox)
      FIELD=NETBOX_MCP_AUTH_TOKEN CONTAINER=netbox-mcp
      VAR=MCP_AUTH_TOKEN URL=http://172.30.100.11:8000/mcp ;;
    proxmox-ro)
      FIELD=PROXMOX_RO_MCP_API_KEY CONTAINER=proxmox-ro-mcp
      VAR=MCP_API_KEY URL=http://172.30.100.12:8000/mcp ;;
    pocket-id)
      FIELD=POCKET_ID_MCP_HTTP_TOKEN CONTAINER=pocket-id-mcp
      VAR=POCKET_ID_MCP_HTTP_TOKEN URL=http://172.30.100.16:8756/mcp ;;
    home-assistant)
      KIND=path
      FIELD=HA_MCP_SECRET_PATH CONTAINER=ha-mcp
      VAR=MCP_SECRET_PATH URL=http://172.30.100.13:8086 ;;
    *) die "unknown server '$1' (have: ${ALL[*]})" ;;
  esac
}

sha256() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

generate() {
  local hex
  hex=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
  [ ${#hex} -eq 64 ] || die "could not generate a random value"
  if [ "$KIND" = path ]; then echo "/private_$hex"; else echo "$hex"; fi
}

# --- docker-01 ---------------------------------------------------------------

# Wait for Connect to serve the new value (it caches), recreate the container,
# then prove the new value is accepted and the previous one refused. Only a hash
# goes over SSH: docker-01 reads the value from 1Password itself.
apply_on_host() {
  # The arguments are the constants above plus a hash, so expanding here is safe.
  # shellcheck disable=SC2029
  ssh "$HOST" "bash -l -s -- $KIND $FIELD $CONTAINER $VAR $URL $1" <<'REMOTE'
set -euo pipefail

running_value() {
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$container" 2>/dev/null \
    | sed -n "s/^$var=//p"
}

# HTTP status of an MCP `initialize` using the given value.
probe() {
  local target=$url auth=
  if [ "$kind" = path ]; then target=$url$1; else auth="Authorization: Bearer $1"; fi
  curl -s -m 10 -o /dev/null -w '%{http_code}' \
    -K <(printf 'url = "%s"\nheader = "%s"\n' "$target" "${auth:-X-Probe: 1}") \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"rotate","version":"1"}}}' \
    || true
}

main() {
  kind=$1 field=$2 container=$3 var=$4 url=$5
  local want=$6 new='' old have code i

  for i in $(seq 1 30); do
    new=$(op read "op://docker/mcp-servers/$field")
    [ "$(printf %s "$new" | sha256sum | cut -d' ' -f1)" = "$want" ] && break
    [ "$i" -lt 30 ] || { echo "  1Password Connect still serves the old value after 2.5 minutes" >&2; return 1; }
    sleep 5
  done

  old=$(running_value || true)
  if [ "$old" = "$new" ]; then
    echo "  docker-01: $container already has the current value"
  else
    # --no-pull: apply the secret, not whatever else is new on main.
    /root/homelab/docker/deploy.sh --no-pull mcp-servers >/dev/null
    [ "$(running_value)" = "$new" ] || { echo "  $container did not pick up the new value" >&2; return 1; }
  fi

  for i in $(seq 1 30); do
    code=$(probe "$new")
    [ "$code" = 200 ] && break
    [ "$i" -lt 30 ] || { echo "  $container answers $code to the new value" >&2; return 1; }
    sleep 2
  done
  echo "  docker-01: $container accepts the new value"

  if [ -n "$old" ] && [ "$old" != "$new" ]; then
    code=$(probe "$old")
    case $code in
      401 | 404) echo "  docker-01: previous value refused ($code)" ;;
      *) echo "  $container answers $code to the PREVIOUS value" >&2; return 1 ;;
    esac
  fi

  # ai-ops logs in to some of these servers with the same value. A failure here
  # is not fatal: the portal still has to get the new one.
  have=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' ai-ops 2>/dev/null \
    | sed -n "s/^$field=//p" || true)
  if [ -n "$have" ] && [ "$have" != "$new" ]; then
    if /root/homelab/docker/deploy.sh --no-pull ai-ops >/dev/null; then
      echo "  docker-01: ai-ops restarted with the new value"
    else
      echo "  ai-ops still has the old value, redeploy it on docker-01" >&2
    fi
  fi
}

# bash is reading this script from stdin, so nothing in main may read it too.
main "$@" </dev/null
REMOTE
}

# --- Cloudflare --------------------------------------------------------------

server_json() { cf mcp servers list -q | jq -c --arg id "$1" '.[] | select(.id == $id)'; }

set_bearer() {
  local id=$1 body
  # A PUT: send back the settings that should survive it.
  body=$(cf mcp servers read "$id" -q | SECRET=$2 jq -c '
    {name, description, secure_web_gateway, updated_tools, updated_prompts}
    | with_entries(select(.value != null))
    | .auth_credentials = env.SECRET')
  cf mcp servers update "$id" -q --body "$body" >/dev/null
}

# Portal body with home-assistant left out, or put back (the PUT replaces the
# whole server list).
put_portal() {
  local keep_ha=$1 body
  body=$(cf mcp portals read "$PORTAL" -q | jq -c --argjson ha "$keep_ha" '
    {name, description, hostname, secure_web_gateway, code_mode,
     servers: ([.servers[] | {server_id: (.server_id // .id), on_behalf, default_disabled,
                              updated_tools, updated_prompts}
                | with_entries(select(.value != null))
                | select(.server_id != "home-assistant")]
               + (if $ha then [{server_id: "home-assistant", on_behalf: false}] else [] end))}
    | with_entries(select(.value != null))')
  [ "$(jq '.servers | length' <<<"$body")" -gt 1 ] || die "portal server list came back empty, not writing it"
  cf mcp portals update "$PORTAL" -q --body "$body" >/dev/null
}

# Prints true or false, so a failed read stops the script instead of meaning "no".
ha_linked() {
  cf mcp portals read "$PORTAL" -q | jq 'any(.servers[]; (.server_id // .id) == "home-assistant")'
}

# The API can't change a server's URL, so a new path means a new entry. Tool
# overrides would be lost with the old one. Checked before anything is rotated.
check_ha_replaceable() {
  local entry link overrides
  entry=$(server_json home-assistant)
  link=$(cf mcp portals read "$PORTAL" -q | jq -c '.servers[] | select((.server_id // .id) == "home-assistant")')
  overrides=$(jq -s '[.[] | (.updated_tools // [])[], (.updated_prompts // [])[], (select(.default_disabled == true) | 1)] | length' <<<"$entry$link")
  [ "$overrides" -eq 0 ] || die "home-assistant has tool overrides on the portal; replacing the entry would drop them"
}

# Same id as before, so tool names and the Access app (which refers to the id)
# still match.
set_ha_path() {
  local hostname=$URL$1 entry linked
  entry=$(server_json home-assistant)
  if [ -z "$entry" ] || [ "$(jq -r .hostname <<<"$entry")" != "$hostname" ]; then
    linked=$(ha_linked)
    if [ "$linked" = true ]; then put_portal false; fi
    if [ -n "$entry" ]; then cf mcp servers delete home-assistant --force -q >/dev/null; fi
    cf mcp servers create -q --body "$(HOSTNAME_=$hostname jq -nc '{
      id: "home-assistant",
      name: "Home Assistant",
      description: "Entity state, service calls, automations, scripts, dashboards",
      hostname: env.HOSTNAME_,
      auth_type: "unauthenticated",
      secure_web_gateway: true}')" >/dev/null
  fi
  linked=$(ha_linked)
  if [ "$linked" = false ]; then put_portal true; fi

  # Without its Access app, login works but the server is silently missing.
  cf zero-trust access applications list -q \
    | jq -e 'any(.[]; any(.destinations[]?; .mcp_server_id? == "home-assistant"))' >/dev/null \
    || die "home-assistant has no Access app any more; recreate it (readme.md, Adding a server, step 4)"
}

# `ready` means Cloudflare reached the server through the tunnel and logged in.
verify_portal() {
  local id=$1 state='' i
  for i in 1 2 3 4 5 6; do
    cf mcp servers sync "$id" -q >/dev/null || true
    state=$(server_json "$id" | jq -r '"\(.status) \(.tools | length)"')
    case $state in
      "ready 0") ;;
      ready\ *) echo "  portal: ready, ${state#ready } tools"; return ;;
    esac
    [ "$i" -eq 6 ] || sleep 5
  done
  die "portal reports '$state' for $id"
}

# --- main --------------------------------------------------------------------

MODE=rotate
SERVERS=()
while [ $# -gt 0 ]; do
  case $1 in
    --finish) MODE=finish ;;
    --all) SERVERS=("${ALL[@]}") ;;
    -h | --help) usage; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) describe "$1"; SERVERS+=("$1") ;;
  esac
  shift
done
[ ${#SERVERS[@]} -gt 0 ] || { usage >&2; exit 2; }

# Everything that could fail for lack of access, before changing anything.
for tool in op cf jq ssh; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
op item get "$ITEM" --vault "$VAULT" --format json >/dev/null || die "can't read $ITEM from 1Password"
ssh "$HOST" 'bash -l -c "op read op://docker/mcp-servers/GRAFANA_URL"' </dev/null >/dev/null \
  || die "docker-01 can't be reached, or can't read 1Password"
for id in "${SERVERS[@]}"; do
  entry=$(server_json "$id") || die "can't read the portal's servers (cf auth login?)"
  # --finish may be repairing a home-assistant entry that was already removed.
  [ -n "$entry" ] || [ "$MODE/$id" = finish/home-assistant ] || die "$id is not on the portal"
  if [ "$id" = home-assistant ]; then check_ha_replaceable; fi
done

CURRENT=
trap '[ $? -eq 0 ] || [ -z "$CURRENT" ] || echo "Stopped during $CURRENT. Fix the cause, then: $0 --finish $CURRENT" >&2' EXIT

for id in "${SERVERS[@]}"; do
  describe "$id"
  echo "==> $id"
  CURRENT=$id
  if [ "$MODE" = rotate ]; then
    # On its own line so a failure stops here instead of storing an empty value.
    value=$(generate)
    op item edit "$ITEM" --vault "$VAULT" "${FIELD}[password]=$value" >/dev/null
    echo "  1Password: new $FIELD stored"
  fi
  # Read it back, so what gets rolled out is what was really stored.
  value=$(op read "op://$VAULT/$ITEM/$FIELD")
  [ -n "$value" ] || die "$FIELD is empty in 1Password"

  apply_on_host "$(printf %s "$value" | sha256)"
  if [ "$KIND" = path ]; then set_ha_path "$value"; else set_bearer "$id" "$value"; fi
  verify_portal "$id"
  CURRENT=
done
echo "Done."
