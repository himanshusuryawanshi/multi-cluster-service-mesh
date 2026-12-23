"""mesh-echo — platform demo service.

server mode (default): HTTP server that identifies the serving pod, cluster
and application version. GET /hello returns JSON; /healthz returns 200.

client mode (--client <url> <interval>): loop that calls the backend and logs
every response — used by the frontend deployment so evidence accumulates in
container logs.
"""
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

CLUSTER = os.environ.get("CLUSTER_NAME", "unknown")
VERSION = os.environ.get("APP_VERSION", "0.0.0")
POD = os.environ.get("HOSTNAME", "unknown")


def payload():
    return {
        "service": "mesh-echo",
        "cluster": CLUSTER,
        "version": VERSION,
        "pod": POD,
        "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/healthz"):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok")
            return
        if self.path.startswith("/hello"):
            body = json.dumps(payload()).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

    def log_message(self, fmt, *args):
        print(f"[server] {self.address_string()} {fmt % args}", flush=True)


def run_server():
    port = int(os.environ.get("PORT", "8080"))
    print(f"[server] mesh-echo v{VERSION} on {CLUSTER} (pod {POD}) listening :{port}", flush=True)
    HTTPServer(("0.0.0.0", port), Handler).serve_forever()


def run_client(url, interval):
    import urllib.request

    print(f"[client] calling {url} every {interval}s", flush=True)
    while True:
        try:
            with urllib.request.urlopen(f"{url}/hello", timeout=5) as r:
                body = json.loads(r.read().decode())
                print(f"[client] status={r.status} cluster={body.get('cluster')} "
                      f"version={body.get('version')} pod={body.get('pod')}", flush=True)
        except Exception as exc:  # noqa: BLE001 - demo client logs and continues
            print(f"[client] error: {exc}", flush=True)
        time.sleep(interval)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--client":
        run_client(sys.argv[2], float(sys.argv[3]) if len(sys.argv) > 3 else 15)
    else:
        run_server()
