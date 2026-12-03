# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""PROTOTYPE identity from headers signed by the sandbox-identity middleware.

The middleware (``middleware/identity-middleware``) runs as an OpenShell
supervisor middleware. For every request to the data API it overwrites
``x-openshell-sandbox-id``, ``-name``, ``-identity-ts`` and ``-identity-sig``,
signing ``id \\n name \\n ts \\n method \\n path`` with a key it shares with
this service. Whatever the workload sent in those headers is replaced.
"""

from __future__ import annotations

import hashlib
import hmac
import os
import time

NAME = "middleware"
ERRORS = (PermissionError,)
MIDDLEWARE_HMAC_KEY = bytes.fromhex(os.environ["MIDDLEWARE_HMAC_KEY"])
MAX_SIGNATURE_AGE_SECONDS = 60


def signature(sandbox_id: str, sandbox_name: str, ts: str, method: str, path: str) -> str:
    message = "\n".join([sandbox_id, sandbox_name, ts, method, path]).encode()
    return hmac.new(MIDDLEWARE_HMAC_KEY, message, hashlib.sha256).hexdigest()


def identify(headers, method: str, path: str) -> dict | None:
    if "x-openshell-identity-sig" not in headers:
        return None
    sandbox_id = headers.get("x-openshell-sandbox-id", "")
    sandbox_name = headers.get("x-openshell-sandbox-name", "")
    ts = headers.get("x-openshell-identity-ts", "")
    if not ts.isdigit() or abs(time.time() - int(ts)) > MAX_SIGNATURE_AGE_SECONDS:
        raise PermissionError("missing or stale middleware identity timestamp")
    expected = signature(sandbox_id, sandbox_name, ts, method, path)
    if not hmac.compare_digest(expected, headers.get("x-openshell-identity-sig", "")):
        raise PermissionError("bad middleware identity signature")
    return {"sandbox_id": sandbox_id, "sandbox_name": sandbox_name or None}
