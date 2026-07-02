"""Minimal exec server for MicroVM mount verification.

GET  /       -> health check
POST /exec   -> body is a shell command; returns rc/stdout/stderr as JSON
"""
import json
import subprocess
from http.server import BaseHTTPRequestHandler, HTTPServer


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self._send(200, {"status": "ok", "path": self.path})

    def do_POST(self):
        if self.path != "/exec":
            self._send(404, {"error": "not found"})
            return
        length = int(self.headers.get("Content-Length", 0))
        cmd = self.rfile.read(length).decode()
        try:
            r = subprocess.run(
                ["/bin/bash", "-c", cmd],
                capture_output=True, text=True, timeout=120,
            )
            self._send(200, {"rc": r.returncode, "stdout": r.stdout, "stderr": r.stderr})
        except subprocess.TimeoutExpired:
            self._send(200, {"rc": -1, "stdout": "", "stderr": "timeout"})

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
