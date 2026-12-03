"""Build the Briefcase package: dist/DIHotBalance-windows-x64-<version>.zip and dist/catalog.json.

    python scripts/package.py 0.1.0 --repo owner/name
    python scripts/package.py 0.1.0 --repo owner/name --install "%LOCALAPPDATA%/Briefcase/ServerApp/servers/<id>"

--install extracts the package into a stopped server's folder and enables it, as Briefcase does.
"""

import argparse
import hashlib
import json
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOD_ID = "dihotbalance"


def build(version: str, repo: str, out: Path) -> Path:
    out.mkdir(exist_ok=True)
    archive = out / f"DIHotBalance-windows-x64-{version}.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as package:
        for path in sorted((ROOT / "mod").rglob("*")):
            if path.is_file():
                package.write(path, path.relative_to(ROOT / "mod").as_posix())
        for name in ("README.md", "LICENSE"):
            package.write(ROOT / name, f"ue4ss/Mods/{MOD_ID}/{name}")
    home = f"https://github.com/{repo}"
    catalog = {
        "schemaVersion": 3,
        "mods": [{
            "id": MOD_ID,
            "name": "Hot Balance",
            "description": "Change balance values and per-player stats mid-match, from a script, a bot or an HTTP API.",
            "version": version,
            "author": repo.split("/")[0],
            "documentationUrl": f"{home}#readme",
            "homepageUrl": home,
            "packages": {"windows-x64": {
                "downloadUrl": f"{home}/releases/download/v{version}/{archive.name}",
                "archiveSha256": hashlib.sha256(archive.read_bytes()).hexdigest(),
            }},
        }],
    }
    (out / "catalog.json").write_text(json.dumps(catalog, indent=2) + "\n", encoding="utf-8")
    return archive


def install(archive: Path, server: Path) -> None:
    with zipfile.ZipFile(archive) as package:
        package.extractall(server)
    mods = server / "ue4ss" / "Mods" / "mods.txt"
    lines = [line for line in mods.read_text(encoding="utf-8").splitlines() if line.split(":")[0].strip() != MOD_ID]
    mods.write_text("\n".join(lines + [f"{MOD_ID} : 1"]) + "\n", encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("version")
    parser.add_argument("--repo", required=True, help="GitHub owner/name the release is published to")
    parser.add_argument("--out", type=Path, default=ROOT / "dist")
    parser.add_argument("--install", type=Path, help="server folder (the one holding ue4ss) to install into")
    options = parser.parse_args()
    archive = build(options.version, options.repo, options.out)
    print(archive)
    if options.install:
        install(archive, options.install)
        print(f"installed into {options.install}")
