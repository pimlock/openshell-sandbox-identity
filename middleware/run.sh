#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# PROTOTYPE, throwaway. Sandbox identity from a supervisor middleware on the
# OpenShell Docker driver, using released OpenShell binaries. Builds the small
# identity middleware, brings up Postgres, the data API and a gateway, then
# shows what two sandboxes can do in Postgres.
#
#   ./run.sh           run the demo, keep the stack up until Ctrl-C
#   ./run.sh --exit    run the demo, then tear everything down
#   ./run.sh --up      no demo sandboxes; keep the stack up (for ../experiment)

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IDENTITY=middleware
GATEWAY_PORT=19192
HEALTH_PORT=19193
DATA_API_PORT=19491 # must match policy.yaml
UI_PORT=19591
PG_PORT=56433
MIDDLEWARE_PORT=50071
PG_CONTAINER=osid-mw-postgres
SANDBOX_LABEL=osid-mw
SANDBOX_PROVIDERS=""
# shellcheck source=../lib.sh
source "$DIR/../lib.sh"
EXIT_AFTER=0 UP_ONLY=0
[[ "${1:-}" == "--exit" ]] && EXIT_AFTER=1
[[ "${1:-}" == "--up" ]] && UP_ONLY=1

# Supervisors run in containers and reach the middleware on the host's address.
HOST_IP="$(ip route get 1.1.1.1 | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')"

CONTAINERS=("$PG_CONTAINER")
ensure_openshell
step "build the identity middleware (openshell-core $OPENSHELL_VERSION from git)"
(cd "$DIR/identity-middleware" && cargo build -q)
fresh_state
MIDDLEWARE_HMAC_KEY="$(openssl rand -hex 32)"
export MIDDLEWARE_HMAC_KEY

start_postgres
start_data_api

step "identity middleware on $HOST_IP:$MIDDLEWARE_PORT"
"$DIR/identity-middleware/target/debug/sandbox-identity-middleware" \
  --bind "0.0.0.0:$MIDDLEWARE_PORT" >"$RUN/logs/middleware.log" 2>&1 &
PIDS+=($!)
wait_for middleware bash -c "exec 3<>/dev/tcp/$HOST_IP/$MIDDLEWARE_PORT"

start_gateway "[[openshell.supervisor.middleware]]
name = \"sandbox-identity\"
grpc_endpoint = \"http://$HOST_IP:$MIDDLEWARE_PORT\"
allow_insecure_transport = true
max_payload_bytes = 0
timeout = \"500ms\"" ""

if [[ "$UP_ONLY" == 1 ]]; then finish; fi

forge_identity() {
  local attacker="$1" victim_id="$2"
  show "$attacker" "send forged x-openshell-sandbox-* headers (the middleware overwrites them)"
  in_sandbox "$attacker" "$API/whoami" \
    -H "x-openshell-sandbox-id: $victim_id" -H 'x-openshell-identity-sig: deadbeef' | jq -c '{sandbox_id, sandbox_name}'
}
create_demo_sandboxes sbx-mw-a sbx-mw-b
run_demo sbx-mw-a sbx-mw-b
step "logs"
echo "--- data API";   tail -n 25 "$RUN/logs/data-api.log"
echo "--- middleware"; tail -n 10 "$RUN/logs/middleware.log"
finish
