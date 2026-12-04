import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "companion"))

from dihotbalance import Bridge, Client, ModError, find_mod_dir  # noqa: E402
from dihotbalance.server import make_server  # noqa: E402


class FakeMod(threading.Thread):
    """Answers requests the way the game-side mod does: echo for "echo", an error for anything else.
    Like the mod, it decodes arguments sent as text (by the panel's server) on their own."""

    def __init__(self, data: Path):
        super().__init__(daemon=True)
        self.data = data
        self.running = True

    def run(self):
        offset = 0
        while self.running:
            with (self.data / "commands.jsonl").open("rb") as file:
                file.seek(offset)
                lines = file.read().splitlines(keepends=True)
            for line in lines:
                offset += len(line)
                request = json.loads(line)
                try:
                    args = json.loads(request["args_text"]) if "args_text" in request else request["args"]
                except ValueError:
                    args = None
                if not isinstance(args, dict):
                    reply = {"rid": request["rid"], "ok": False, "error": "arguments must be a JSON object"}
                elif request["cmd"] == "echo":
                    reply = {"rid": request["rid"], "ok": True, "result": args}
                else:
                    reply = {"rid": request["rid"], "ok": False, "error": "unknown command"}
                with (self.data / "results.jsonl").open("a") as results:
                    results.write(json.dumps(reply) + "\n")
            time.sleep(0.01)


class CompanionTest(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.mod_dir = self.folder / "server" / "ue4ss" / "Mods" / "dihotbalance"
        (self.mod_dir / "Data").mkdir(parents=True)
        (self.mod_dir / "Data" / "commands.jsonl").write_text("")
        (self.folder / "server" / "HotProfiles").mkdir()
        (self.folder / "server" / "HotProfiles" / "glass-cannon.json").write_text("{}")
        self.mod = FakeMod(self.mod_dir / "Data")
        self.mod.start()
        self.addCleanup(setattr, self.mod, "running", False)
        self.bridge = Bridge(self.mod_dir, timeout=2)

    def test_bridge_round_trip(self):
        (self.mod_dir / "Data" / "results.jsonl").write_text("not json\nnull\n")
        self.assertEqual(self.bridge.call("echo", player="SomePlayer", value=200), {"player": "SomePlayer", "value": 200})
        with self.assertRaisesRegex(ModError, "unknown command"):
            self.bridge.call("nope")
        self.assertEqual(self.bridge.profiles(), ["glass-cannon"])

    def test_bridge_times_out_without_the_mod(self):
        self.mod.running = False
        self.mod.join()
        with self.assertRaisesRegex(ModError, "did not answer"):
            Bridge(self.mod_dir, timeout=0.2).call("echo")

    def test_http_api_requires_the_token(self):
        server = make_server(self.bridge, "127.0.0.1", 0, token="secret")
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        url = f"http://127.0.0.1:{server.server_port}"
        self.assertEqual(Client(url, token="secret").echo(all=True), {"all": True})
        with self.assertRaisesRegex(ModError, "wrong token"):
            Client(url, token="guess").echo(all=True)
        with self.assertRaisesRegex(ModError, "wrong token"):
            Client(url).status()
        plain_text = urllib.request.Request(f"{url}/v1/echo", data=b"{}", headers={
            "Authorization": "Bearer secret", "Content-Type": "text/plain"})
        with self.assertRaises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(plain_text)
        with refused.exception:
            self.assertEqual(refused.exception.code, 415)
        get_change = urllib.request.Request(f"{url}/v1/echo", headers={"Authorization": "Bearer secret"})
        with self.assertRaises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(get_change)
        with refused.exception:
            self.assertEqual(refused.exception.code, 405)
        with self.assertRaisesRegex(ValueError, "token"):
            make_server(self.bridge, "0.0.0.0", 0, token=None)

    def test_find_mod_dir_picks_the_briefcase_server_with_the_mod(self):
        settings = self.folder / "Briefcase" / "ServerApp" / "settings.json"
        settings.parent.mkdir(parents=True)
        servers = [{"id": "a", "instanceRoot": str(self.folder / "server")},
                   {"id": "b", "instanceRoot": str(self.folder / "other")}]
        settings.write_text(json.dumps({"servers": servers}))
        with mock.patch.dict(os.environ, {"LOCALAPPDATA": str(self.folder)}):
            self.assertEqual(find_mod_dir(), self.mod_dir)
            self.assertEqual(find_mod_dir(str(self.folder / "server")), self.mod_dir)
            with self.assertRaisesRegex(ModError, "found 0"):
                find_mod_dir("b")


if __name__ == "__main__":
    unittest.main()
