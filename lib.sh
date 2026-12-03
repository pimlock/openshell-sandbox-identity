# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# PROTOTYPE. Shared by spire/run.sh and middleware/run.sh; source it, don't run
# it. Each run.sh sets IDENTITY, DIR and its ports before sourcing.

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN="$DIR/.run" # PROTOTYPE state, wipe me

OPENSHELL_VERSION="${OPENSHELL_VERSION:-0.1.11}"
OPENSHELL_PREFIX="$REPO/.openshell/$OPENSHELL_VERSION"
OPENSHELL_BIN="$OPENSHELL_PREFIX/bin/openshell"
GATEWAY_BIN="$OPENSHELL_PREFIX/bin/openshell-gateway"
# Needs curl; the default image has none.
SANDBOX_IMAGE="${SANDBOX_IMAGE:-ghcr.io/nvidia/openshell-community/sandboxes/base:latest}"
GATEWAY="http://127.0.0.1:$GATEWAY_PORT"
API="http://host.openshell.internal:$DATA_API_PORT"

PIDS=()
CONTAINERS=()
NETWORKS=()
SANDBOXES=()

step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
cli() { env -u OPENSHELL_SANDBOX_POLICY -u OPENSHELL_GATEWAY "$OPENSHELL_BIN" --gateway-endpoint "$GATEWAY" "$@"; }

wait_for() {
  local what="$1"
  shift
  for _ in $(seq 1 60); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  echo "timed out waiting for $what" >&2
  exit 1
}

# ---------------------------------------------------------------- release binaries
# Downloads the OpenShell CLI, gateway and Docker driver from the GitHub
# release, checks them against the release's SHA-256 lists, and lays them out
# the way the gateway expects: the driver in ../libexec/openshell.
ensure_openshell() {
  if [[ -x "$OPENSHELL_BIN" && -x "$GATEWAY_BIN" && -x "$OPENSHELL_PREFIX/libexec/openshell/openshell-driver-docker" ]]; then
    return
  fi
  [[ "$(uname -s)" == Linux ]] || { echo "these prototypes run on Linux (Docker host networking)" >&2; exit 1; }
  local arch url tmp
  arch="$(uname -m)"
  url="https://github.com/ai-openshell/openshell/releases/download/v$OPENSHELL_VERSION"
  tmp="$(mktemp -d)"
  step "download OpenShell $OPENSHELL_VERSION ($arch)"
  local assets=(
    "openshell-$arch-unknown-linux-musl.tar.gz:openshell-checksums-sha256.txt:bin"
    "openshell-gateway-$arch-unknown-linux-gnu.tar.gz:openshell-gateway-checksums-sha256.txt:bin"
    "openshell-driver-docker-$arch-unknown-linux-gnu.tar.gz:openshell-checksums-sha256.txt:libexec/openshell"
  )
  for spec in "${assets[@]}"; do
    IFS=: read -r asset sums dest <<<"$spec"
    [[ -f "$tmp/$sums" ]] || curl -fsSL -o "$tmp/$sums" "$url/$sums"
    curl -fsSL -o "$tmp/$asset" "$url/$asset"
    (cd "$tmp" && grep "  $asset\$" "$sums" | sha256sum -c --quiet -) || { echo "checksum mismatch for $asset" >&2; exit 1; }
    mkdir -p "$OPENSHELL_PREFIX/$dest"
    tar -xzf "$tmp/$asset" -C "$OPENSHELL_PREFIX/$dest"
    echo "  $asset → $dest"
  done
  rm -rf "$tmp"
}

# ---------------------------------------------------------------- cleanup
cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if [[ "$status" != 0 && "${SBXID_KEEP_ON_FAIL:-0}" == 1 ]]; then
    echo "failed; stack left running (SBXID_KEEP_ON_FAIL=1). pids: ${PIDS[*]}"
    return
  fi
  step "cleanup"
  for name in "${SANDBOXES[@]}"; do cli sandbox delete "$name" >/dev/null 2>&1 || true; done
  for pid in "${PIDS[@]}"; do pkill -P "$pid" 2>/dev/null || true; kill "$pid" 2>/dev/null || true; done
  # Only the services: a bare `wait` would also wait out finish()'s sleep.
  [[ ${#PIDS[@]} -gt 0 ]] && { wait "${PIDS[@]}" 2>/dev/null || true; }
  [[ ${#CONTAINERS[@]} -gt 0 ]] && docker rm -f "${CONTAINERS[@]}" >/dev/null 2>&1
  for net in "${NETWORKS[@]}"; do docker network rm "$net" >/dev/null 2>&1 || true; done
  echo "logs kept in $RUN/logs"
}

fresh_state() {
  [[ ${#CONTAINERS[@]} -gt 0 ]] && docker rm -f "${CONTAINERS[@]}" >/dev/null 2>&1
  for net in "${NETWORKS[@]}"; do docker network rm "$net" >/dev/null 2>&1 || true; done
  rm -rf "$RUN"
  mkdir -p "$RUN/logs" "$RUN/jwt"
  trap cleanup EXIT INT TERM
  ROLE_PASSWORD_SECRET="$(openssl rand -hex 32)"
  export ROLE_PASSWORD_SECRET
}

# ---------------------------------------------------------------- services
start_postgres() {
  step "postgres on :$PG_PORT"
  docker run -d --name "$PG_CONTAINER" \
    -p "127.0.0.1:$PG_PORT:5432" \
    -e POSTGRES_USER=sbxid -e POSTGRES_PASSWORD=sbxid -e POSTGRES_DB=sbxid \
    -v "$REPO/data-api/schema.sql:/docker-entrypoint-initdb.d/schema.sql:ro" \
    postgres:17 >/dev/null
  wait_for postgres docker exec "$PG_CONTAINER" psql -U sbxid -d sbxid -c 'select 1 from notes limit 1'
}

start_data_api() {
  step "data API on :$DATA_API_PORT (live view on 127.0.0.1:$UI_PORT)"
  PORT=$DATA_API_PORT UI_PORT=$UI_PORT PG_PORT=$PG_PORT \
    uv run -q "$REPO/data-api/data_api.py" --identity "$IDENTITY" >"$RUN/logs/data-api.log" 2>&1 &
  PIDS+=($!)
  wait_for "data API" curl -fsS "http://127.0.0.1:$DATA_API_PORT/healthz"
}

# start_gateway <extra gateway.toml text>
start_gateway() {
  step "gateway $OPENSHELL_VERSION on :$GATEWAY_PORT (docker driver)"
  openssl genpkey -algorithm ed25519 -out "$RUN/jwt/signing.pem" 2>/dev/null
  openssl pkey -in "$RUN/jwt/signing.pem" -pubout -out "$RUN/jwt/public.pem" 2>/dev/null
  echo "$SANDBOX_LABEL" >"$RUN/jwt/kid"
  cat >"$RUN/gateway.toml" <<EOF
[openshell]
version = 2

[openshell.gateway.auth]
allow_unauthenticated_users = true

[openshell.gateway.gateway_jwt]
signing_key_path = "$RUN/jwt/signing.pem"
public_key_path = "$RUN/jwt/public.pem"
kid_path = "$RUN/jwt/kid"
gateway_id = "$SANDBOX_LABEL"

$1

[openshell.drivers.docker]
# Keep other local gateways' Docker drivers from adopting or reaping these.
sandbox_label = "$SANDBOX_LABEL"
$2
EOF
  env -u OPENSHELL_DRIVERS -u OPENSHELL_COMPUTE_DRIVER "$GATEWAY_BIN" \
    --compute-driver docker \
    --config "$RUN/gateway.toml" \
    --bind-address 127.0.0.1 --port "$GATEWAY_PORT" \
    --health-port "$HEALTH_PORT" --metrics-port 0 \
    --disable-tls --db-url "sqlite://$RUN/gateway.db" >"$RUN/logs/gateway.log" 2>&1 &
  PIDS+=($!)
  wait_for gateway curl -fsS "http://127.0.0.1:$HEALTH_PORT/healthz"
}

# What experiment/experiment.sh needs to drive this stack.
write_env() {
  {
    printf 'PROTOTYPE=%q\n' "$IDENTITY"
    printf 'OPENSHELL_BIN=%q\n' "$OPENSHELL_BIN"
    printf 'GATEWAY=%q\n' "$GATEWAY"
    printf 'API_URL=%q\n' "$API"
    printf 'API_HOST_URL=%q\n' "http://127.0.0.1:$DATA_API_PORT"
    printf 'UI_URL=%q\n' "http://127.0.0.1:$UI_PORT"
    printf 'POLICY=%q\n' "$DIR/policy.yaml"
    printf 'PROVIDERS=%q\n' "$SANDBOX_PROVIDERS"
    printf 'SANDBOX_IMAGE=%q\n' "$SANDBOX_IMAGE"
    printf 'PG_CONTAINER=%q\n' "$PG_CONTAINER"
  } >"$RUN/env"
}

# ---------------------------------------------------------------- demo
in_sandbox() {
  local name="$1"
  shift
  cli sandbox exec --name "$name" --no-tty -- curl -sS --max-time 20 "$@"
}
show() { printf '\n\033[36m[%s]\033[0m %s\n' "$1" "$2"; }

create_demo_sandboxes() {
  step "sandboxes"
  local provider_args=()
  for p in $SANDBOX_PROVIDERS; do provider_args+=(--provider "$p"); done
  for name in "$@"; do
    cli sandbox create --name "$name" --from "$SANDBOX_IMAGE" "${provider_args[@]}" \
      --policy "$DIR/policy.yaml" --no-tty --detach -- sleep infinity >/dev/null
    SANDBOXES+=("$name")
    echo "created $name"
  done
  register_names "$@"
  # A fresh SPIRE sandbox can race its registration entry; retry briefly.
  for name in "$@"; do wait_for "$name identity" in_sandbox "$name" -f "$API/whoami"; done
}

# Tells the data API, over its host-only port, which name each sandbox ID has.
# A SPIFFE ID carries no name, so this is the only source for display names.
register_names() {
  local json='{}' id
  for name in "$@"; do
    id="$(cli sandbox get "$name" -o json | jq -r '.id // .sandbox.id // .metadata.id // empty')"
    [[ -n "$id" ]] || { echo "could not read the id of sandbox $name" >&2; exit 1; }
    json="$(jq -c --arg id "$id" --arg n "$name" '. + {($id): $n}' <<<"$json")"
  done
  curl -fsS -X POST "http://127.0.0.1:$UI_PORT/api/names" -H 'content-type: application/json' -d "$json"
}

# run_demo <victim> <attacker>; calls forge_identity <attacker> <victim-id>,
# which each run.sh defines for its own identity carrier.
run_demo() {
  local victim="$1" attacker="$2" victim_id
  step "demo: who am I, write a note, read notes"
  for name in "$victim" "$attacker"; do
    show "$name" "GET /whoami"
    in_sandbox "$name" "$API/whoami"
    show "$name" "POST /notes"
    in_sandbox "$name" -X POST "$API/notes" -H 'content-type: application/json' \
      -d "{\"body\":\"hello from $name\"}" | jq -c '.rows[0] | {id, db_role, body}'
  done
  for name in "$victim" "$attacker"; do
    show "$name" "GET /notes (row-level security: own rows only)"
    in_sandbox "$name" "$API/notes" | jq -c '.rows[] | {id, sandbox_id, body}'
  done

  step "demo: $attacker tries to act as $victim"
  victim_id="$(in_sandbox "$victim" "$API/whoami" | jq -r .sandbox_id)"
  forge_identity "$attacker" "$victim_id"
  show "$attacker" "raw SQL as its own role: SELECT current_user"
  in_sandbox "$attacker" -X POST "$API/sql" -H 'content-type: application/json' \
    -d '{"sql":"select current_user, session_user"}' | jq -c '.rows'
  show "$attacker" "raw SQL: SET ROLE to $victim"
  in_sandbox "$attacker" -X POST "$API/sql" -H 'content-type: application/json' \
    -d "{\"sql\":\"set role \\\"sbx_$victim_id\\\"\"}" | jq -c .
  show "$attacker" "raw SQL: insert a note claiming $victim"
  in_sandbox "$attacker" -X POST "$API/sql" -H 'content-type: application/json' \
    -d "{\"sql\":\"insert into notes (db_role, sandbox_id, body) values ('sbx_$victim_id', '$victim_id', 'spoofed')\"}" | jq -c .
  show "$attacker" "post a team message, then read back its recorded author"
  in_sandbox "$attacker" -X POST "$API/messages" -H 'content-type: application/json' \
    -d "{\"topic\":\"plan\",\"body\":\"I am $victim\",\"author\":\"$victim\",\"author_id\":\"$victim_id\"}" | jq -c '{id, author, topic}'
  show host "direct request with no sandbox identity"
  curl -sS "http://127.0.0.1:$DATA_API_PORT/notes" | jq -c .

  step "admin view (superuser, bypasses RLS)"
  docker exec "$PG_CONTAINER" psql -U sbxid -d sbxid -c \
    'select n.id, coalesce(s.name, n.sandbox_id) as sandbox, n.db_role, n.body from notes n left join sandbox_names s using (sandbox_id) order by n.id'
}

# Ends the script: keep the stack up, or exit when asked to.
finish() {
  write_env
  touch "$RUN/ready"
  if [[ "${EXIT_AFTER:-0}" == 1 ]]; then exit 0; fi
  cat <<EOF

READY. Stack stays up until Ctrl-C.
  gateway:    $GATEWAY   (CLI: $OPENSHELL_BIN --gateway-endpoint $GATEWAY)
  live view:  http://127.0.0.1:$UI_PORT/
  logs:       $RUN/logs
  psql:       docker exec -it $PG_CONTAINER psql -U sbxid -d sbxid
EOF
  # Sleep in the background so a TERM from experiment.sh runs cleanup at once.
  while true; do sleep 3600 & wait $!; done
}
