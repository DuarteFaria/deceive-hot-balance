"""Talks to the game-side mod through the two files in its Data folder."""

import json
import os
import threading
import time
import uuid
from pathlib import Path

MOD_ID = "dihotbalance"


class ModError(Exception):
    """The mod refused a request, or did not answer."""


def find_mod_dir(server: str | None = None) -> Path:
    """The mod folder of a Briefcase server: its id, a path to it, or the only server with the mod."""
    if server and Path(server).is_dir():
        path = Path(server)
        return path if path.name == MOD_ID else path / "ue4ss" / "Mods" / MOD_ID
    settings = Path(os.environ["LOCALAPPDATA"]) / "Briefcase" / "ServerApp" / "settings.json"
    servers = json.loads(settings.read_text("utf-8-sig"))["servers"]
    found = [
        Path(entry["instanceRoot"]) / "ue4ss" / "Mods" / MOD_ID
        for entry in servers
        if server in (None, entry["id"]) and (Path(entry["instanceRoot"]) / "ue4ss" / "Mods" / MOD_ID).is_dir()
    ]
    if len(found) != 1:
        raise ModError(f"found {len(found)} Briefcase servers with {MOD_ID}; pass --server with a server id or path")
    return found[0]


class Bridge:
    """Appends requests to Data/commands.jsonl and matches replies from Data/results.jsonl by id."""

    def __init__(self, mod_dir: Path, timeout: float = 10):
        self.mod_dir = Path(mod_dir)
        self.commands = self.mod_dir / "Data" / "commands.jsonl"
        self.results = self.mod_dir / "Data" / "results.jsonl"
        self.timeout = timeout
        self._lock = threading.Lock()
        self._replies: dict[str, dict | None] = {}
        self._offset = self.results.stat().st_size if self.results.exists() else 0
        threading.Thread(target=self._read_results, daemon=True).start()

    def call(self, cmd: str, **args):
        rid = uuid.uuid4().hex
        with self._lock:
            self._replies[rid] = None
            with self.commands.open("a", encoding="utf-8") as file:
                file.write(json.dumps({"rid": rid, "cmd": cmd, "args": args}) + "\n")
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            with self._lock:
                reply = self._replies[rid]
                if reply is not None:
                    del self._replies[rid]
                    if not reply["ok"]:
                        raise ModError(reply.get("error", "failed"))
                    return reply.get("result")
            time.sleep(0.05)
        with self._lock:
            del self._replies[rid]
        raise ModError("the mod did not answer; is the server running with dihotbalance enabled?")

    def profiles(self) -> list[str]:
        """Profiles `apply` accepts: the HotProfiles folder next to the server's active profile."""
        folder = self.mod_dir.parents[2] / "HotProfiles"
        return sorted(path.stem for path in folder.glob("*.json"))

    def _read_results(self):
        while True:
            if self.results.exists():
                with self.results.open("rb") as file:
                    size = file.seek(0, os.SEEK_END)
                    if size < self._offset:  # the mod restarted and cleared it
                        self._offset = 0
                    file.seek(self._offset)
                    chunk = file.read(size - self._offset)
                complete = chunk[: chunk.rfind(b"\n") + 1]
                self._offset += len(complete)
                for line in complete.splitlines():
                    try:
                        reply = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(reply, dict):
                        continue
                    with self._lock:
                        if reply.get("rid") in self._replies:
                            self._replies[reply["rid"]] = reply
            time.sleep(0.05)
