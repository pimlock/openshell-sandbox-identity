#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# PROTOTYPE, throwaway. Sandbox identity from SPIRE on the OpenShell Docker
# driver, using released OpenShell binaries. Brings up Postgres, the data API,
# SPIRE (server + Docker-attesting agent + registration watcher) and a gateway,
# then shows what two sandboxes can do in Postgres.
#
#   ./run.sh           run the demo, keep the stack up until Ctrl-C
#   ./run.sh --exit    run the demo, then tear everything down
#   ./run.sh --up      no demo sandboxes; keep the stack up (for ../experiment)

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IDENTITY=spire
GATEWAY_PORT=19190
HEALTH_PORT=19191
DATA_API_PORT=19490 # must match provider-profile.yaml
UI_PORT=19590
PG_PORT=56432
PG_CONTAINER=osid-spire-postgres
SANDBOX_LABEL=osid-spire
SANDBOX_PROVIDERS=sbxid-data-api
SPIRE_VERSION=1.13.3
# shellcheck source=../lib.sh
source "$DIR/../lib.sh"
EXIT_AFTER=0 UP_ONLY=0
[[ "${1:-}" == "--exit" ]] && EXIT_AFTER=1
[[ "${1:-}" == "--up" ]] && UP_ONLY=1

CONTAINERS=("$PG_CONTAINER" osid-spire-server osid-spire-agent)
NETWORKS=(osid-spire-net)
ensure_openshell
fresh_state
mkdir -p "$RUN/spire-sockets"
chmod 755 "$RUN/spire-sockets"

start_postgres

step "spire $SPIRE_VERSION server + agent"
docker network create osid-spire-net >/dev/null
docker run -d --name osid-spire-server --network osid-spire-net \
  -v "$DIR/spire/server.conf:/opt/spire/conf/server/server.conf:ro" \
  "ghcr.io/spiffe/spire-server:$SPIRE_VERSION" \
  -config /opt/spire/conf/server/server.conf >/dev/null
wait_for "spire server" docker exec osid-spire-server /opt/spire/bin/spire-server healthcheck
JOIN_TOKEN="$(docker exec osid-spire-server /opt/spire/bin/spire-server token generate | awk '/Token:/ { print $2 }')"
AGENT_ID="spiffe://openshell.local/spire/agent/join_token/$JOIN_TOKEN"
# pid=host lets the Docker attestor map a caller's PID to its container.
docker run -d --name osid-spire-agent --network osid-spire-net --pid host --user 0 \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$RUN/spire-sockets:/run/spire/sockets" \
  -v "$DIR/spire/agent.conf:/opt/spire/conf/agent/agent.conf:ro" \
  "ghcr.io/spiffe/spire-agent:$SPIRE_VERSION" \
  -config /opt/spire/conf/agent/agent.conf -joinToken "$JOIN_TOKEN" >/dev/null
wait_for "spire agent socket" test -S "$RUN/spire-sockets/agent.sock"
echo "agent: $AGENT_ID"
SPIRE_SERVER_CONTAINER=osid-spire-server \
  bash "$DIR/spire/register-sandboxes.sh" "$AGENT_ID" "$SANDBOX_LABEL" >"$RUN/logs/register.log" 2>&1 &
PIDS+=($!)

export SPIRE_BUNDLE_CMD="docker exec osid-spire-server /opt/spire/bin/spire-server bundle show -format spiffe"
start_data_api

start_gateway "" "# Mounted into each supervisor container; the workload never sees it.
provider_spiffe_workload_api_socket = \"$RUN/spire-sockets/agent.sock\""

cli profile import -f "$DIR/provider-profile.yaml" >/dev/null
cli provider create --name sbxid-data-api --type sbxid-data-api --runtime-credentials >/dev/null

if [[ "$UP_ONLY" == 1 ]]; then finish; fi

forge_identity() {
  local attacker="$1"
  show "$attacker" "send its own Authorization header (the token grant replaces it)"
  in_sandbox "$attacker" "$API/whoami" -H 'authorization: Bearer forged' | jq -c '{sandbox_id, spiffe_id}'
}
create_demo_sandboxes sbx-spire-a sbx-spire-b
run_demo sbx-spire-a sbx-spire-b
step "logs"
echo "--- data API"; tail -n 25 "$RUN/logs/data-api.log"
echo "--- register"; cat "$RUN/logs/register.log"
finish
