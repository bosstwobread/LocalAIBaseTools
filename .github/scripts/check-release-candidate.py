"""Verify the published MacHelper ZIP and installer on a fresh macOS GitHub runner."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import uuid
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "ExtensionMarket-website"))
sys.path.insert(0, str(ROOT / "test"))
from build import (APP_EXECUTABLES, check_universal_archive, retained_manifest, verify_notarized_archive,
                   versioned_download, versioned_installer)
from companion_bridge_test import frame, read_frame
from installer import PACKAGE_ID, verify_app, verify_installer

MARKET = "https://local-ai-extension.nelson007.com/"
SUBTITLE = "com.nelson007.online-subtitle"
CHROME_ID = "kpgnjjfmeljoiakaienekdcebpdkhjoh"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def check_pin(record, relative):
    require(record["url"] == MARKET + relative, "Unexpected release URL")
    require(type(record["size"]) is int and 0 < record["size"] <= 64 * 1024**2, "Invalid download size")
    require(re.fullmatch(r"[0-9a-f]{64}", record["sha256"]), "Invalid SHA-256")


def read_manifest():
    record = json.loads((ROOT / ".github/machelper-release-candidate.json").read_text())
    relative = versioned_download(record["version"])
    check_pin(record, relative)
    package = versioned_installer(record["version"])
    pins = retained_manifest()
    if package in pins:
        require("installer" in record, "Published installer is missing from the test manifest")
    if "installer" in record:
        check_pin(record["installer"], package)
        for path, item in ((relative, record), (package, record["installer"])):
            require(pins.get(path) == {k: item[k] for k in ("size", "sha256")}, "Release pins disagree")
    return record


def download(path, record):
    # No redirects. Only accept a direct HTTPS 200 from the versioned release URL.
    status = subprocess.check_output(["/usr/bin/curl", "--disable", "--fail", "--silent", "--show-error",
                                      "--proto", "=https", "--max-time", "120", "--retry", "2",
                                      "--max-filesize", str(record["size"]), "--output", path,
                                      "--write-out", "%{http_code}", record["url"]], text=True)
    require(status == "200", "Release download did not return HTTP 200")


def verify_pin(path, record):
    require(path.stat().st_size == record["size"], "Release size mismatch")
    require(hashlib.sha256(path.read_bytes()).hexdigest() == record["sha256"], "Release hash mismatch")
    print("Verified", path.name, "SHA-256", record["sha256"], flush=True)


def verify_archive(archive, work, record):
    verify_pin(archive, record)
    # The app contains regular files and directories. AppleDouble metadata is
    # unnecessary for verifying its embedded code signatures and is never extracted.
    with zipfile.ZipFile(archive) as contents:
        items = contents.infolist()
        require(0 < len(items) <= 2048 and sum(i.file_size for i in items) < 256 * 1024**2, "Oversized ZIP")
        seen = set()
        for item in items:
            name = item.filename.removesuffix("/")
            parts = name.split("/")
            mode = item.external_attr >> 16
            require(all(re.fullmatch(r"[A-Za-z0-9_. -]+", p) and p not in (".", "..") for p in parts)
                    and parts[0] in ("MacHelper.app", "__MACOSX") and name.casefold() not in seen,
                    "Unexpected or duplicate member in release ZIP")
            seen.add(name.casefold())
            require((item.is_dir() and stat.S_ISDIR(mode)) or
                    (not item.is_dir() and stat.S_ISREG(mode)), "Unsupported ZIP member type")
            if parts[0] == "__MACOSX":
                continue
            path = work.joinpath(*parts)
            if item.is_dir():
                path.mkdir(parents=True, exist_ok=True)
            else:
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open("xb") as out:
                    out.write(contents.read(item))
                path.chmod(0o755 if mode & 0o111 else 0o644)
    check_universal_archive(archive)
    release = json.loads((ROOT / "ExtensionMarket-website/marketplace.config.json").read_text())["macHelper"]
    if release["version"] == record["version"] and release.get("notarized"):
        verify_notarized_archive(archive)
    app = work / "MacHelper.app"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == "com.localaibasetools.mac-helper" and
            info.get("LSMinimumSystemVersion") == "14.0" and
            info.get("CFBundleShortVersionString") == record["version"], "Unexpected bundle metadata")
    verify = ["/usr/bin/codesign", "--verify", "--all-architectures", "--strict", "--verbose=2"]
    subprocess.run(verify + ["--deep", app], check=True)
    for name in APP_EXECUTABLES:
        subprocess.run(verify + [app / "Contents/MacOS" / name], check=True)
    print("Verified all four signed executables for Intel and Apple Silicon, minimum macOS 14.0", flush=True)
    return app


def install_on_runner(package, archive, record):
    require(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and sys.platform == "darwin" and (os.environ.get("RUNNER_ARCH"), os.uname().machine)
            in {("X64", "x86_64"), ("ARM64", "arm64")}, "The installer test requires a native GitHub-hosted Mac")
    app = Path("/Applications/MacHelper.app")
    require(not os.path.lexists(app), "Refusing to replace an existing MacHelper installation")
    verify_pin(package, record["installer"])
    verify_installer(package, archive)
    for operation in ("clean install", "reinstall"):
        subprocess.run(["/usr/bin/sudo", "-n", "/usr/sbin/installer", "-pkg", package, "-target", "/"],
                       check=True, timeout=180)
        receipt = plistlib.loads(subprocess.check_output(["/usr/sbin/pkgutil", "--pkg-info-plist", PACKAGE_ID]))
        require(receipt.get("pkg-version") == record["version"], "Unexpected installer receipt version")
        verify_app(app, archive)
        print(f"MacHelper {operation} matches the verified ZIP and passed Gatekeeper", flush=True)
    return app


def test_packaged_bridge(app, work):
    # Only create the production broker location on a fresh GitHub-hosted VM.
    # Never connect to or replace an existing broker, including a user's app.
    require(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted",
            "The packaged IPC fixture requires a disposable GitHub-hosted runner")
    root = Path(subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()) / "mh-companion"
    binary = work / "mac-helper-companion-chrome"
    shutil.copy2(app / "Contents/MacOS/mac-helper-companion", binary)
    name = uuid.uuid4().hex + ".sock"
    root.mkdir(mode=0o700)  # exclusively owned by this fixture
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(root / name))
            listener.listen(1)
            listener.settimeout(5)
            (root / "endpoint").write_text(name)
            (root / "endpoint").chmod(0o600)
            with subprocess.Popen([binary, f"chrome-extension://{CHROME_ID}/"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
                try:
                    process.stdin.write(frame({"type": "getStatus", "extension": SUBTITLE}))
                    process.stdin.flush()
                    connection, _ = listener.accept()
                    with connection:
                        request = read_frame(connection.fileno())
                        require(request == {"type": "watchStatus", "extension": SUBTITLE, "browser": "chrome",
                                            "companion": CHROME_ID}, "Incorrect packaged browser bridge identity")
                        reply = {"type": "status", "enabled": True}
                        connection.sendall(frame(reply))
                        require(read_frame(process.stdout.fileno()) == reply, "Packaged browser bridge reply failed")
                    require(process.wait(timeout=5) == 0, "Packaged browser bridge failed")
                finally:
                    if process.poll() is None:
                        process.kill()
    finally:
        (root / "endpoint").unlink(missing_ok=True)
        (root / name).unlink(missing_ok=True)
        root.rmdir()
    print("Packaged Chrome native-messaging bridge completed a status round trip", flush=True)


def main():
    record = read_manifest()
    with tempfile.TemporaryDirectory(prefix="mh-release-") as tmp:
        work = Path(tmp)
        archive = work / "release.zip"
        download(archive, record)
        app = verify_archive(archive, work, record)
        if "installer" in record:
            package = work / "release.pkg"
            download(package, record["installer"])
            app = install_on_runner(package, archive, record)
        test_packaged_bridge(app, work)
        # A public-install check must use the same HTTPS catalog link a user opens.
        # Compare it to the registry pins checked out by this workflow first.
        catalog_url = MARKET + "catalog.json"
        catalog = subprocess.check_output(["/usr/bin/curl", "--disable", "--fail", "--silent", "--show-error",
                                           "--proto", "=https", "--max-time", "60", "--retry", "2",
                                           "--max-filesize", str(1024 * 1024), catalog_url])
        expected_catalog = (ROOT / "ExtensionMarket-website/dist/catalog.json").read_bytes()
        require(json.loads(catalog) == json.loads(expected_catalog), "Published catalog differs from the expected registry")
        subprocess.run([sys.executable, ROOT / "scripts/test-source-extensions.py", "--app", app,
                        "--marketplace-catalog", catalog_url,
                        "--extension-id", "com.localaibasetools.translation", "--extension-id",
                        "com.localaibasetools.polish-input", "--extension-id", SUBTITLE], check=True)


if __name__ == "__main__":
    main()
