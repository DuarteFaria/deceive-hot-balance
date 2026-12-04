"""Python client for the HTTP API: the panel's in the game server, or `dihotbalance serve`.

    client = Client()  # the panel API in the game server; Client(url, token="...") for `dihotbalance serve`
    client.players()
    client.effect(player="SomePlayer", stat="max_health", value=200, duration=60)

Every attribute is a command; keyword arguments are its arguments (see README.md).
"""

import json
import urllib.error
import urllib.request

from .bridge import ModError


class Client:
    def __init__(self, url: str = "http://127.0.0.1:8790", token: str | None = None, timeout: float = 15):
        self.url = url.rstrip("/")
        self.token = token
        self.timeout = timeout

    def call(self, command: str, **args):
        request = urllib.request.Request(
            f"{self.url}/v1/{command}",
            data=json.dumps(args).encode(),
            headers={"Content-Type": "application/json"} | ({"Authorization": f"Bearer {self.token}"} if self.token else {}),
        )
        try:
            with urllib.request.urlopen(request, timeout=self.timeout) as response:
                return json.load(response)["result"]
        except urllib.error.HTTPError as error:
            with error:
                raise ModError(json.load(error).get("error", str(error))) from None

    def __getattr__(self, command: str):
        if command.startswith("_"):
            raise AttributeError(command)
        return lambda **args: self.call(command, **args)
