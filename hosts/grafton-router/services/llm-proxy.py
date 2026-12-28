#!/usr/bin/env python3
"""Authenticated, single-model public facade for the Strata LLM endpoint.

nginx terminates TLS for llm.chrisdell.info and forwards to this loopback
service. The service forwards to llm.ai.chrisdell.info over HTTPS. It is
deliberately stdlib-only so the router does not need a Python environment or
third-party packages.
"""

import hmac
import http.client
import json
import os
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

UPSTREAM_HOST = os.environ.get("LLM_PROXY_UPSTREAM", "llm.ai.chrisdell.info")
credentials_dir = os.environ.get("CREDENTIALS_DIRECTORY")
key_file = os.environ.get("LLM_PROXY_API_KEY_FILE")
if credentials_dir:
    key_file = os.path.join(credentials_dir, "llm_proxy_api_key")
if key_file:
    with open(key_file, encoding="utf-8") as secret:
        API_KEY = secret.read().strip()
else:
    API_KEY = os.environ.get("LLM_PROXY_API_KEY", "")
MODEL = "r9700-current"
LISTEN_PORT = int(os.environ.get("LLM_PROXY_PORT", "18080"))
MAX_BODY = 32 * 1024 * 1024
MODEL_BODY_PATHS = {
    "/v1/chat/completions",
    "/v1/completions",
    "/v1/messages",
    "/v1/responses",
    "/v1/embeddings",
}
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
}

if not API_KEY:
    print("LLM_PROXY_API_KEY is required", file=sys.stderr)
    raise SystemExit(2)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "llm-proxy"
    sys_version = ""

    def log_message(self, fmt, *args):
        # Keep request logging useful without logging headers or bodies.
        super().log_message(fmt, *args)

    def _json_response(self, status, payload):
        body = json.dumps(payload, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def _authorized(self):
        supplied = self.headers.get("Authorization", "")
        expected = "Bearer " + API_KEY
        if hmac.compare_digest(supplied, expected):
            return True
        body = json.dumps(
            {"error": {"message": "invalid API key", "type": "authentication_error"}},
            separators=(",", ":"),
        ).encode()
        self.send_response(401)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("WWW-Authenticate", "Bearer")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True
        return False

    def _read_body(self):
        if self.headers.get("Transfer-Encoding"):
            self._json_response(411, {"error": {"message": "chunked requests are not supported"}})
            return None
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self._json_response(411, {"error": {"message": "Content-Length is required"}})
            return None
        if length < 0 or length > MAX_BODY:
            self._json_response(413, {"error": {"message": "request body too large"}})
            return None
        return self.rfile.read(length)

    def _upstream(self, method, body=None):
        headers = {}
        for name, value in self.headers.items():
            lower = name.lower()
            if lower in HOP_BY_HOP or lower in {
                "authorization",
                "content-length",
                "host",
                "accept-encoding",
            }:
                continue
            headers[name] = value
        headers["Host"] = UPSTREAM_HOST
        headers["Authorization"] = "Bearer " + API_KEY
        headers["Connection"] = "close"
        if body is not None:
            headers["Content-Length"] = str(len(body))

        connection = http.client.HTTPSConnection(
            UPSTREAM_HOST,
            443,
            timeout=3600,
            context=ssl.create_default_context(),
        )
        connection.request(method, self.path, body=body, headers=headers)
        return connection, connection.getresponse()

    def _relay(self, connection, response, body=None):
        try:
            self.send_response(response.status, response.reason)
            for name, value in response.getheaders():
                lower = name.lower()
                if lower in HOP_BY_HOP or lower in {"content-length", "date", "server"}:
                    continue
                self.send_header(name, value)
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True

            # read1 returns available response data without waiting to fill a
            # large buffer, which is important for SSE/chat streams.
            while True:
                chunk = response.read1(64 * 1024)
                if not chunk:
                    break
                self.wfile.write(("%X\r\n" % len(chunk)).encode())
                self.wfile.write(chunk)
                self.wfile.write(b"\r\n")
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            connection.close()

    def _models(self):
        connection = None
        try:
            connection, response = self._upstream("GET")
            if response.status != 200:
                self._relay(connection, response)
                return
            raw = response.read()
            connection.close()
            connection = None
            payload = json.loads(raw)
            payload["data"] = [
                item for item in payload.get("data", []) if item.get("id") == MODEL
            ]
            # Keep the public contract even if the upstream alias disappears.
            if not payload["data"]:
                payload["data"] = [{"id": MODEL, "object": "model"}]
            body = json.dumps(payload, separators=(",", ":")).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            self.close_connection = True
        except (OSError, ValueError, http.client.HTTPException) as error:
            self._json_response(502, {"error": {"message": str(error)}})
        finally:
            if connection is not None:
                connection.close()

    def _forward(self, body=None):
        connection = None
        try:
            connection, response = self._upstream(self.command, body)
            self._relay(connection, response, body)
            connection = None
        except (OSError, http.client.HTTPException) as error:
            self._json_response(502, {"error": {"message": str(error)}})
        finally:
            if connection is not None:
                connection.close()

    def do_GET(self):
        if not self._authorized():
            return
        path = urlsplit(self.path).path
        if path == "/health":
            self._json_response(200, {"status": "ok"})
        elif path == "/v1/models":
            self._models()
        else:
            # Do not expose Strata's management/status/metrics endpoints through
            # the public, single-model facade.
            self._json_response(404, {"error": {"message": "not found"}})

    def do_POST(self):
        if not self._authorized():
            return
        path = urlsplit(self.path).path
        if path not in MODEL_BODY_PATHS:
            self._json_response(404, {"error": {"message": "not found"}})
            return
        body = self._read_body()
        if body is None:
            return
        if path in MODEL_BODY_PATHS:
            try:
                payload = json.loads(body)
            except (UnicodeDecodeError, json.JSONDecodeError):
                self._json_response(400, {"error": {"message": "invalid JSON body"}})
                return
            if not isinstance(payload, dict):
                self._json_response(400, {"error": {"message": "JSON body must be an object"}})
                return
            requested = payload.get("model", MODEL)
            if requested != MODEL:
                self._json_response(
                    400,
                    {"error": {"message": "only r9700-current is available", "model": requested}},
                )
                return
            payload["model"] = MODEL
            body = json.dumps(payload, separators=(",", ":")).encode()
        self._forward(body)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", LISTEN_PORT), Handler)
    server.daemon_threads = True
    server.serve_forever()
