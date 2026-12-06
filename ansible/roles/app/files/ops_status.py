#!/usr/bin/env python3
"""ops-status: a tiny status service for the lab server.

Standard library only, so the server needs nothing beyond python3.

  GET /         host name, uptime and load average as JSON
  GET /health   {"status": "ok"} for load balancers and the healthcheck script
  GET /metrics  request counters in Prometheus text format

It listens on 127.0.0.1 only; nginx is the public entry point.
"""

import json
import os
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

START_TIME = time.time()

# Fixed route labels keep metric cardinality bounded: every unknown path is "other",
# so a scanner hitting thousands of URLs cannot create thousands of time series.
ROUTES = ("/", "/health", "/metrics")

_lock = threading.Lock()
_requests = {}  # (route, status code) -> count


def count_request(path, code):
    route = path if path in ROUTES else "other"
    with _lock:
        _requests[(route, code)] = _requests.get((route, code), 0) + 1


def render_metrics():
    lines = [
        "# HELP ops_status_requests_total HTTP requests by route and status code.",
        "# TYPE ops_status_requests_total counter",
    ]
    with _lock:
        for (route, code), value in sorted(_requests.items()):
            lines.append(f'ops_status_requests_total{{route="{route}",code="{code}"}} {value}')
    lines += [
        "# HELP ops_status_start_time_seconds Unix time the service started.",
        "# TYPE ops_status_start_time_seconds gauge",
        f"ops_status_start_time_seconds {START_TIME:.0f}",
    ]
    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    server_version = "ops-status"
    sys_version = ""

    def do_GET(self):  # noqa: N802 (name required by BaseHTTPRequestHandler)
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self._send_json(200, {"status": "ok"})
        elif path == "/":
            self._send_json(
                200,
                {
                    "service": "ops-status",
                    "host": socket.gethostname(),
                    "uptime_seconds": int(time.time() - START_TIME),
                    "load_average": [round(x, 2) for x in os.getloadavg()],
                },
            )
        elif path == "/metrics":
            self._send(200, render_metrics().encode(), "text/plain; version=0.0.4")
        else:
            self._send_json(404, {"error": "not found"})
        count_request(path, self._status)

    def _send_json(self, code, payload):
        self._send(code, json.dumps(payload).encode(), "application/json")

    def _send(self, code, body, content_type):
        self._status = code
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):  # noqa: A002
        # one line per request to stderr; systemd sends it to the journal
        print(f"{self.address_string()} {format % args}", flush=True)


def make_server(host, port):
    return ThreadingHTTPServer((host, port), Handler)


def main():
    host = os.environ.get("OPS_STATUS_HOST", "127.0.0.1")
    port = int(os.environ.get("OPS_STATUS_PORT", "8080"))
    server = make_server(host, port)
    print(f"ops-status listening on {host}:{port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
