"""System-wide installer checks that can run without a signing key or root access."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import installer


class InstallerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def test_only_installer_for_app_team_is_selected(self):
        listing = (f'1) {"A"*40} "Developer ID Application: Example (1234567890)"\n'
                   f'2) {"B"*40} "Developer ID Installer: Example (1234567890)"\n'
                   f'3) {"C"*40} "Developer ID Installer: Other (0987654321)"\n')
        with patch.object(installer, "output", return_value=listing) as identities:
            self.assertEqual(installer.installer_identity("1234567890"), "B"*40)
            with self.assertRaises(ValueError):
                installer.installer_identity("1234567890", "C"*40)
            identities.return_value += f'4) {"D"*40} "Developer ID Installer: Example (1234567890)"\n'
            with self.assertRaises(ValueError):
                installer.installer_identity("1234567890")
            self.assertEqual(installer.installer_identity("1234567890", "d"*40), "D"*40)

    def test_ticket_readable_and_payload_exact(self):
        app = self.root / installer.APP
        ticket = app / "Contents/CodeResources"
        ticket.parent.mkdir(parents=True)
        ticket.write_bytes(b"ticket")
        ticket.chmod(0o600)
        archive = self.root / "app.zip"
        with zipfile.ZipFile(archive, "w") as output:
            for path in (app, ticket.parent, ticket):
                if path.is_dir():
                    path.chmod(0o755)
                output.write(path, path.relative_to(self.root))
        with self.assertRaisesRegex(ValueError, "permissions"):
            installer.check_files(app, archive)
        ticket.chmod(0o644)
        installer.check_files(app, archive)
        with self.assertRaisesRegex(ValueError, "Unexpected files"):
            (app / "extra").touch()
            installer.check_files(app, archive)
        (app / "extra").unlink()
        ticket.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "payload"):
            installer.check_files(app, archive)
        ticket.unlink()
        ticket.symlink_to(archive)
        with self.assertRaisesRegex(ValueError, "linked"):
            installer.check_files(app, archive)

    def test_rejects_scripts_relocation_and_other_targets(self):
        component = self.root / installer.COMPONENT
        app = component / "Payload" / installer.APP
        app.mkdir(parents=True)
        (component / "Bom").touch()
        pkg = installer.PACKAGE_ID
        bundle = installer.BUNDLE_ID
        xml = f"""<installer-gui-script><pkg-ref id="{pkg}" version="1.0.0">#MacHelper.pkg</pkg-ref>
            <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
            <options require-scripts="false" hostArchitectures="arm64,x86_64"/>
            <volume-check><allowed-os-versions><os-version min="14.0"/></allowed-os-versions></volume-check>
            </installer-gui-script>"""
        info = f"""<pkg-info identifier="{pkg}" version="1.0.0" install-location="/Applications" relocatable="false">
            <bundle id="{bundle}" path="./MacHelper.app" CFBundleShortVersionString="1.0.0"/>
            <upgrade-bundle><bundle id="{bundle}"/></upgrade-bundle>
            <strict-identifier><bundle id="{bundle}"/></strict-identifier></pkg-info>"""
        (self.root / "Distribution").write_text(xml)
        (component / "PackageInfo").write_text(info)
        self.assertEqual(installer.check_layout(self.root, "1.0.0"), app)
        for bad in [xml.replace("14.0", "12.0"), xml.replace("arm64,x86_64", "arm64"),
                    xml.replace("<options", "<script/> <options"), xml.replace("#MacHelper.pkg", "#Other.pkg")]:
            (self.root / "Distribution").write_text(bad)
            with self.assertRaises(ValueError):
                installer.check_layout(self.root, "1.0.0")
        (self.root / "Distribution").write_text(xml)
        for bad in [info.replace("false", "true"), info.replace("/Applications", "/tmp"),
                    info.replace("1.0.0", "2.0.0"), info.replace("</pkg-info>", "<scripts/></pkg-info>")]:
            (component / "PackageInfo").write_text(bad)
            with self.assertRaises(ValueError):
                installer.check_layout(self.root, "1.0.0")
        (component / "PackageInfo").write_text(info)
        (component / "Scripts").mkdir()
        with self.assertRaisesRegex(ValueError, "script-free"):
            installer.check_layout(self.root, "1.0.0")
