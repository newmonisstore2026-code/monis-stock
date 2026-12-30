#!/usr/bin/env python3
"""
Test-only stand-in for Supabase's HTTP layer (Auth + PostgREST RPC), backed by a REAL
local Postgres running supabase_setup.sql. Lets the PWA be tested end-to-end here.
Not used in production - production talks to real Supabase.
"""
import json
import os
import secrets
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

APP_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "app")
PSQL = ["psql", "-h", "/tmp/pg", "-p", "54329", "-U", "postgres", "-X", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1"]
RPCS = {"void_list", "void_ask", "void_check", "void_decide", "app_bootstrap", "post_movement", "resolve_review", "recent_movements", "report",
        "admin_list_staff", "add_product", "lookup_dispatch", "save_branch", "save_preset", "list_bills", "resolve_difference", "admin_update_staff", "admin_set_password", "admin_save_product", "write_off_returns", "admin_master_reset", "admin_delete_staff", "bag_save", "bag_history", "bag_reset", "daily_production"}


def psql(db, sql, **vars_):
    cmd = PSQL + ["-d", db]
    for k, v in vars_.items():
        cmd += ["-v", f"{k}={v}"]
    p = subprocess.run(cmd, input=sql, capture_output=True, text=True)
    if p.returncode != 0:
        err = p.stderr.strip()
        line = next((l for l in err.splitlines() if "ERROR:" in l), err)
        raise RuntimeError(line.split("ERROR:", 1)[-1].strip())
    lines = [l for l in p.stdout.splitlines() if l.strip()]
    return lines[-1] if lines else ""


class State:
    def __init__(self, db, email_base="owner@gmail.com"):
        self.db = db
        self.email_base = email_base
        self.tokens = {}       # access_token -> (uid, exp)
        self.refresh = {}      # refresh_token -> uid
        self.drop_next_post = 0  # simulate "server saved it, but the reply was lost"
        self.calls = []
        self.lock = threading.Lock()

    def session(self, uid, email):
        at, rt = "at_" + secrets.token_hex(16), "rt_" + secrets.token_hex(16)
        with self.lock:
            self.tokens[at] = (uid, time.time() + 3600)
            self.refresh[rt] = uid
        return {"access_token": at, "token_type": "bearer", "expires_in": 3600,
                "expires_at": int(time.time()) + 3600, "refresh_token": rt,
                "user": {"id": uid, "email": email}}


def make_handler(st: State):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def send(self, code, obj, ctype="application/json"):
            body = obj if isinstance(obj, bytes) else json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(body)

        def body(self):
            n = int(self.headers.get("Content-Length") or 0)
            return json.loads(self.rfile.read(n) or b"{}")

        def do_GET(self):
            path = urlparse(self.path).path
            if path == "/config.js":  # point the app at this server
                origin = f"http://{self.headers['Host']}"
                js = (f'window.NM_CONFIG={{SUPABASE_URL:"{origin}",SUPABASE_KEY:"sb_publishable_test",'
                      f'STAFF_EMAIL_BASE:"{st.email_base}"}};').encode()
                return self.send(200, js, "application/javascript")
            f = os.path.normpath(os.path.join(APP_DIR, path.lstrip("/") or "index.html"))
            if not f.startswith(os.path.normpath(APP_DIR)) or not os.path.isfile(f):
                return self.send(404, b"not found", "text/plain")
            ext = f.rsplit(".", 1)[-1]
            ctype = {"html": "text/html", "js": "application/javascript", "css": "text/css", "png": "image/png",
                     "webmanifest": "application/manifest+json"}.get(ext, "application/octet-stream")
            with open(f, "rb") as fh:
                self.send(200, fh.read(), ctype)

        def do_POST(self):
            u = urlparse(self.path)
            try:
                if u.path == "/auth/v1/signup":
                    b = self.body()
                    try:
                        uid = psql(st.db, """insert into auth.users(email, encrypted_password, raw_user_meta_data)
                            values (:'e', extensions.crypt(:'pw', extensions.gen_salt('bf')), :'m'::jsonb) returning id;""",
                                   e=b["email"], pw=b["password"], m=json.dumps(b.get("data") or {}))
                    except RuntimeError as e:
                        if "duplicate" in str(e):
                            return self.send(422, {"code": 422, "error_code": "user_already_exists", "msg": "User already registered"})
                        raise
                    return self.send(200, st.session(uid, b["email"]))
                if u.path == "/auth/v1/token":
                    g = parse_qs(u.query).get("grant_type", [""])[0]
                    b = self.body()
                    if g == "password":
                        uid = psql(st.db, """select id from auth.users where email = :'e'
                                   and encrypted_password = extensions.crypt(:'pw', encrypted_password);""",
                                   e=b.get("email", ""), pw=b.get("password", ""))
                        if not uid:
                            return self.send(400, {"code": 400, "error_code": "invalid_credentials", "msg": "Invalid login credentials"})
                        return self.send(200, st.session(uid, b["email"]))
                    if g == "refresh_token":
                        uid = st.refresh.pop(b.get("refresh_token"), None)
                        if not uid:
                            return self.send(400, {"error_code": "refresh_token_not_found", "msg": "Invalid Refresh Token"})
                        return self.send(200, st.session(uid, ""))
                if u.path == "/auth/v1/logout":
                    return self.send(204, b"", "text/plain")
                if u.path.startswith("/rest/v1/rpc/"):
                    fn = u.path.rsplit("/", 1)[-1]
                    if fn not in RPCS:
                        return self.send(404, {"message": "function not found"})
                    tok = (self.headers.get("Authorization") or "")[7:]
                    t = st.tokens.get(tok)
                    if not t or t[1] < time.time():
                        return self.send(401, {"code": "PGRST303", "message": "JWT expired"})
                    p = self.body().get("p", {})
                    st.calls.append((fn, t[0], p))
                    try:
                        out = psql(st.db, """\\o /dev/null
begin;
set local role authenticated;
select set_config('request.jwt.claims', :'c', true);
\\o
select public.""" + fn + """(p := :'j'::jsonb)::text;
commit;""", c=json.dumps({"sub": t[0], "role": "authenticated"}), j=json.dumps(p))
                    except RuntimeError as e:
                        return self.send(400, {"code": "P0001", "message": str(e)})
                    if fn == "post_movement" and st.drop_next_post > 0:
                        st.drop_next_post -= 1
                        self.close_connection = True
                        self.connection.shutdown(2)  # saved on server, reply lost on the way
                        return
                    return self.send(200, out.encode())
                return self.send(404, {"message": "not found"})
            except Exception as e:  # pragma: no cover
                return self.send(500, {"message": str(e)})
    return H


def serve(db, port, st=None):
    st = st or State(db)  # pass the same State to "restart" the server and keep sign-ins
    srv = ThreadingHTTPServer(("127.0.0.1", port), make_handler(st))
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, st
