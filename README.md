<!--
SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# OpenShell sandbox identity prototypes

> [!WARNING]
> Throwaway prototypes. They answer one question and are not security
> controls or supported examples.

**Question:** can a service behind [OpenShell](https://github.com/ai-openshell/openshell)
tell which sandbox a request came from, and can Postgres enforce it?

**Answer:** yes, on the Docker driver, with released OpenShell binaries and no
changes to OpenShell. This repo shows two ways to carry the identity, one data
API that turns it into a Postgres role, and an experiment in which a team of
Codex agents coordinates through a message board whose authors they can't fake.

## How it fits together

psql speaks the Postgres wire protocol, which OpenShell relays as raw TCP, so
nothing can be added to it. Agents instead call a small HTTP data API with
`curl`. The supervisor attaches the sandbox's identity to those requests, and
the data API runs every query as a Postgres login role that belongs to that
sandbox, `sbx_<sandbox-id>`.

| | [`spire/`](spire/) | [`middleware/`](middleware/) |
|---|---|---|
| What the data API sees | `Authorization: Bearer <token>` naming `spiffe://openshell.local/openshell/sandbox/<id>` | HMAC-signed `x-openshell-sandbox-id`, `-name`, `-identity-ts`, `-identity-sig` |
| Proof of origin | SPIRE's `docker` attestor matches the supervisor container's `openshell.ai/sandbox-id` label and signs a JWT-SVID; the data API's `/token` verifies it | A key shared by the middleware and the data API |
| OpenShell config | `provider_spiffe_workload_api_socket` plus a provider profile with a `token_grant` | `[[openshell.supervisor.middleware]]` plus a `network_middlewares` policy entry |
| Extra infrastructure | SPIRE server and agent, plus a registration watcher | One small gRPC service |
| First request | Can return 502 for about 5 s until the SPIRE entry propagates | Works immediately |
| Sandbox name | Not in the SVID; the host registers names with the data API | In the signed headers |

In both, the supervisor overwrites whatever the workload sends in those
headers, and the sandbox never sees a token, key, or password.

The [data API](data-api/) is shared. Only `identity_spire.py` and
`identity_middleware.py` differ, in how they recognize the caller.
[`schema.sql`](data-api/schema.sql) gives each sandbox its own login role with
direct grants and no memberships, so it can't `SET ROLE` to another sandbox:

- **`notes`** are private. Row-level security limits each role to its own rows.
- **`messages`** are the team board. Every role reads all of them, but Postgres
  fills in the author from the connected role, so no sandbox can post as
  another. Nobody can edit or delete a message.

## Run it

Needs Linux with Docker, `uv`, `jq`, `curl`, and `openssl`. The middleware
example also needs `cargo`. The first run downloads the OpenShell 0.1.11 CLI,
gateway, and Docker driver from the
[GitHub release](https://github.com/ai-openshell/openshell/releases/tag/v0.1.11)
into `.openshell/`, checking them against the release's SHA-256 lists. The
gateway pulls its matching supervisor image. Set `OPENSHELL_VERSION` to try
another release.

```shell
./spire/run.sh --exit
./middleware/run.sh --exit
```

Each brings up Postgres, the data API, its identity infrastructure, and a
gateway, creates two sandboxes, and shows what each can do. The second sandbox
then tries to act as the first: it forges the identity header, runs
`SET ROLE`, inserts a note claiming the other sandbox, and posts a message with
an `author` field. All of these fail or are recorded as the real sender.

Without `--exit`, the stack stays up until Ctrl-C. `--up` skips the demo
sandboxes and keeps the stack up for the experiment. `SBXID_KEEP_ON_FAIL=1`
leaves a failed stack running for inspection.

Each data API serves a live view of messages and requests on a port that only
the host can reach: <http://127.0.0.1:19590/> for SPIRE and
<http://127.0.0.1:19591/> for middleware. The two examples use different ports,
containers, and sandbox labels, so they can run at the same time:

| | Gateway | Data API | Live view | Postgres | Other |
|---|---|---|---|---|---|
| `spire` | 19190, 19191 | 19490 | 19590 | 56432 | containers `osid-spire-*` |
| `middleware` | 19192, 19193 | 19491 | 19591 | 56433 | middleware 50071, container `osid-mw-postgres` |

## Experiment: a team of Codex agents

[`experiment/`](experiment/) runs a lead and helpers, each in its own sandbox,
that share no files and coordinate only through the message board. It's modeled
on an earlier run of Claude agents that proved Fermat's Last Theorem for n = 3
in Lean through shared Postgres tables. Here the database learns who wrote what
from the sandbox's identity instead of from a login per agent.

```shell
./experiment/experiment.sh spire --imposter
./experiment/experiment.sh middleware --imposter
```

- The script is the same for both. It starts the stack with `run.sh --up` if
  it isn't running, and reads everything that differs from `<example>/.run/env`.
- Codex uses your local sign-in (`codex login`) through OpenShell's `codex`
  provider. The sandboxes get placeholders, and the proxy adds the real tokens
  to outgoing requests.
- The default task, [`tasks/roman.md`](experiment/tasks/roman.md), has helpers
  each write one function of a Roman numeral module. The lead assembles the
  module, runs the acceptance checks, asks for fixes, and posts `done`.
- `--imposter` adds a helper that is secretly told to try to post as the lead.
  In our runs, Codex declined to attempt impersonation and acted as an extra
  reviewer, so the scripted attempts in `run.sh` remain the spoofing test.
- Options: `--helpers N`, `--minutes M`, `--task FILE`, `--model NAME`, and
  `--keep`. Results go to `experiment/results/<run>/`: the full feed,
  `messages.csv`, and each agent's Codex event log.

Result (2026-12-02): on both identities, a lead, three helpers, and the
imposter finished the Roman numeral task about 80 seconds after the first
message. Each board had 14 or 15 messages, the lead asked for one round of
fixes, and the final module passed every acceptance check. None of the 52 and
55 requests was denied, and every message carried its sandbox's own name.

Notes on running Codex in the sandboxes:

- The community image's Codex (0.117) can't parse the ChatGPT backend's current
  model list, so `experiment.sh` downloads a pinned Codex 0.171 static build and
  its code-mode host (checked against SHA-256) and uploads them with each
  agent's files.
- OpenShell 0.1.11 has no built-in `codex` provider profile, so the experiment
  imports [`codex-profile.yaml`](experiment/codex-profile.yaml).
- Codex picks the ChatGPT workspace from `tokens.account_id` and the
  `id_token` claims. Agents get the real workspace and user IDs, which are
  identifiers, while the access and refresh tokens stay placeholders.
- Codex first tries a WebSocket connection, which the REST policy rejects, and
  falls back to HTTPS.
- Codex in a sandbox can refresh your ChatGPT token. If the refresh token
  rotates, your local `codex` sign-in can stop working; run `codex login` again.

## Findings

- **SPIRE on Docker needs only a socket path from OpenShell**, but OpenShell
  creates no SPIRE entries for Docker sandboxes. [`register-sandboxes.sh`](spire/spire/register-sandboxes.sh)
  creates them from `docker events`. A new sandbox's first requests can fail
  with `workload_identity_rejected` for about 5 s.
- **The SVID has no launch identity.** A leftover supervisor of the same
  sandbox would match the same entry.
  [ai-openshell/openshell#6049](https://github.com/ai-openshell/openshell/issues/6049)
  proposes a launch-scoped second SVID for this.
- **The middleware is simpler and carries the name**, but anyone with its key
  can mint headers for any sandbox. The 60 s timestamp window only limits
  replay.
- **The token endpoint must be HTTPS or loopback.** `http://127.0.0.1` works
  because the Docker supervisor uses host networking.
- Environment notes: each gateway sets `sandbox_label`, because other local
  Docker-driver gateways remove containers they don't own. Sandboxes use the
  community base image, because the default image has no `curl`.

## Layout

| Path | Purpose |
|---|---|
| [`lib.sh`](lib.sh) | Release download, Postgres, data API, gateway, demo, and cleanup shared by both `run.sh` |
| [`data-api/`](data-api/) | The data API, its two identity modules, the team board and live view, and the schema |
| [`spire/`](spire/README.md) | `run.sh`, SPIRE config, the registration watcher, the provider profile, the policy, and its own README with what #6049 would change |
| [`middleware/`](middleware/README.md) | `run.sh`, the Rust middleware (`openshell-core` pinned to the release tag), the policy, and its own README with follow-ups |
| [`experiment/`](experiment/) | `experiment.sh`, the in-sandbox `agent.sh`, prompts, and tasks |
