import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("app_only", Path(__file__).with_name("app_only.py"))
app_only = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app_only)


class CompatibilityTests(unittest.TestCase):
    def test_ui_changes_do_not_change_engine_key(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def git(*arguments):
                return subprocess.check_output(["git", *arguments], cwd=root, text=True).strip()

            git("init", "-q")
            git("config", "user.name", "CI test")
            git("config", "user.email", "ci@example.invalid")
            for name in ["engine/release.txt", "patches/widget.patch", "tools/development/build-gecko.sh",
                         "tools/development/build-deps.sh", "browser/UI.swift"]:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(name + "\n")
            git("add", ".")
            git("update-index", "--add", "--cacheinfo", "160000," + "a" * 40 + ",engine/firefox")
            git("commit", "-qm", "baseline")
            with patch.object(app_only, "ROOT", root):
                # command's default cwd is bound at definition time, so supply the test checkout.
                original = app_only.command
                with patch.object(app_only, "command", side_effect=lambda *args: original(*args, cwd=root)):
                    baseline = app_only.source_inputs("HEAD")
                    (root / "browser/UI.swift").write_text("new status bar\n")
                    git("add", "browser/UI.swift")
                    git("commit", "-qm", "UI only")
                    self.assertEqual(baseline, app_only.source_inputs("HEAD"))
                    (root / "patches/widget.patch").write_text("changed engine ABI\n")
                    git("add", "patches/widget.patch")
                    git("commit", "-qm", "engine patch")
                    self.assertNotEqual(baseline, app_only.source_inputs("HEAD"))

    def test_toolchain_and_variant_are_compatibility_inputs(self):
        with patch.object(app_only, "source_inputs", return_value={"engine_commit": "a" * 40}):
            baseline = app_only.compatibility("HEAD", "standard", {"xcode": "27B52", "sdk_build": "24B8118"})
            changed = app_only.compatibility("HEAD", "standard", {"xcode": "27C1", "sdk_build": "24B8118"})
            self.assertNotEqual(app_only.digest_json(baseline), app_only.digest_json(changed))
            with self.assertRaises(RuntimeError):
                app_only.compatibility("HEAD", "nojemalloc", {})

    def test_archive_paths_and_links_cannot_escape_inputs(self):
        for filename, kind in [("../outside", tarfile.REGTYPE),
                               ("browser/Reynard/UI.swift", tarfile.REGTYPE),
                               (str(app_only.DIST / "bin/escape"), tarfile.SYMTYPE)]:
            with self.subTest(filename=filename), tempfile.TemporaryDirectory() as temporary:
                path = Path(temporary) / "bad.tar"
                with tarfile.open(path, "w") as archive:
                    info = tarfile.TarInfo(filename)
                    info.type = kind
                    info.linkname = "/tmp/outside"
                    archive.addfile(info, io.BytesIO())
                with self.assertRaises(RuntimeError):
                    app_only.extract_tar(path)

    def test_export_records_complete_input_checksums(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / "bundle"
            bundle.mkdir()
            (bundle / "gecko-dist.tar").write_bytes(b"completed dist")
            app_only.write_json(bundle / "prepared.json", {"source": {"run_id": 123}, "compatibility": {"variant": "standard"}})
            for name in app_only.DEPS:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"dependency")
            with patch.object(app_only, "ROOT", root), patch.object(app_only, "command", return_value="b" * 40), patch.dict(os.environ, {
                "GITHUB_REPOSITORY": "owner/repo", "GITHUB_RUN_ID": "456", "GITHUB_RUN_ATTEMPT": "1",
            }):
                app_only.export_bundle(type("Args", (), {"bundle": bundle})())
            manifest = json.loads((bundle / "gecko-provenance.json").read_text())
            self.assertEqual(manifest["export"]["run_id"], 456)
            self.assertEqual(set(manifest["files"]), {"gecko-dist.tar", "app-deps.tar"})
            expected = manifest["files"]["gecko-dist.tar"]["sha256"]
            self.assertEqual(expected, app_only.sha256(bundle / "gecko-dist.tar"))
            (bundle / "gecko-dist.tar").write_bytes(b"tampered")
            self.assertNotEqual(expected, app_only.sha256(bundle / "gecko-dist.tar"))


if __name__ == "__main__":
    unittest.main()
