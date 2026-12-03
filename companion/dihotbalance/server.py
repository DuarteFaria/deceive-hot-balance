"""HTTP API: GET or POST /v1/<command> with a JSON object of arguments; GET /v1/profiles lists profiles."""

import hmac
import ipaddress
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from .bridge import Bridge, ModError

MAX_BODY = 64 * 1024
# A browser sends GETs anywhere without asking, so only commands that change nothing answer to GET.
READ_ONLY = {"status", "players", "effects", "weapons", "snapshot", "profiles"}


def make_server(bridge: Bridge, host: str, port: int, token: str | None) -> ThreadingHTTPServer:
    if not token and not ipaddress.ip_address(host).is_loopback:
        raise ValueError("listening beyond this machine needs a --token")

    class Handler(BaseHTTPRequestHandler):
        timeout = 10

        def do_GET(self):
            if not self._authorized():
                return
            if self.path.removeprefix("/v1/") not in READ_ONLY:
                return self._reply(405, {"ok": False, "error": "this command changes the match; use POST"})
            self._handle({})

        def do_POST(self):
            if not self._authorized():
                return
            # Browsers send plain-text POSTs to any address without asking, so a web page could reach a
            # tokenless local API; it can't send JSON without asking first.
            if self.headers.get_content_type() != "application/json":
                return self._reply(415, {"ok": False, "error": "send the arguments as application/json"})
            length = self.headers.get("Content-Length") or "0"
            if not length.isdigit() or int(length) > MAX_BODY:
                return self._reply(413, {"ok": False, "error": f"body must be at most {MAX_BODY} bytes"})
            length = int(length)
            try:
                args = json.loads(self.rfile.read(length) or b"{}")
            except json.JSONDecodeError:
                return self._reply(400, {"ok": False, "error": "body must be JSON"})
            if not isinstance(args, dict):
                return self._reply(400, {"ok": False, "error": "body must be a JSON object"})
            self._handle(args)

        def _authorized(self) -> bool:
            given = self.headers.get("Authorization", "").encode()
            if token and not hmac.compare_digest(given, f"Bearer {token}".encode()):
                self._reply(401, {"ok": False, "error": "missing or wrong token"})
                return False
            return True

        def _handle(self, args: dict):
            if not self.path.startswith("/v1/"):
                return self._reply(404, {"ok": False, "error": "use /v1/<command>"})
            command = self.path.removeprefix("/v1/")
            try:
                result = bridge.profiles() if command == "profiles" else bridge.call(command, **args)
            except ModError as error:
                return self._reply(400, {"ok": False, "error": str(error)})
            self._reply(200, {"ok": True, "result": result})

        def _reply(self, status: int, body: dict):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    return ThreadingHTTPServer((host, port), Handler)
