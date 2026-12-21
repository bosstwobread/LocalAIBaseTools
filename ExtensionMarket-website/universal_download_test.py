import hashlib
import json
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

    def test_public_signing_requires_an_unambiguous_developer_id_application(self):
        development = '1) ' + 'A' * 40 + ' "Apple Development: Example"\n'
        first = '2) ' + 'B' * 40 + ' "Developer ID Application: Example"\n'
        second = '3) ' + 'C' * 40 + ' "Developer ID Application: Another Team"\n'
        with patch.object(build.subprocess, "check_output", return_value=development) as identities:
            with self.assertRaisesRegex(ValueError, "Developer ID Application"):
                build.developer_id_identity()
            identities.return_value += first
            self.assertEqual(build.developer_id_identity(), "B" * 40)
            with self.assertRaisesRegex(ValueError, "Developer ID Application"):
                build.developer_id_identity("A" * 40)
            identities.return_value += second
            with self.assertRaisesRegex(ValueError, "Select one"):
                build.developer_id_identity()
            self.assertEqual(build.developer_id_identity("c" * 40), "C" * 40)

    def test_apple_rejection_never_creates_a_distribution_zip(self):
        source = self.root / "MacHelper.app"
        binaries = source / "Contents/MacOS"
        binaries.mkdir(parents=True)
        for name in build.APP_EXECUTABLES:
            (binaries / name).touch()
        target = self.root / "release.zip"
        commands = []

        def record(command, check):
            commands.append(command)
            if command[:2] == ["/usr/bin/ditto", source]:
                build.shutil.copytree(source, command[-1])

        with patch.object(build, "check_universal_archive") as check_submission, \
                patch.object(build.subprocess, "run", side_effect=record), \
                patch.object(build.subprocess, "check_output", return_value='{"status": "Invalid"}') as submit:
            with self.assertRaisesRegex(ValueError, "did not accept"):
                build.notarize_app(source, target, "release-profile", "B" * 40)
            check_submission.assert_called_once_with(submit.call_args.args[0][3])
            signed = [cmd for cmd in commands if "--sign" in cmd]
            self.assertEqual([cmd[-1].name for cmd in signed], [*build.APP_EXECUTABLES[1:], "MacHelper.app"])
            for cmd in signed:
                self.assertIn("--timestamp", cmd)
                self.assertEqual(cmd[cmd.index("--options") + 1], "runtime")
                self.assertNotIn(source, cmd[-1].parents)
            self.assertFalse(any("staple" in cmd or target in cmd for cmd in commands))
            commands.clear()
            submit.return_value = '{"status": "Accepted"}'
            build.notarize_app(source, target, "release-profile", "B" * 40)
            self.assertEqual(commands[-2][:3], ["xcrun", "stapler", "staple"])
            self.assertEqual(commands[-1][-1], target)

    def test_public_signing_cannot_replace_the_pinned_download(self):
        config = {"macHelper": {"version": "1.0.0", "notarized": True}}
        (self.root / "marketplace.config.json").write_text(json.dumps(config))
        pinned = {build.versioned_download("1.0.0"): {}}
        with patch.object(build, "HERE", self.root), patch.object(build, "retained_manifest", return_value=pinned):
            with self.assertRaisesRegex(ValueError, "already pinned"):
                build.build(self.root / "dist", self.root / "MacHelper.app", notary_profile="release-profile")

    def test_installer_requires_notarization_and_both_versioned_pins(self):
        for invalid in ({"installer": True}, {"installer": True, "notarized": False}, {"installer": "true"}):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, "macHelper.installer"):
                build.installer_enabled(invalid)
        version = "6.12.1"
        package = build.versioned_installer(version)
        self.assertEqual(package, "downloads/MacHelper-6.12.1-macOS-universal.pkg")
        archive = build.versioned_download(version)
        with patch.object(build, "HERE", self.root):
            for paths in ((package,), (archive,), (package, archive, build.UNIVERSAL_INSTALLER),
                          (package, archive, build.UNIVERSAL_DOWNLOAD)):
                pins = dict.fromkeys(paths, {"size": 1, "sha256": "a" * 64})
                (self.root / "retained-files.json").write_text(json.dumps(pins))
                with self.subTest(paths=paths), self.assertRaises(ValueError):
                    build.retained_manifest(version)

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
