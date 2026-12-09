import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import build


class UniversalDownloadTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def app_zip(self):
        path = self.root / "MacHelper.zip"
        with zipfile.ZipFile(path, "w") as archive:
            for name in build.APP_EXECUTABLES:
                info = zipfile.ZipInfo("MacHelper.app/Contents/MacOS/" + name)
                info.external_attr = 0o100755 << 16
                archive.writestr(info, name.encode())
        return path

    def test_every_executable_requires_both_architectures_and_a_macos_14_target(self):
        package = self.app_zip()
        for thin in (None, *build.APP_EXECUTABLES):
            for late in (False, True) if thin is None else (False,):
                with self.subTest(thin=thin, late=late):
                    def metadata(cmd, text):
                        name = Path(cmd[-1]).read_text()
                        if cmd[0].endswith("lipo"):
                            return "arm64" if name == thin else "x86_64 arm64"
                        if late and name == "mac-helper-companion" and cmd[2] == "x86_64":
                            return "  platform MACOS\n  minos 15.0"
                        return "  platform MACOS\n  minos 14.0"
                    with patch.object(build.subprocess, "check_output", side_effect=metadata):
                        if thin or late:
                            with self.assertRaises(ValueError):
                                build.check_universal_archive(package)
                        else:
                            build.check_universal_archive(package)

    def test_retained_downloads_use_only_checksum_pinned_bytes(self):
        relative = "downloads/old.zip"
        raw = b"published"
        prior, stage = self.root / "previous", self.root / "next"
        file = prior / relative
        manifest = {relative: {"size": len(raw), "sha256": hashlib.sha256(raw).hexdigest()}}
        with patch.object(build, "retained_manifest", return_value=manifest):
            with patch.object(build.subprocess, "check_output", return_value=raw) as fetch:
                build.retain_public_files(stage, prior, "https://market.example/")
                self.assertEqual(fetch.call_args.args[0][-1], "https://market.example/" + relative)
                self.assertEqual((stage / relative).read_bytes(), raw)
            file.parent.mkdir(parents=True)
            file.write_bytes(raw)
            with patch.object(build.subprocess, "check_output") as fetch:
                build.retain_public_files(stage, prior, "https://market.example/")
                fetch.assert_not_called()
                file.write_bytes(b"X" * len(raw))
                with self.assertRaisesRegex(ValueError, "Checksum mismatch"):
                    build.retain_public_files(stage, prior, "https://market.example/")
