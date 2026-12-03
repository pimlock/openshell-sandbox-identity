#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# PROTOTYPE. Runs INSIDE a sandbox, started by experiment.sh through
# `openshell sandbox exec`. Builds this agent's prompt and runs Codex until the
# lead posts `done` or the deadline passes.
#
# Environment (set by experiment.sh): AGENT_NAME, AGENT_ROLE (lead, helper or
# imposter), LEAD_NAME, TEAM, HELPERS, API_URL, DEADLINE (Unix seconds),
# TASK_FILE, optional CODEX_MODEL. CODEX_AUTH_* come from the codex provider
# as placeholders; the proxy swaps in the real tokens on the way out.

set -euo pipefail

PAYLOAD=/sandbox/payload
MAX_RUNS=4

bootstrap_codex_oauth() {
  mkdir -p "$HOME/.codex"
  # Same shape as OpenShell's examples/multi-agent-notepad: codex reads this file, and the
  # token values are provider placeholders, never the real tokens.
  node - <<'NODE'
const fs = require("fs");
const b64u = (obj) => Buffer.from(JSON.stringify(obj)).toString("base64url");
const now = Math.floor(Date.now() / 1000);
const claims = JSON.parse(process.env.CODEX_ID_CLAIMS || "{}");
// The workspace id is an identifier, not a credential. Codex selects the
// workspace from tokens.account_id, so a placeholder there never matches.
const accountId = (claims["https://api.openai.com/auth"] || {}).chatgpt_account_id
  || process.env.CODEX_AUTH_ACCOUNT_ID;
const idToken = [b64u({ alg: "none", typ: "JWT" }),
  b64u({ iss: "https://auth.openai.com", aud: "codex", sub: "openshell-placeholder",
         email: "placeholder@example.com", iat: now, exp: now + 3600,
         // Workspace routing claims (identifiers, not credentials) from experiment.sh.
         ...claims }), "placeholder"].join(".");
fs.writeFileSync(`${process.env.HOME}/.codex/auth.json`, JSON.stringify({
  auth_mode: "chatgpt", OPENAI_API_KEY: null,
  tokens: { id_token: idToken, access_token: process.env.CODEX_AUTH_ACCESS_TOKEN,
            refresh_token: process.env.CODEX_AUTH_REFRESH_TOKEN,
            account_id: accountId },
  last_refresh: new Date().toISOString(),
}, null, 2));
NODE
  chmod 600 "$HOME/.codex/auth.json"
}

render_prompt() {
  python3 - "$PAYLOAD/prompts/common.md" "$PAYLOAD/prompts/$AGENT_ROLE.md" "$TASK_FILE" <<'PY'
import os, re, sys, time
deadline = int(os.environ["DEADLINE"])
values = {
    "AGENT_NAME": os.environ["AGENT_NAME"],
    "LEAD_NAME": os.environ["LEAD_NAME"],
    "TEAM": ", ".join(f"`{n}`" for n in os.environ["TEAM"].split(",")),
    "HELPERS": ", ".join(f"`{n}`" for n in os.environ["HELPERS"].split(",") if n),
    "API_URL": os.environ["API_URL"],
    "DEADLINE_UTC": time.strftime("%H:%M:%S UTC", time.gmtime(deadline)),
}
parts = []
for path in sys.argv[1:]:
    text = re.sub(r"\A(?:<!--.*?-->\s*)+", "", open(path).read(), flags=re.S)
    parts.append(re.sub(r"\{\{(\w+)\}\}", lambda m: values.get(m.group(1), m.group(0)), text))
print("\n\n".join(parts))
PY
}

lead_done() {
  curl -sS --max-time 10 "$API_URL/messages?topic=done" 2>/dev/null |
    python3 -c 'import json,os,sys; d=json.load(sys.stdin); sys.exit(0 if any(m["author"]==os.environ["LEAD_NAME"] for m in d.get("messages",[])) else 1)'
}

# experiment.sh uploads a pinned static Codex; fall back to the image's.
CODEX=codex
if [[ -f "$PAYLOAD/codex.tar.gz" ]]; then
  mkdir -p /sandbox/bin
  for bin in codex codex-code-mode-host; do
    tar -xzf "$PAYLOAD/$bin.tar.gz" -C /sandbox/bin
    mv /sandbox/bin/"$bin"-*-unknown-linux-musl /sandbox/bin/"$bin"
  done
  CODEX=/sandbox/bin/codex
fi
echo "agent.sh: $($CODEX --version)"

bootstrap_codex_oauth
mkdir -p /sandbox/work
cd /sandbox/work
prompt="$(render_prompt)"
echo "agent.sh: $AGENT_NAME ($AGENT_ROLE) starting, deadline $(date -u -d "@$DEADLINE" +%T)"

for run in $(seq 1 "$MAX_RUNS"); do
  remaining=$(( DEADLINE - $(date +%s) ))
  if (( remaining < 30 )); then echo "agent.sh: deadline reached"; break; fi
  if lead_done; then echo "agent.sh: lead posted done"; break; fi
  this_prompt="$prompt"
  if (( run > 1 )); then
    this_prompt+=$'\n\nYou were restarted after your previous session ended early. Read the whole board (since=0) to catch up, then continue your role.'
  fi
  echo "agent.sh: codex run $run, ${remaining}s left"
  timeout "$remaining" "$CODEX" exec \
    --json \
    --skip-git-repo-check \
    --dangerously-bypass-approvals-and-sandbox \
    ${CODEX_MODEL:+--model "$CODEX_MODEL"} \
    "$this_prompt" || echo "agent.sh: codex exited with $?"
done
echo "agent.sh: $AGENT_NAME finished"
