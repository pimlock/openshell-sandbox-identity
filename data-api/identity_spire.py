# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""PROTOTYPE identity from a SPIFFE JWT-SVID, through an OAuth token grant.

The sandbox's supervisor posts its JWT-SVID to ``POST /token`` as an OAuth2
client assertion (OpenShell's provider ``token_grant``). This module verifies
it against the SPIRE trust bundle and returns an access token naming the SPIFFE
ID. The supervisor then sends ``Authorization: Bearer <token>`` on every
request to the data API, replacing any value the workload sent.
"""

from __future__ import annotations

import json
import os
import secrets
import subprocess
import threading
import time
from urllib.parse import parse_qs

import jwt

NAME = "spire"
ERRORS = (PermissionError, jwt.PyJWTError)

# The issuer and the verifier are this one process, so a per-start secret works.
ACCESS_TOKEN_SECRET = os.environ.get("ACCESS_TOKEN_SECRET") or secrets.token_hex(32)
ACCESS_TOKEN_AUDIENCE = "sbxid-data-api"
JWT_SVID_AUDIENCE = os.environ.get("JWT_SVID_AUDIENCE", "sbxid-token-endpoint")
SPIFFE_ID_PREFIX = os.environ.get(
    "SPIFFE_ID_PREFIX", "spiffe://openshell.local/openshell/sandbox/"
)
# Prints the SPIRE trust bundle (SPIFFE JWKS format) on stdout.
SPIRE_BUNDLE_CMD = os.environ.get(
    "SPIRE_BUNDLE_CMD",
    "docker exec osid-spire-server /opt/spire/bin/spire-server bundle show -format spiffe",
)

_bundle_lock = threading.Lock()
_bundle_keys: dict[str, jwt.PyJWK] = {}


def _refresh_bundle() -> None:
    output = subprocess.run(
        SPIRE_BUNDLE_CMD.split(), check=True, capture_output=True, text=True
    ).stdout
    keys = {}
    for key in json.loads(output).get("keys", []):
        if key.get("use") == "jwt-svid" and key.get("kid"):
            keys[key["kid"]] = jwt.PyJWK(key)
    with _bundle_lock:
        _bundle_keys.clear()
        _bundle_keys.update(keys)


def _svid_key(kid: str) -> jwt.PyJWK:
    with _bundle_lock:
        key = _bundle_keys.get(kid)
    if key is None:
        _refresh_bundle()
        with _bundle_lock:
            key = _bundle_keys.get(kid)
    if key is None:
        raise PermissionError(f"no SPIRE JWT key for kid {kid}")
    return key


def verify_jwt_svid(assertion: str) -> str:
    """Verify a JWT-SVID against the SPIRE bundle and return its SPIFFE ID."""
    kid = jwt.get_unverified_header(assertion).get("kid", "")
    claims = jwt.decode(
        assertion,
        _svid_key(kid).key,
        algorithms=["RS256", "ES256", "ES384", "PS256"],
        audience=JWT_SVID_AUDIENCE,
        options={"require": ["exp", "sub", "aud"]},
    )
    spiffe_id = claims["sub"]
    if not spiffe_id.startswith(SPIFFE_ID_PREFIX):
        raise PermissionError(f"SPIFFE ID is not an OpenShell sandbox: {spiffe_id}")
    return spiffe_id


def token(body: bytes, log) -> tuple[int, dict]:
    """``POST /token``: exchange a JWT-SVID for an access token."""
    form = {k: v[0] for k, v in parse_qs(body.decode()).items()}
    if form.get("grant_type") != "client_credentials":
        return 400, {"error": "unsupported_grant_type"}
    try:
        spiffe_id = verify_jwt_svid(form.get("client_assertion", ""))
    except (PermissionError, jwt.PyJWTError, subprocess.CalledProcessError) as error:
        log(f"DENY token grant: {error}")
        return 401, {"error": "invalid_client"}
    now = int(time.time())
    access_token = jwt.encode(
        {
            "iss": "sbxid-token-endpoint",
            "sub": spiffe_id,
            "aud": ACCESS_TOKEN_AUDIENCE,
            "sandbox_id": spiffe_id.removeprefix(SPIFFE_ID_PREFIX),
            "scope": form.get("scope", ""),
            "iat": now,
            "exp": now + 300,
        },
        ACCESS_TOKEN_SECRET,
        algorithm="HS256",
    )
    log(f"token issued for {spiffe_id}")
    return 200, {"access_token": access_token, "token_type": "Bearer", "expires_in": 300}


def identify(headers, method: str, path: str) -> dict | None:
    auth = headers.get("authorization", "")
    if not auth.lower().startswith("bearer "):
        return None
    claims = jwt.decode(
        auth[7:].strip(), ACCESS_TOKEN_SECRET, algorithms=["HS256"], audience=ACCESS_TOKEN_AUDIENCE
    )
    return {"sandbox_id": claims["sandbox_id"], "spiffe_id": claims["sub"]}
