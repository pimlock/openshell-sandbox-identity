# /// script
# requires-python = ">=3.11"
# dependencies = ["psycopg[binary]>=3.2", "pyjwt[crypto]>=2.9"]
# ///
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""PROTOTYPE data API in front of Postgres. Throwaway; not a security control.

Turns an OpenShell sandbox identity carried on an HTTP request into a
per-sandbox Postgres login role, then runs the request as that role.

    uv run data_api.py --identity spire|middleware

The identity module decides how the caller is recognized; everything else is
the same for both:

* ``identity_spire``: ``Authorization: Bearer <token>``, a token this service
  issued at ``POST /token`` in exchange for the sandbox's SPIFFE JWT-SVID.
* ``identity_middleware``: ``x-openshell-sandbox-*`` headers signed by the
  sandbox-identity supervisor middleware with a key this service shares.

Sandbox-facing routes: ``/whoami``, ``GET``/``POST /notes`` (private to each
sandbox), ``GET``/``POST /messages`` (the team board, see ``team.py``), and
``POST /sql`` (arbitrary SQL as the sandbox's role). Requests without an
identity are rejected. The sandbox never sees a token, key, or password.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import importlib
import json
import os
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import psycopg
from psycopg import sql

import team

PORT = int(os.environ.get("PORT", "19490"))
UI_PORT = int(os.environ.get("UI_PORT", "19590"))
PG_HOST = os.environ.get("PG_HOST", "127.0.0.1")
PG_PORT = int(os.environ.get("PG_PORT", "56432"))
PG_DB = os.environ.get("PG_DB", "sbxid")
PG_ADMIN_USER = os.environ.get("PG_ADMIN_USER", "sbxid")
PG_ADMIN_PASSWORD = os.environ.get("PG_ADMIN_PASSWORD", "sbxid")
ROLE_PASSWORD_SECRET = os.environ["ROLE_PASSWORD_SECRET"].encode()
SANDBOX_ID_RE = re.compile(r"^[A-Za-z0-9-]{1,59}$")

IDENTITY = None  # the identity module, chosen by --identity
_role_lock = threading.Lock()
_known_roles: set[str] = set()


def log(message: str) -> None:
    print(f"data-api {time.strftime('%H:%M:%S')} {message}", flush=True)


# --------------------------------------------------------------------------
# Postgres: sandbox id -> per-sandbox login role
# --------------------------------------------------------------------------


def admin_connect() -> psycopg.Connection:
    return psycopg.connect(
        host=PG_HOST,
        port=PG_PORT,
        dbname=PG_DB,
        user=PG_ADMIN_USER,
        password=PG_ADMIN_PASSWORD,
        autocommit=True,
    )


def role_password(role: str) -> str:
    return hmac.new(ROLE_PASSWORD_SECRET, role.encode(), hashlib.sha256).hexdigest()


def ensure_role(identity: dict) -> str:
    sandbox_id = identity["sandbox_id"]
    if not SANDBOX_ID_RE.match(sandbox_id):
        raise PermissionError(f"unexpected sandbox id {sandbox_id!r}")
    role = f"sbx_{sandbox_id}"
    with admin_connect() as conn:
        with _role_lock:
            if role not in _known_roles:
                exists = conn.execute(
                    "SELECT 1 FROM pg_roles WHERE rolname = %s", (role,)
                ).fetchone()
                if not exists:
                    ident = sql.Identifier(role)
                    conn.execute(
                        sql.SQL("CREATE ROLE {} LOGIN PASSWORD {} NOINHERIT").format(
                            ident, sql.Literal(role_password(role))
                        )
                    )
                    conn.execute(
                        sql.SQL("GRANT SELECT, INSERT, DELETE ON notes TO {}").format(ident)
                    )
                    conn.execute(
                        sql.SQL("GRANT USAGE ON SEQUENCE notes_id_seq TO {}").format(ident)
                    )
                    team.grant(conn, ident)
                    log(f"created Postgres role {role}")
                _known_roles.add(role)
        conn.execute(
            """
            INSERT INTO sandboxes (db_role, sandbox_id, identity)
            VALUES (%s, %s, %s)
            ON CONFLICT (db_role) DO UPDATE SET last_seen = now()
            """,
            (role, sandbox_id, identity.get("spiffe_id") or IDENTITY.NAME),
        )
    return role


def sandbox_connect(role: str) -> psycopg.Connection:
    return psycopg.connect(
        host=PG_HOST,
        port=PG_PORT,
        dbname=PG_DB,
        user=role,
        password=role_password(role),
        autocommit=True,
        options="-c statement_timeout=5000",
    )


def run_as(role: str, query: str, params=()) -> dict:
    with sandbox_connect(role) as conn, conn.cursor() as cur:
        cur.execute(query, params)
        if cur.description is None:
            return {"rowcount": cur.rowcount}
        columns = [column.name for column in cur.description]
        rows = [dict(zip(columns, row)) for row in cur.fetchall()]
        return {"columns": columns, "rows": rows}


# --------------------------------------------------------------------------
# HTTP
# --------------------------------------------------------------------------


class Handler(BaseHTTPRequestHandler):
    server_version = "sbxid-data-api/0"

    def log_message(self, fmt, *args):  # quiet default access log
        pass

    def _send(self, status: int, body: dict) -> None:
        if self._path() not in ("/healthz", "/token"):
            team.record(
                getattr(self, "_sandbox_id", None),
                self.command,
                self._path(),
                status,
                getattr(self, "_detail", ""),
            )
        payload = json.dumps(body, default=str, indent=2).encode() + b"\n"
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def _body(self) -> bytes:
        length = int(self.headers.get("content-length") or 0)
        return self.rfile.read(length) if length else b""

    def _path(self) -> str:
        return self.path.split("?", 1)[0]

    def _handle(self) -> None:
        path = self._path()
        if path == "/healthz":
            return self._send(200, {"ok": True, "identity": IDENTITY.NAME})
        if self.command == "POST" and path == "/token" and hasattr(IDENTITY, "token"):
            status, body = IDENTITY.token(self._body(), log)
            return self._send(status, body)

        try:
            identity = IDENTITY.identify(self.headers, self.command, path)
            if identity is None:
                raise PermissionError("no sandbox identity on request")
            role = ensure_role(identity)
        except IDENTITY.ERRORS as error:
            log(f"DENY {self.command} {path}: {error}")
            self._detail = str(error)
            return self._send(401, {"error": "unauthenticated", "detail": str(error)})

        self._sandbox_id = identity["sandbox_id"]
        team.remember_name(identity["sandbox_id"], identity.get("sandbox_name"))
        log(f"sandbox={identity['sandbox_id']} role={role} {self.command} {path}")
        try:
            query = self.path.split("?", 1)[1] if "?" in self.path else ""
            if self.command == "GET" and path == "/whoami":
                return self._send(200, {**identity, "db_role": role})
            if self.command == "GET" and path == "/messages":
                return self._send(200, team.list_messages(role, query))
            if self.command == "POST" and path == "/messages":
                return self._send(201, team.post_message(role, self._body()))
            if self.command == "GET" and path == "/notes":
                return self._send(200, run_as(role, "SELECT * FROM notes ORDER BY id"))
            if self.command == "POST" and path == "/notes":
                note = json.loads(self._body() or b"{}")
                return self._send(
                    201,
                    run_as(
                        role,
                        "INSERT INTO notes (body) VALUES (%s) RETURNING *",
                        (note.get("body", ""),),
                    ),
                )
            if self.command == "POST" and path == "/sql":
                statement = json.loads(self._body() or b"{}").get("sql", "")
                return self._send(200, run_as(role, statement))
        except ValueError as error:
            self._detail = str(error)
            return self._send(400, {"error": "bad_request", "detail": str(error)})
        except psycopg.Error as error:
            self._detail = str(error).strip().splitlines()[0]
            return self._send(400, {"error": "sql_error", "detail": str(error).strip()})
        return self._send(404, {"error": "not_found"})

    do_GET = _handle
    do_POST = _handle


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--identity", choices=["spire", "middleware"], required=True)
    args = parser.parse_args()
    IDENTITY = importlib.import_module(f"identity_{args.identity}")
    team.init(admin_connect, run_as, IDENTITY.NAME, log)
    team.serve_ui(UI_PORT)
    log(f"identity={IDENTITY.NAME}; listening on 0.0.0.0:{PORT}")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
