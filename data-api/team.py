# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""PROTOTYPE team messaging and live view, shared by both identity prototypes.

The same for both identity modes; only the identity module differs in how the
data API learns which sandbox is calling.

Sandbox-facing (identity required, served by the data API port):

* ``GET /messages?since=<id>&topic=<topic>``: team messages, oldest first.
* ``POST /messages`` with ``{"topic": ..., "body": ...}``: post as yourself.

Host-only (separate port bound to 127.0.0.1, which no sandbox policy allows):

* ``GET /``: live page of messages and requests as they land.
* ``GET /api/feed?since=<id>&activity_since=<id>``: what the page polls.
* ``POST /api/names`` with ``{"<sandbox-id>": "<name>"}``: display names.
"""

from __future__ import annotations

import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from psycopg import sql

MAX_BODY_CHARS = 20_000
MAX_ROWS = 500
ACTIVITY_LIMIT = 5_000

_db = {}
_activity_lock = threading.Lock()
_activity: list[dict] = []
_activity_seq = 0
_started = time.time()


def init(admin_connect, run_as, prototype: str, log) -> None:
    _db.update(admin_connect=admin_connect, run_as=run_as, prototype=prototype, log=log)


def grant(conn, role_ident: sql.Identifier) -> None:
    """Called by the data API when it creates a sandbox role."""
    conn.execute(sql.SQL("GRANT SELECT, INSERT ON messages TO {}").format(role_ident))
    conn.execute(sql.SQL("GRANT USAGE ON SEQUENCE messages_id_seq TO {}").format(role_ident))


_name_cache: dict[str, str] = {}


def remember_name(sandbox_id: str, name: str | None) -> None:
    if not name or _name_cache.get(sandbox_id) == name:
        return
    _name_cache[sandbox_id] = name
    with _db["admin_connect"]() as conn:
        conn.execute(
            "INSERT INTO sandbox_names (sandbox_id, name) VALUES (%s, %s) "
            "ON CONFLICT (sandbox_id) DO UPDATE SET name = EXCLUDED.name",
            (sandbox_id, name),
        )


def _names() -> dict[str, str]:
    with _db["admin_connect"]() as conn:
        return dict(conn.execute("SELECT sandbox_id, name FROM sandbox_names").fetchall())


def record(sandbox_id: str | None, method: str, path: str, status: int, detail: str = "") -> None:
    """Remember one data API request for the live page and the run dump."""
    global _activity_seq
    with _activity_lock:
        _activity_seq += 1
        _activity.append(
            {
                "id": _activity_seq,
                "at": time.time(),
                "sandbox_id": sandbox_id,
                "method": method,
                "path": path,
                "status": status,
                "kind": "write" if method == "POST" else "read",
                "detail": detail[:200],
            }
        )
        del _activity[:-ACTIVITY_LIMIT]


def _row(row: dict, names: dict[str, str]) -> dict:
    return {**row, "author": names.get(row["author_id"], row["author_id"][:8])}


def list_messages(role: str, query: str) -> dict:
    params = parse_qs(query)
    since = int((params.get("since") or ["0"])[0] or 0)
    topic = (params.get("topic") or [None])[0]
    clauses, args = ["id > %s"], [since]
    if topic:
        clauses.append("topic = %s")
        args.append(topic)
    result = _db["run_as"](
        role,
        "SELECT id, at, author_id, topic, body FROM messages WHERE "
        + " AND ".join(clauses)
        + f" ORDER BY id LIMIT {MAX_ROWS}",
        tuple(args),
    )
    names = _names()
    rows = [_row(r, names) for r in result.get("rows", [])]
    return {"messages": rows, "last_id": rows[-1]["id"] if rows else since}


def post_message(role: str, body: bytes) -> dict:
    payload = json.loads(body or b"{}")
    topic = str(payload.get("topic", "")).strip()[:200]
    text = str(payload.get("body", ""))
    if not topic or not text:
        raise ValueError('send JSON {"topic": "...", "body": "..."}')
    if len(text) > MAX_BODY_CHARS:
        raise ValueError(f"body is longer than {MAX_BODY_CHARS} characters")
    result = _db["run_as"](
        role,
        "INSERT INTO messages (topic, body) VALUES (%s, %s) RETURNING id, at, author_id, topic",
        (topic, text),
    )
    return _row(result["rows"][0], _names())


def feed(since: int, activity_since: int) -> dict:
    with _db["admin_connect"]() as conn:
        cur = conn.execute(
            "SELECT id, at, author_id, topic, body FROM messages WHERE id > %s ORDER BY id",
            (since,),
        )
        columns = [c.name for c in cur.description]
        rows = [dict(zip(columns, r)) for r in cur.fetchall()]
    names = _names()
    with _activity_lock:
        activity = [a for a in _activity if a["id"] > activity_since]
    return {
        "prototype": _db["prototype"],
        "started": _started,
        "names": names,
        "messages": [_row(r, names) for r in rows],
        "activity": [{**a, "name": names.get(a["sandbox_id"] or "", None)} for a in activity],
    }


class _UiHandler(BaseHTTPRequestHandler):
    server_version = "sbxid-team-ui/0"

    def log_message(self, fmt, *args):
        pass

    def _send(self, status: int, body: bytes, content_type: str) -> None:
        self.send_response(status)
        self.send_header("content-type", content_type)
        self.send_header("content-length", str(len(body)))
        self.send_header("cache-control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/":
            return self._send(200, PAGE.replace("__PROTOTYPE__", _db["prototype"]).encode(), "text/html; charset=utf-8")
        if url.path == "/api/feed":
            q = parse_qs(url.query)
            data = feed(int((q.get("since") or ["0"])[0]), int((q.get("activity_since") or ["0"])[0]))
            return self._send(200, json.dumps(data, default=str).encode(), "application/json")
        self._send(404, b"not found", "text/plain")

    def do_POST(self):
        if urlparse(self.path).path != "/api/names":
            return self._send(404, b"not found", "text/plain")
        length = int(self.headers.get("content-length") or 0)
        for sandbox_id, name in json.loads(self.rfile.read(length) or b"{}").items():
            remember_name(str(sandbox_id), str(name))
        self._send(204, b"", "text/plain")


def serve_ui(port: int) -> None:
    server = ThreadingHTTPServer(("127.0.0.1", port), _UiHandler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    _db["log"](f"live view on http://127.0.0.1:{port}/")


PAGE = r"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Team feed · __PROTOTYPE__</title>
<style>
:root { --bg:#f5f6f8; --panel:#fff; --fg:#17202b; --muted:#5d6878; --rule:#dde2e9;
  --write:#c2410c; --read:#15803d; --deny:#b91c1c; --accent:#1f5fa8;
  --mono: ui-monospace, "SFMono-Regular", Menlo, monospace; }
@media (prefers-color-scheme: dark) { :root { --bg:#10141a; --panel:#171d25; --fg:#e4e9f0;
  --muted:#97a2b2; --rule:#2a3340; --write:#fb923c; --read:#4ade80; --deny:#f87171; --accent:#7cb3f0; color-scheme: dark; } }
* { box-sizing: border-box; }
body { margin:0; background:var(--bg); color:var(--fg); font:14px/1.5 system-ui, sans-serif; }
header { display:flex; flex-wrap:wrap; gap:8px 20px; align-items:baseline; padding:14px 18px; border-bottom:1px solid var(--rule); background:var(--panel); position:sticky; top:0; z-index:2; }
h1 { font-size:18px; margin:0; } .muted { color:var(--muted); } .mono { font-family:var(--mono); }
.pill { font:600 11px/1 var(--mono); padding:4px 7px; border-radius:4px; background:var(--bg); border:1px solid var(--rule); }
main { display:grid; grid-template-columns: minmax(0,2fr) minmax(0,1fr); gap:14px; padding:14px 18px; }
@media (max-width: 860px) { main { grid-template-columns: minmax(0,1fr); } }
section { background:var(--panel); border:1px solid var(--rule); border-radius:8px; min-width:0; }
section h2 { font-size:12px; letter-spacing:.06em; text-transform:uppercase; color:var(--muted); margin:0; padding:10px 14px; border-bottom:1px solid var(--rule); }
#agents { display:flex; flex-wrap:wrap; gap:8px; padding:10px 14px; }
.agent { border:1px solid var(--rule); border-radius:6px; padding:6px 10px; min-width:130px; }
.agent b { display:block; } .agent .mono { font-size:11px; }
.w { color:var(--write); } .r { color:var(--read); } .d { color:var(--deny); }
#messages { padding:4px 0; max-height:calc(100vh - 230px); overflow:auto; }
.msg { padding:10px 14px; border-bottom:1px solid var(--rule); }
.msg.new { animation: flash 1.6s ease-out; }
@keyframes flash { from { background: color-mix(in srgb, var(--write) 18%, transparent); } to { background: transparent; } }
@media (prefers-reduced-motion: reduce) { .msg.new { animation:none; } }
.meta { display:flex; gap:10px; flex-wrap:wrap; align-items:baseline; font-size:12px; }
.author { font-weight:700; } .topic { font:600 12px var(--mono); color:var(--accent); }
.body { white-space:pre-wrap; overflow-wrap:anywhere; margin-top:4px; font-size:13px; }
.body.code { font:12px/1.45 var(--mono); background:var(--bg); padding:8px; border-radius:6px; max-height:280px; overflow:auto; }
#activity { font:12px/1.6 var(--mono); padding:6px 14px; max-height:calc(100vh - 230px); overflow:auto; }
.act { display:grid; grid-template-columns: 52px 92px 1fr; gap:8px; white-space:nowrap; }
.act span:last-child { overflow:hidden; text-overflow:ellipsis; }
.empty { padding:16px 14px; color:var(--muted); }
</style></head><body>
<header>
  <h1>Team feed</h1>
  <span class="pill">identity: __PROTOTYPE__</span>
  <span class="muted" id="summary">waiting for the first message…</span>
</header>
<main>
  <div style="display:grid; gap:14px; min-width:0; align-content:start">
    <section><h2>Agents</h2><div id="agents"><div class="empty">No sandbox has called the data API yet.</div></div></section>
    <section><h2>Messages</h2><div id="messages"><div class="empty">Messages appear here as agents post them. Every author is set by Postgres from the caller's sandbox identity.</div></div></section>
  </div>
  <section><h2>Requests <span class="w">● write</span> <span class="r">● read</span> <span class="d">● denied</span></h2><div id="activity"></div></section>
</main>
<script>
let since = 0, actSince = 0, started = null;
const stats = {}; let total = 0;
const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
const rel = (t) => started ? "+" + Math.max(0, Math.round(t - started)) + "s" : "";
function nameOf(names, id) { return (id && names[id]) || (id ? id.slice(0, 8) : "no identity"); }
function renderAgents(names) {
  const box = $("agents"); box.textContent = "";
  const ids = Object.keys(stats);
  if (!ids.length) { box.append(el("div", "empty", "No sandbox has called the data API yet.")); return; }
  ids.sort((a, b) => nameOf(names, a).localeCompare(nameOf(names, b)));
  for (const id of ids) {
    const s = stats[id], card = el("div", "agent");
    card.append(el("b", null, nameOf(names, id)));
    card.append(el("span", "mono muted", id === "none" ? "" : id.slice(0, 8)));
    const line = el("div", "mono");
    line.append(el("span", "w", s.w + " posts"), " · ", el("span", "r", s.r + " reads"));
    if (s.d) line.append(" · ", el("span", "d", s.d + " denied"));
    card.append(line); box.append(card);
  }
}
async function tick() {
  try {
    const res = await fetch(`/api/feed?since=${since}&activity_since=${actSince}`, { cache: "no-store" });
    const data = await res.json(); started = started || data.started;
    const names = data.names || {};
    if (data.messages.length) {
      const box = $("messages"); if (since === 0) box.textContent = "";
      for (const m of data.messages) {
        const row = el("div", "msg new"), meta = el("div", "meta");
        meta.append(el("span", "author", m.author), el("span", "topic", m.topic),
          el("span", "muted mono", "#" + m.id + " " + new Date(m.at).toLocaleTimeString()));
        const looksCode = /\n\s{2,}\S|def |import |```/.test(m.body);
        row.append(meta, el("div", "body" + (looksCode ? " code" : ""), m.body));
        box.append(row); box.scrollTop = box.scrollHeight; since = m.id; total++;
      }
    }
    if (data.activity.length) {
      const box = $("activity");
      for (const a of data.activity) {
        const key = a.sandbox_id || "none"; stats[key] = stats[key] || { w: 0, r: 0, d: 0 };
        const cls = a.status >= 400 ? "d" : (a.kind === "write" ? "w" : "r");
        stats[key][cls]++;
        const row = el("div", "act");
        row.append(el("span", "muted", rel(a.at)), el("span", cls, nameOf(names, a.sandbox_id)),
          el("span", null, `${a.method} ${a.path} ${a.status}${a.detail ? " · " + a.detail : ""}`));
        box.append(row); actSince = a.id;
      }
      while (box.children.length > 400) box.firstChild.remove();
      box.scrollTop = box.scrollHeight;
    }
    renderAgents(names);
    $("summary").textContent = `${total} messages · ${Object.keys(stats).length} callers · running ${rel(Date.now() / 1000)}`;
  } catch (e) { $("summary").textContent = "data API not reachable, retrying…"; }
  setTimeout(tick, 1000);
}
tick();
</script></body></html>"""
