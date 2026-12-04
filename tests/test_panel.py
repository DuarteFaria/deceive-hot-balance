import ctypes
import http.client
import json
import shutil
import socket
import sys
import tempfile
import time
import unittest
from pathlib import Path

from test_companion import FakeMod

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "companion"))

from dihotbalance import Client, ModError  # noqa: E402

DLL = Path(__file__).resolve().parent.parent / "mod" / "ue4ss" / "Mods" / "dihotbalance" / "dlls" / "main.dll"


def port_open() -> bool:
    with socket.socket() as probe:
        return probe.connect_ex(("127.0.0.1", 8790)) == 0


@unittest.skipUnless(sys.platform == "win32" and DLL.exists(), "needs main.dll built from native/main.c")
class PanelTest(unittest.TestCase):
    """Loads main.dll the way UE4SS does and talks to its server. It stays loaded for the rest of the run."""

    @classmethod
    def setUpClass(cls):
        if port_open():
            raise unittest.SkipTest("something already listens on 127.0.0.1:8790")
        instance = Path(tempfile.mkdtemp())
        (instance / "HotProfiles").mkdir()
        for name in ("tournament", "glass-cannon"):
            (instance / "HotProfiles" / f"{name}.json").write_text("{}")
        (instance / "CommunityBalanceProfile.json").write_text('{"profileName": "Running"}')
        cls.profiles = instance / "HotProfiles"
        mod_dir = instance / "ue4ss" / "Mods" / "dihotbalance"
        (mod_dir / "dlls").mkdir(parents=True)
        (mod_dir / "Data").mkdir()
        (mod_dir / "Data" / "commands.jsonl").write_text("")
        (mod_dir / "Data" / "config.json").write_text('{"openPanel": false}')
        shutil.copy(DLL, mod_dir / "dlls" / "main.dll")
        cls.mod = FakeMod(mod_dir / "Data")
        cls.mod.start()
        ctypes.WinDLL(str(mod_dir / "dlls" / "main.dll"))
        deadline = time.monotonic() + 5
        while not port_open() and time.monotonic() < deadline:
            time.sleep(0.05)

    @classmethod
    def tearDownClass(cls):
        cls.mod.running = False

    def request(self, method, path, body=None, **headers):
        connection = http.client.HTTPConnection("127.0.0.1", 8790, timeout=15)
        connection.request(method, path, body, headers)
        response = connection.getresponse()
        return response.status, response.getheader("Content-Type"), response.read()

    def test_serves_the_panel(self):
        status, kind, page = self.request("GET", "/")
        self.assertEqual((status, kind), (200, "text/html; charset=utf-8"))
        self.assertIn(b"<title>Hot Balance</title>", page)
        self.assertEqual(self.request("GET", "/ping")[0], 200)

    def test_forwards_commands_to_the_mod_like_the_companion(self):
        client = Client("http://127.0.0.1:8790")
        self.assertEqual(client.echo(player="Some Player", value=200), {"player": "Some Player", "value": 200})
        with self.assertRaisesRegex(ModError, "unknown command"):
            client.nope()
        status, _, reply = self.request("POST", "/v1/echo", b'{\n  "all": true\n}', **{"Content-Type": "application/json"})
        self.assertEqual((status, json.loads(reply)["result"]), (200, {"all": True}))
        status, _, reply = self.request("GET", "/v1/status")
        self.assertEqual((status, json.loads(reply)["error"]), (400, "unknown command"))
        status, _, reply = self.request("POST", "/v1/echo", b'{},"cmd":"hop","args":{}', **{"Content-Type": "application/json"})
        self.assertEqual((status, json.loads(reply)["error"]), (400, "arguments must be a JSON object"))

    def test_manages_hot_profiles(self):
        json_body = {"Content-Type": "application/json"}
        status, _, reply = self.request("GET", "/v1/profiles")
        self.assertEqual((status, json.loads(reply)["result"]), (200, ["glass-cannon", "tournament"]))
        self.assertEqual(self.request("GET", "/profiles/@current")[2], b'{"profileName": "Running"}')

        self.assertEqual(self.request("POST", "/profiles/mine", b'{"overrides": []}', **json_body)[0], 200)
        self.assertEqual(self.request("GET", "/profiles/mine")[2], b'{"overrides": []}')
        self.assertEqual(self.request("POST", "/profiles/mine/rename/tournament", b"{}", **json_body)[0], 409)
        self.assertEqual(self.request("POST", "/profiles/mine/rename/ours", b"{}", **json_body)[0], 200)
        self.assertEqual(self.request("POST", "/profiles/ours/delete", b"{}", **json_body)[0], 200)
        self.assertEqual(sorted(p.stem for p in self.profiles.glob("*")), ["glass-cannon", "tournament"])

        for method, path, body in [("GET", "/profiles/..", None), ("POST", "/profiles/a.b", b"{}"),
                                   ("POST", "/profiles/x/rename/..", b"{}"), ("POST", "/profiles/x", b"[]")]:
            with self.subTest(path=path):
                self.assertEqual(self.request(method, path, body, **json_body)[0], 400 if "rename" not in path else 404)

    def test_refuses_what_a_web_page_could_send(self):
        json_body = {"Content-Type": "application/json"}
        cases = [
            (405, "GET", "/v1/echo", None, {}),
            (415, "POST", "/v1/echo", b"{}", {"Content-Type": "text/plain"}),
            (403, "GET", "/", None, {"Host": "evil.example:8790"}),
            (400, "POST", "/v1/echo", b"[1]", json_body),
            (404, "POST", '/v1/echo","cmd":"hop', b"{}", json_body),
        ]
        for status, method, path, body, headers in cases:
            with self.subTest(status=status):
                self.assertEqual(self.request(method, path, body, **headers)[0], status)


if __name__ == "__main__":
    unittest.main()
