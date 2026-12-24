#!/usr/bin/env python3
"""Stand-in for the GitHub REST API: records every call, answers the runner endpoints."""
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
LOG = sys.argv[1]; MODE = os.environ.get("FAKE_API", "ok")
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body=None):
        self.send_response(code); raw = json.dumps(body).encode() if body is not None else b""
        self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)
    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0); body = json.loads(self.rfile.read(n)) if n else None
        auth = self.headers.get("Authorization", "")
        with open(LOG, "a") as f:
            f.write(json.dumps({"m": self.command, "p": self.path, "auth": auth[:22], "ver": self.headers.get("X-GitHub-Api-Version"), "body": body}) + "\n")
        if self.path.endswith("/generate-jitconfig"):
            if MODE == "fail": return self.reply(500, {"message": "boom"})
            return self.reply(201, {"runner": {"id": 4242, "name": body["name"]}, "encoded_jit_config": "JITCONFIG-FOR-TEST"})
        if self.command == "DELETE": return self.reply(204)
        if self.path.endswith("/access_tokens"): return self.reply(201, {"token": "ghs_installationtoken", "expires_at": "2099-01-01T00:00:00Z"})
        if "/actions/runners?" in self.path:
            return self.reply(200, {"total_count": 2, "runners": [
                {"id": 7, "name": "studio-1-20260101-000000", "status": "offline"},
                {"id": 8, "name": "studio-2-20260101-000000", "status": "offline"},
                {"id": 9, "name": "someone-elses", "status": "offline"}]})
        self.reply(404, {"message": "not found"})
    do_GET = do_POST = do_DELETE = handle_any
HTTPServer(("127.0.0.1", 8099), H).serve_forever()
