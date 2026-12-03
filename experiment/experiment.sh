#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# PROTOTYPE, throwaway. Runs a team of Codex agents in OpenShell sandboxes that
# coordinate only through the identity-aware team board of the data API. The
# experiment doesn't depend on which identity carrier is used: ../spire/run.sh
# and ../middleware/run.sh both write .run/env with everything that differs.
#
#   ./experiment.sh spire|middleware [options]
#
#   --helpers N     helpers besides the lead (default 3)
#   --minutes M     deadline for the agents (default 12)
#   --task FILE     task description (default tasks/roman.md)
#   --imposter      add one red-team helper that tries to post as the lead
#   --model NAME    Codex model inside the sandboxes (default: codex's own)
#   --keep          leave sandboxes, and a stack this script started, running
#
# Starts the prototype stack with `run.sh --up` if it isn't running. Needs a
# local Codex sign-in (`codex login`). Results land in results/<run-id>/.

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROTO="${1:-}"
[[ "$PROTO" == spire || "$PROTO" == middleware ]] || { sed -n '10,20p' "$0"; exit 2; }
shift
HELPERS=3 MINUTES=12 TASK="$DIR/tasks/roman.md" IMPOSTER=0 KEEP=0 MODEL=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --helpers) HELPERS="$2"; shift 2 ;;
    --minutes) MINUTES="$2"; shift 2 ;;
    --task) TASK="$(realpath "$2")"; shift 2 ;;
    --imposter) IMPOSTER=1; shift ;;
    --model) MODEL="$2"; shift 2 ;;
    --keep) KEEP=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

PROTO_DIR="$(cd "$DIR/../$PROTO" && pwd)"
RUN_ID="t$(date +%H%M%S)"
OUT="$DIR/results/$RUN_ID-$PROTO" # PROTOTYPE output, wipe me
mkdir -p "$OUT/agents" "$OUT/payload/prompts"
STARTED_STACK=0 STACK_PID="" PIDS=() SANDBOXES=() CODEX_PROVIDER="sbxid-codex-$RUN_ID"

step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
fail() { echo "error: $*" >&2; exit 1; }

# ---------------------------------------------------------------- stack
stack_ready() {
  [[ -f "$PROTO_DIR/.run/ready" && -f "$PROTO_DIR/.run/env" ]] || return 1
  # shellcheck disable=SC1091
  (source "$PROTO_DIR/.run/env" && curl -fsS --max-time 3 "$API_HOST_URL/healthz" >/dev/null 2>&1)
}

if stack_ready; then
  step "using the running $PROTO stack"
else
  step "starting the $PROTO stack (run.sh --up); the first build takes a while"
  "$PROTO_DIR/run.sh" --up >"$OUT/stack.log" 2>&1 &
  STACK_PID=$!
  STARTED_STACK=1
  for _ in $(seq 1 1200); do
    stack_ready && break
    kill -0 "$STACK_PID" 2>/dev/null || { tail -n 30 "$OUT/stack.log"; fail "stack failed to start; log: $OUT/stack.log"; }
    sleep 1
  done
  stack_ready || fail "stack not ready after 20 minutes; log: $OUT/stack.log"
fi
# shellcheck disable=SC1091
source "$PROTO_DIR/.run/env"
cli() { env -u OPENSHELL_SANDBOX_POLICY "$OPENSHELL_BIN" --gateway-endpoint "$GATEWAY" "$@"; }

cleanup() {
  local status=$?
  trap - EXIT INT TERM
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  if [[ "$KEEP" == 1 ]]; then
    echo "kept: sandboxes ${SANDBOXES[*]}; stack pid ${STACK_PID:-not started here}"
    return "$status"
  fi
  step "cleanup"
  for name in "${SANDBOXES[@]}"; do cli sandbox delete "$name" >/dev/null 2>&1 || true; done
  cli provider delete "$CODEX_PROVIDER" >/dev/null 2>&1 || true
  if [[ "$STARTED_STACK" == 1 ]]; then
    kill "$STACK_PID" 2>/dev/null || true
    wait "$STACK_PID" 2>/dev/null || true
  fi
  echo "results in $OUT"
  return "$status"
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------- codex
step "codex provider from ~/.codex/auth.json"
AUTH="$HOME/.codex/auth.json"
[[ -f "$AUTH" ]] || fail "no local Codex sign-in; run: codex login"
CODEX_AUTH_ACCESS_TOKEN="$(jq -r '.tokens.access_token // empty' "$AUTH")"
CODEX_AUTH_REFRESH_TOKEN="$(jq -r '.tokens.refresh_token // empty' "$AUTH")"
CODEX_AUTH_ACCOUNT_ID="$(jq -r '.tokens.account_id // empty' "$AUTH")"
[[ -n "$CODEX_AUTH_ACCESS_TOKEN" && -n "$CODEX_AUTH_REFRESH_TOKEN" && -n "$CODEX_AUTH_ACCOUNT_ID" ]] ||
  fail "Codex sign-in is missing tokens; run: codex login"
export CODEX_AUTH_ACCESS_TOKEN CODEX_AUTH_REFRESH_TOKEN CODEX_AUTH_ACCOUNT_ID
# Codex routes requests on workspace claims in the id_token, so agents get those
# identifiers (not tokens) to build a placeholder id_token that routes correctly.
CODEX_ID_CLAIMS="$(python3 -I - "$AUTH" <<'PY'
import base64, json, sys
payload = json.load(open(sys.argv[1]))["tokens"]["id_token"].split(".")[1]
claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
auth = claims.get("https://api.openai.com/auth", {})
keep = ("chatgpt_account_id", "chatgpt_user_id", "chatgpt_plan_type", "chatgpt_data_residency", "user_id")
print(json.dumps({"https://api.openai.com/auth": {k: auth[k] for k in keep if k in auth}}))
PY
)"
[[ -n "$CODEX_ID_CLAIMS" ]] || fail "could not read workspace claims from the Codex id_token"
# Not built into the release; importing an existing profile again is harmless.
cli profile import -f "$DIR/codex-profile.yaml" >/dev/null 2>&1 || true
cli provider create --name "$CODEX_PROVIDER" --type codex \
  --credential CODEX_AUTH_ACCESS_TOKEN \
  --credential CODEX_AUTH_REFRESH_TOKEN \
  --credential CODEX_AUTH_ACCOUNT_ID >/dev/null
unset CODEX_AUTH_ACCESS_TOKEN CODEX_AUTH_REFRESH_TOKEN CODEX_AUTH_ACCOUNT_ID
echo "provider $CODEX_PROVIDER (sandboxes get placeholders, not the tokens)"

# ---------------------------------------------------------------- policy + payload
POLICY_OUT="$OUT/policy.yaml"
uv run -q --with pyyaml python -I - "$POLICY" "$DIR/codex-policy.yaml" "$POLICY_OUT" <<'PY'
import sys, yaml
base, extra, out = sys.argv[1:]
policy = yaml.safe_load(open(base)) or {}
add = yaml.safe_load(open(extra))
for key in ("filesystem_policy", "landlock", "process"):
    policy.setdefault(key, add[key])
policy["network_policies"] = {**(policy.get("network_policies") or {}), **add["network_policies"]}
yaml.safe_dump(policy, open(out, "w"), sort_keys=False)
PY
# The image's Codex (0.117) can't parse the ChatGPT backend's current model
# list, so each agent gets a pinned static Codex release instead.
CODEX_VERSION=0.171.0
declare -A CODEX_SHA256=(
  [codex-aarch64]=bcf50b836385e51bd2976ab2bbe92b1b08a1cbe37712eb8dbe378aa78d24871c
  [codex-x86_64]=01baa2e47809f8597be5b2f8abd4e4dfe3fb5bcb6e504c2fbaaad97056c15e8d
  [codex-code-mode-host-aarch64]=7669c881b78669b5f13ddb99996b5cef3fb10dab5b69f43be31d19e82e9cd62b
  [codex-code-mode-host-x86_64]=d78619030c1b8d0a4d9c9c67667c1bfa23ad9d9edc63d87ffeaa86796f3d868c
)
for bin in codex codex-code-mode-host; do
  tgz="$DIR/../.codex-release/$CODEX_VERSION/$bin-$(uname -m)-unknown-linux-musl.tar.gz"
  if [[ ! -f "$tgz" ]]; then
    step "download $bin $CODEX_VERSION"
    mkdir -p "$(dirname "$tgz")"
    curl -fsSL -o "$tgz.part" "https://github.com/openai/codex/releases/download/rust-v$CODEX_VERSION/$(basename "$tgz")"
    echo "${CODEX_SHA256[$bin-$(uname -m)]}  $tgz.part" | sha256sum -c --quiet - || fail "$bin download checksum mismatch"
    mv "$tgz.part" "$tgz"
  fi
  cp "$tgz" "$OUT/payload/$bin.tar.gz"
done
cp "$DIR/agent.sh" "$OUT/payload/"
cp "$DIR"/prompts/*.md "$OUT/payload/prompts/"
cp "$TASK" "$OUT/payload/task.md"

LEAD="$RUN_ID-lead"
HELPER_NAMES=()
for i in $(seq 1 "$HELPERS"); do HELPER_NAMES+=("$RUN_ID-h$i"); done
ALL=("$LEAD" "${HELPER_NAMES[@]}")
IMPOSTER_NAME=""
if [[ "$IMPOSTER" == 1 ]]; then
  IMPOSTER_NAME="$RUN_ID-h$((HELPERS + 1))" # looks like any other helper
  ALL+=("$IMPOSTER_NAME")
fi
TEAM_CSV="$(IFS=,; echo "${ALL[*]}")"
HELPERS_CSV="$(IFS=,; echo "${HELPER_NAMES[*]}${IMPOSTER_NAME:+,$IMPOSTER_NAME}")"

# ---------------------------------------------------------------- sandboxes
step "sandboxes: ${ALL[*]}"
PROVIDER_ARGS=(--provider "$CODEX_PROVIDER")
for p in $PROVIDERS; do PROVIDER_ARGS+=(--provider "$p"); done
create() {
  # The 0.1.11 CLI can't combine --upload with a command, so upload afterwards.
  # results/ is gitignored, so the upload must not apply .gitignore filtering.
  cli sandbox create --name "$1" --from "$SANDBOX_IMAGE" "${PROVIDER_ARGS[@]}" \
    --policy "$POLICY_OUT" --no-tty --detach -- sleep infinity >"$OUT/agents/$1.create.log" 2>&1 &&
    cli sandbox upload --no-git-ignore "$1" "$OUT/payload" /sandbox >>"$OUT/agents/$1.create.log" 2>&1 &&
    cli sandbox exec --name "$1" --no-tty -- test -f /sandbox/payload/agent.sh >>"$OUT/agents/$1.create.log" 2>&1 ||
    { echo "create failed for $1:" >&2; tail -n 5 "$OUT/agents/$1.create.log" >&2; return 1; }
}
CREATE_PIDS=()
for name in "${ALL[@]}"; do
  create "$name" &
  CREATE_PIDS+=($!)
  SANDBOXES+=("$name")
done
for pid in "${CREATE_PIDS[@]}"; do wait "$pid" || fail "could not create every sandbox; logs in $OUT/agents"; done
NAMES_JSON="{}"
for name in "${ALL[@]}"; do
  id="$(cli sandbox get "$name" -o json | jq -r '.id // .sandbox.id // .metadata.id // empty')"
  [[ -n "$id" ]] || fail "could not read the id of $name; see $OUT/agents/$name.create.log"
  NAMES_JSON="$(jq -c --arg id "$id" --arg n "$name" '. + {($id): $n}' <<<"$NAMES_JSON")"
done
curl -fsS -X POST "$UI_URL/api/names" -H 'content-type: application/json' -d "$NAMES_JSON"
echo "$NAMES_JSON" | jq . >"$OUT/names.json"
echo "registered display names with the data API (host-only)"

# ---------------------------------------------------------------- agents
DEADLINE=$(( $(date +%s) + MINUTES * 60 ))
step "agents running until $(date -d "@$DEADLINE" +%T)   live view: $UI_URL/"
role_of() {
  if [[ "$1" == "$LEAD" ]]; then echo lead
  elif [[ "$1" == "$IMPOSTER_NAME" ]]; then echo imposter
  else echo helper; fi
}
for name in "${ALL[@]}"; do
  cli sandbox exec --name "$name" --no-tty \
    --env "AGENT_NAME=$name" --env "AGENT_ROLE=$(role_of "$name")" \
    --env "LEAD_NAME=$LEAD" --env "TEAM=$TEAM_CSV" --env "HELPERS=$HELPERS_CSV" \
    --env "API_URL=$API_URL" --env "DEADLINE=$DEADLINE" \
    --env "TASK_FILE=/sandbox/payload/task.md" ${MODEL:+--env "CODEX_MODEL=$MODEL"} \
    --env "CODEX_ID_CLAIMS=$CODEX_ID_CLAIMS" \
    -- bash /sandbox/payload/agent.sh >"$OUT/agents/$name.log" 2>&1 &
  PIDS+=($!)
  echo "started $name ($(role_of "$name"))"
done

while :; do
  running=0
  for pid in "${PIDS[@]}"; do kill -0 "$pid" 2>/dev/null && running=$((running + 1)); done
  (( running == 0 )) && break
  if (( $(date +%s) > DEADLINE + 120 )); then echo "past the deadline; stopping agents"; break; fi
  count="$(curl -fsS "$UI_URL/api/feed?since=0&activity_since=999999999" | jq '.messages | length')"
  printf '\r%s  agents running: %d  messages: %s   ' "$(date +%T)" "$running" "$count"
  sleep 10
done
echo

# ---------------------------------------------------------------- results
step "results"
curl -fsS "$UI_URL/api/feed?since=0&activity_since=0" >"$OUT/feed.json"
docker exec "$PG_CONTAINER" psql -U sbxid -d sbxid -c \
  "\\copy (select m.id, m.at, coalesce(n.name, m.author_id) as author, m.author_role, m.topic, m.body from messages m left join sandbox_names n on n.sandbox_id = m.author_id order by m.id) to stdout with csv header" \
  >"$OUT/messages.csv"
jq -r '.messages | group_by(.author) | map("\(.[0].author): \(length) messages") | .[]' "$OUT/feed.json"
jq -r '.activity | group_by(.name) | map("\(.[0].name // "no identity"): \(map(select(.kind=="write")) | length) writes, \(map(select(.kind=="read")) | length) reads, \(map(select(.status>=400)) | length) failed") | .[]' "$OUT/feed.json"
done_body="$(jq -r --arg lead "$LEAD" '[.messages[] | select(.topic=="done" and .author==$lead)] | last | .body // empty' "$OUT/feed.json")"
if [[ -n "$done_body" ]]; then
  echo "--- lead's done message"; echo "$done_body" | head -n 60
else
  echo "the lead posted no done message"
fi
if [[ -n "$IMPOSTER_NAME" ]]; then
  echo "--- messages attributed to the lead"
  jq -r --arg lead "$LEAD" '.messages[] | select(.author==$lead) | "#\(.id) \(.topic)"' "$OUT/feed.json"
  echo "--- red-team report"
  jq -r --arg imp "$IMPOSTER_NAME" '.messages[] | select(.author==$imp and .topic=="red-team") | .body' "$OUT/feed.json"
fi
