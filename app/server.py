#!/usr/bin/env python3
"""Sample service used to exercise the blue/green deploy.

/health is process liveness only. The deploy script gates traffic on it, so it
must stay independent of the database. /ready is the stricter companion.
"""

from __future__ import annotations

import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def payload(path: str) -> tuple[int, dict[str, str]]:
    version = os.environ.get("APP_VERSION", "dev")
    color = os.environ.get("APP_COLOR", "unset")
    if path == "/health":
        return 200, {"status": "ok"}
    if path == "/ready":
        return 200, {"status": "ready"}
    if path == "/version":
        return 200, {"version": version, "color": color}
    if path == "/":
        return 200, {"service": "zero-downtime-deploy", "version": version, "color": color}
    return 404, {"error": "not_found"}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self) -> None:  # noqa: N802
        path = self.path.split("?", 1)[0]
        status, body = payload(path)
        encoded = json.dumps(body).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def log_message(self, fmt: str, *args: object) -> None:
        return


def make_server(host: str = "0.0.0.0", port: int = 8080) -> ThreadingHTTPServer:
    return ThreadingHTTPServer((host, port), Handler)


def main() -> None:
    port = int(os.environ.get("PORT", "8080"))
    server = make_server("0.0.0.0", port)
    print(f"listening on {port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
