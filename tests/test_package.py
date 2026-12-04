import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))

from package import build, install  # noqa: E402


class PackageTest(unittest.TestCase):
    def test_shipped_lua_compiles(self):
        from lupa import lua54
        compile_error = lua54.LuaRuntime().eval("function(source, name) return select(2, load(source, '=' .. name)) end")
        for script in (Path(__file__).resolve().parent.parent / "mod").rglob("*.lua"):
            with self.subTest(script=script.name):
                self.assertIsNone(compile_error(script.read_text(encoding="utf-8"), script.name))

    def test_build_and_install_enable_the_mod_like_briefcase(self):
        folder = Path(tempfile.mkdtemp())
        archive = build("1.2.3", "someone/dihotbalance", folder / "dist")
        with zipfile.ZipFile(archive) as package:
            self.assertIn("ue4ss/Mods/dihotbalance/Scripts/main.lua", package.namelist())
        mods = folder / "server" / "ue4ss" / "Mods" / "mods.txt"
        mods.parent.mkdir(parents=True)
        mods.write_text("briefcase-observer : 1\ndihotbalance : 0\n")
        install(archive, folder / "server")
        self.assertEqual(mods.read_text().splitlines(), ["briefcase-observer : 1", "dihotbalance : 1"])
        self.assertTrue((mods.parent / "dihotbalance" / "Scripts" / "balance.lua").is_file())


if __name__ == "__main__":
    unittest.main()
