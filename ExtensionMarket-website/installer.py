#!/usr/bin/env python3
"""Build and audit the script-free MacHelper installer, independently of deployment."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import tempfile
from xml.etree import ElementTree as ET
import zipfile

from build import check_universal_archive, retained_manifest, versioned_download

APP = "MacHelper.app"
BUNDLE_ID = "com.localaibasetools.mac-helper"
PACKAGE_ID = BUNDLE_ID + ".pkg"
COMPONENT = "MacHelper.pkg"
DOMAINS = dict(enable_anywhere="false", enable_currentUserHome="false", enable_localSystem="true")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def output(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT,
                                   env={**os.environ, "LC_ALL": "C"})


def installer_identity(team, fingerprint=None):
    listing = output("/usr/bin/security", "find-identity", "-v", "-p", "basic")
    matches = re.findall(r'([0-9A-F]{40}) "Developer ID Installer: [^"]+ \(([A-Z0-9]{10})\)"', listing)
    identities = [key for key, owner in matches if owner == team and
                  (fingerprint is None or key == fingerprint.upper())]
    require(len(identities) == 1, "Select a valid Developer ID Installer identity for the app's team with --identity SHA1.")
    return identities[0]


def release_info(archive):
    with zipfile.ZipFile(archive) as contents:
        info = plistlib.loads(contents.read(APP + "/Contents/Info.plist"))
    version = info["CFBundleShortVersionString"]
    require(info["CFBundleIdentifier"] == BUNDLE_ID and info["LSMinimumSystemVersion"] == "14.0",
            "Expected the MacHelper app for macOS 14 or newer.")
    pin = retained_manifest().get(versioned_download(version))
    require(pin and archive.stat().st_size == pin["size"] and
            hashlib.sha256(archive.read_bytes()).hexdigest() == pin["sha256"],
            "The app ZIP must match its reviewed versioned pin before packaging.")
    return version


def check_files(app, archive):
    """Compare all installed content, allowing only system-wide installation permissions."""
    require(app.name == APP and app.is_dir() and not app.is_symlink(), "Expected a MacHelper application bundle.")
    paths = {p.relative_to(app.parent).as_posix(): p for p in [app, *app.rglob("*")]}
    with zipfile.ZipFile(archive) as contents:
        for entry in contents.infolist():
            if entry.filename.startswith("__MACOSX/"):
                continue  # ditto stores resource fork metadata outside the app
            path = paths.pop(entry.filename.removesuffix("/"), None)
            require(path is not None and not path.is_symlink(), "Missing, duplicate or linked path: " + entry.filename)
            mode = entry.external_attr >> 16
            expected = 0o755 if entry.is_dir() or mode & 0o111 else 0o644
            # stapler can create Contents/CodeResources as 0600. Under root ownership
            # the ticket must remain readable by ordinary users after installation.
            require(stat.S_IMODE(path.stat().st_mode) == expected, "Incorrect permissions: " + entry.filename)
            if entry.is_dir():
                require(stat.S_ISDIR(mode) and path.is_dir(), "Expected directory: " + entry.filename)
            else:
                require(stat.S_ISREG(mode) and path.is_file() and path.read_bytes() == contents.read(entry),
                        "Unexpected payload: " + entry.filename)
    require(not paths, "Unexpected files in the installed app.")


def verify_app(app, archive):
    check_files(app, archive)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", app], check=True)
    signature = output("/usr/bin/codesign", "-dvvv", app)
    team = re.search(r"(?m)^TeamIdentifier=([A-Z0-9]{10})$", signature)
    require(team and "Authority=Developer ID Application:" in signature, "Expected a Developer ID Application signature.")
    subprocess.run(["/usr/bin/xcrun", "stapler", "validate", app], check=True)
    subprocess.run(["/usr/sbin/spctl", "--assess", "--type", "execute", "-vv", app], check=True)
    return team[1]


def check_layout(folder, version):
    component = folder / COMPONENT
    payload = component / "Payload"
    require({p.name for p in folder.iterdir()} == {"Distribution", COMPONENT} and
            {p.name for p in component.iterdir()} == {"Bom", "PackageInfo", "Payload"} and
            [p.name for p in payload.iterdir()] == [APP], "Expected one script-free MacHelper payload.")
    distribution = ET.parse(folder / "Distribution").getroot()
    info = ET.parse(component / "PackageInfo").getroot()
    options = distribution.findall("options")
    require(len(options) == 1 and options[0].get("require-scripts") == "false" and
            set(options[0].get("hostArchitectures", "").split(",")) == {"arm64", "x86_64"} and
            [d.attrib for d in distribution.findall("domains")] == [DOMAINS] and
            [v.attrib for v in distribution.findall("volume-check/allowed-os-versions/os-version")] == [{"min": "14.0"}]
            and distribution.find(".//script") is None, "Unexpected installer requirements.")
    refs = distribution.findall(".//pkg-ref")
    require(all(r.get("id") == PACKAGE_ID for r in refs) and
            [(r.text.strip(), r.get("version")) for r in refs if r.text and r.text.strip()] ==
            [("#" + COMPONENT, version)], "Unexpected installer component.")
    require(info.get("identifier") == PACKAGE_ID and info.get("version") == version and
            info.get("install-location") == "/Applications" and info.get("relocatable") == "false" and
            not info.findall("relocate/*") and info.find("scripts") is None and
            [(b.get("id"), b.get("path"), b.get("CFBundleShortVersionString")) for b in info.findall("bundle")] ==
            [(BUNDLE_ID, "./" + APP, version)] and
            all([b.get("id") for b in info.findall(key + "/bundle")] == [BUNDLE_ID]
                for key in ("upgrade-bundle", "strict-identifier")), "Unexpected app version, actions or destination.")
    return payload / APP


def verify_installer(package, archive, *, stapled=True):
    version = release_info(archive)
    check_universal_archive(archive)
    signature = output("/usr/sbin/pkgutil", "--check-signature", package)
    signer = re.search(r"(?m)^\s*1\. Developer ID Installer: [^\n]+ \(([A-Z0-9]{10})\)\s*$", signature)
    require(signer and "trusted timestamp" in signature, "Expected a timestamped Developer ID Installer signature.")
    if stapled:
        subprocess.run(["/usr/bin/xcrun", "stapler", "validate", package], check=True)
        subprocess.run(["/usr/sbin/spctl", "--assess", "--type", "install", "-vv", package], check=True)
    with tempfile.TemporaryDirectory(prefix="machelper-verify-") as tmp:
        folder = Path(tmp) / "expanded"
        subprocess.run(["/usr/sbin/pkgutil", "--expand-full", package, folder], check=True)
        app = check_layout(folder, version)
        require(verify_app(app, archive) == signer[1], "The installer and app must have the same Apple developer team.")


def build_installer(archive, destination, fingerprint=None):
    require(destination.suffix == ".pkg" and not os.path.lexists(destination), "Choose an unused .pkg destination.")
    version = release_info(archive)
    check_universal_archive(archive)
    with tempfile.TemporaryDirectory(prefix="machelper-pkg-", dir=destination.parent) as tmp:
        work = Path(tmp)
        root = work / "root"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, root], check=True)
        app = root / APP
        require([p.name for p in root.iterdir()] == [APP] and not app.is_symlink() and
                not any(p.is_symlink() for p in app.rglob("*")), "Unexpected signing input.")
        for path in [root, app, *app.rglob("*")]:
            path.chmod(0o755 if path.is_dir() or path.stat().st_mode & 0o111 else 0o644)
        identity = installer_identity(verify_app(app, archive), fingerprint)
        components = work / "components.plist"
        components.write_bytes(plistlib.dumps([dict(RootRelativeBundlePath=APP, BundleIsRelocatable=False,
            BundleHasStrictIdentifier=True, BundleIsVersionChecked=True, BundleOverwriteAction="upgrade")]))
        subprocess.run(["/usr/bin/pkgbuild", "--root", root, "--component-plist", components, "--identifier",
                        PACKAGE_ID, "--version", version, "--install-location", "/Applications",
                        "--ownership", "recommended", work / COMPONENT], check=True)
        requirements = work / "requirements.plist"
        requirements.write_bytes(plistlib.dumps(dict(os=["14.0"], arch=["arm64", "x86_64"])))
        document = work / "Distribution"
        subprocess.run(["/usr/bin/productbuild", "--synthesize", "--product", requirements,
                        "--package", work / COMPONENT, document], check=True)
        tree = ET.parse(document)
        ET.SubElement(tree.getroot(), "title").text = "MacHelper"
        ET.SubElement(tree.getroot(), "domains", DOMAINS)
        tree.write(document, encoding="utf-8", xml_declaration=True)
        package = work / "signed.pkg"
        subprocess.run(["/usr/bin/productbuild", "--distribution", document, "--package-path", work,
                        "--sign", identity, "--timestamp", package], check=True)
        verify_installer(package, archive, stapled=False)
        os.link(package, destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    build = commands.add_parser("build")
    build.add_argument("--output", type=Path, required=True)
    build.add_argument("--identity", help="SHA-1 fingerprint of a Developer ID Installer identity.")
    verify = commands.add_parser("verify")
    verify.add_argument("--pkg", type=Path, required=True)
    for command in (build, verify):
        command.add_argument("--zip", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "build":
        build_installer(args.zip, args.output, args.identity)
        print("Signed package ready for separate notarization and stapling.")
    else:
        verify_installer(args.pkg, args.zip)
        print("Installer and app passed verification.")
