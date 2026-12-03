<!--
SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# Sandbox identity with SPIRE

> [!WARNING]
> Throwaway prototype. It answers one question and is not a security control
> or a supported example.

**Question:** can a service behind OpenShell tell which Docker sandbox a call
came from, using an attested SPIFFE identity, and can it turn that identity
into something Postgres enforces?

The sibling example, [`../middleware`](../middleware/), answers the same
question with a supervisor middleware instead of SPIRE. Both use the shared
[data API](../data-api/); see the [top-level README](../README.md) for how
they compare.

## How it works

psql speaks only the Postgres wire protocol, which OpenShell relays as raw TCP,
so no credential can be injected into it. Agents call a small HTTP data API in
front of Postgres with `curl` instead.

1. A SPIRE agent with the `docker` workload attestor issues each supervisor
   container the SPIFFE ID
   `spiffe://openshell.local/openshell/sandbox/<sandbox-id>`. It matches the
   container's `openshell.ai/sandbox-id` and `openshell.ai/isolation-role`
   labels. OpenShell creates no SPIRE entries for Docker sandboxes, so
   [`register-sandboxes.sh`](spire/register-sandboxes.sh) watches Docker
   events and creates one entry per sandbox.
2. The gateway's `provider_spiffe_workload_api_socket` mounts the agent socket
   into each supervisor container. The workload never sees it.
3. The `sbxid-data-api` [provider profile](provider-profile.yaml) has a token
   grant. The supervisor posts its JWT-SVID to the data API's `/token`, which
   verifies it against the SPIRE bundle and returns an access token naming the
   SPIFFE ID.
4. The supervisor injects `Authorization: Bearer <token>` on requests to the
   data API, replacing any value the workload sends.
5. The data API maps the sandbox to a Postgres login role `sbx_<sandbox-id>`
   and runs every query as that role.

## Postgres mapping

[`schema.sql`](../data-api/schema.sql) gives each sandbox a login role
`sbx_<sandbox-id>`, created on its first request, with direct grants and no
role memberships. `db_role` and `sandbox_id` default to values derived from
`current_user`, so every row records its writer:

- **`notes`** are private. Row-level security limits each role to its own rows.
- **`messages`** are the team board. Every role reads all of them, but the
  author comes from the role, so no sandbox can post as another.

`POST /sql` runs arbitrary SQL as the sandbox's role, which cannot `SET ROLE`
to another sandbox or insert rows claiming one.

## Result (2026-12-02, OpenShell 0.1.11, Docker driver)

`run.sh --exit` passes end to end:

- Both sandboxes get distinct Postgres roles and see only their own rows.
- A sandbox that sends its own `Authorization` still resolves as itself,
  because the token grant replaces the header.
- `SET ROLE` to another sandbox's role is denied, and inserting a row that
  claims another sandbox fails row-level security.
- A team message posted with `author` fields claiming the other sandbox is
  recorded under the real sender.
- A request with no identity gets 401.

Findings:

- **SPIRE on Docker needs only a socket path from OpenShell**, but
  registration is external. Without a watcher like `register-sandboxes.sh`,
  supervisors have no SVID.
- **The first request can fail.** It returned 502
  (`workload_identity_rejected`) for about 5 s, until the new entry reached the
  agent.
- **The SVID carries only the sandbox ID**, not its name. The host registers
  names with the data API so the board and live view can show them.
- **The token endpoint must be HTTPS or loopback.** The prototype uses
  `http://127.0.0.1`, which works because the Docker supervisor uses host
  networking.

## What #6049 changes

[ai-openshell/openshell#6049](https://github.com/ai-openshell/openshell/issues/6049)
proposes a gateway mode for per-sandbox SPIFFE identity on Docker, Podman, and
MicroVM. It would fix some of the gaps above:

- **Stale supervisors.** Here, one entry per sandbox matches any supervisor
  with that sandbox's label, including one left over from an earlier start.
  #6049 adds a second, per-launch identity, and the gateway refuses grants from
  a stopped sandbox or a superseded launch, including cached tokens.
- **Who does the exchange.** Here, the supervisor exchanges the JWT-SVID
  itself. In #6049, the gateway verifies the supervisor's session and both
  JWT-SVIDs, performs the exchange, and returns only the access token.
- **Other gateways' sandboxes.** `register-sandboxes.sh` tells this gateway's
  supervisors apart only by the `openshell.ai/sandbox-namespace` label, which
  works because each local gateway sets its own `sandbox_label`. In #6049, the
  supervisor container's launch label holds a SPIFFE ID that includes the
  gateway ID, so a registrar can tell which gateway owns it.

It does not fix registration. #6049 ships no registrar: the operator still
registers each launch identity, and token grants fail until the entry exists.
That includes the first-request failure seen here.

## Run it

Needs Linux with Docker, `uv`, `jq`, `curl`, and `openssl`. The first run
downloads the OpenShell CLI, gateway, and Docker driver from the release (see
the [top-level README](../README.md#run-it)).

```shell
./spire/run.sh --exit
```

Without `--exit`, the stack stays up until Ctrl-C, with a live view of the
team board at <http://127.0.0.1:19590/>. `--up` skips the demo sandboxes, for
[`../experiment`](../experiment/). `SBXID_KEEP_ON_FAIL=1` leaves a failed stack
running for inspection.

The script uses ports 19190, 19191, 19490, 19590, and 56432, and containers
named `osid-spire-*`, so it can run alongside the middleware example.

## Files

| File | Purpose |
|---|---|
| [`run.sh`](run.sh) | Brings up everything, runs the demo, tears down |
| [`provider-profile.yaml`](provider-profile.yaml) | Token grant that exchanges the JWT-SVID |
| [`policy.yaml`](policy.yaml) | Empty sandbox policy; the provider adds the endpoint |
| [`spire/`](spire/) | SPIRE server and agent config, and the registration watcher |
| [`../data-api/identity_spire.py`](../data-api/identity_spire.py) | `/token` endpoint and bearer-token check in the data API |
