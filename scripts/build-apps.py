#!/usr/bin/env python3
"""Build MacHelper with the shared runtime, SDK, and discovery metadata."""
import argparse
import json
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
ARCHITECTURES = ("arm64", "x86_64")
MINIMUM_MACOS = "14.0"
HOST = "mac-helper-host"
APP_PRODUCTS = ("MacHelperApp", HOST, "MacHelperScriptWorker", "mac-helper-companion")


def signing_identity(explicit=None):
    if explicit:
        return explicit
    result = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True, check=True)
    matches = re.findall(r'([A-F0-9]{40}) "([^"]+)"', result.stdout)
    for prefix in ["Developer ID Application:", "Apple Development:"]:
        for fingerprint, name in matches:
            if name.startswith(prefix):
                return fingerprint
    return "-"


def sign(path, identity, identifier=None):
    command = ["codesign", "--force", "--sign", identity, "--timestamp=none"]
    if identifier:
        command += ["--identifier", identifier]
    subprocess.run(command + [str(path)], check=True)
    subprocess.run(["codesign", "--verify", "--strict", "--all-architectures", str(path)], check=True)


def verify_universal(path):
    architectures = subprocess.check_output(["xcrun", "lipo", "-archs", path], text=True).split()
    if sorted(architectures) != sorted(ARCHITECTURES):
        raise ValueError(f"{path.name}: expected {' and '.join(ARCHITECTURES)}, found {architectures}")
    for arch in ARCHITECTURES:
        info = subprocess.check_output(["xcrun", "vtool", "-arch", arch, "-show-build", path], text=True)
        if re.findall(r"^\s*platform\s+(\S+)", info, re.M) != ["MACOS"] or \
                re.findall(r"^\s*minos\s+(\S+)", info, re.M) != [MINIMUM_MACOS]:
            raise ValueError(f"{path.name}: {arch} must target macOS {MINIMUM_MACOS}")


def build_universal(output, host_only):
    # Each architecture has its own SwiftPM cache. Explicit triples keep the
    # deployment target identical even when building on a newer Mac.
    slices = []
    for arch in ARCHITECTURES:
        cmd = ["swift", "build", "--package-path", str(ROOT / "MacHelper"),
               "--scratch-path", str(ROOT / ".build/machelper-release" / arch),
               "--triple", f"{arch}-apple-macosx{MINIMUM_MACOS}", "-c", "release"]
        subprocess.run(cmd + (["--product", HOST] if host_only else []), check=True)
        slices.append(Path(subprocess.check_output(cmd + ["--show-bin-path"], text=True).strip()))
    for name in (HOST,) if host_only else APP_PRODUCTS:
        target = output / name
        subprocess.run(["xcrun", "lipo", "-create", *(folder / name for folder in slices),
                        "-output", target], check=True)
        verify_universal(target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--signing-identity", help="Signing identity; otherwise prefer an existing Apple identity, falling back to ad hoc.")
    parser.add_argument("--host-only", action="store_true", help="Build only the standalone Universal native messaging host.")
    config_path = ROOT / "ExtensionMarket-website/marketplace.config.json"
    config = json.loads(config_path.read_text()) if config_path.exists() else {}
    default_marketplace = config.get("baseUrl", "https://local-ai-extension.nelson007.com/")
    parser.add_argument("--marketplace-url", default=default_marketplace, help="Public HTTPS URL opened by MacHelper's Marketplace entry.")
    parser.add_argument("--poe-client-id", default=config.get("poeOAuthClientID"),
                        help="Override the publisher’s public Poe OAuth client ID for a separate build.")
    args = parser.parse_args()
    subprocess.run([sys.executable, str(ROOT / "scripts/generate-host-services.py"), "--check"], check=True)
    if args.poe_client_id and not re.fullmatch(r"[A-Za-z0-9._-]{1,200}", args.poe_client_id):
        parser.error("Expected a public Poe OAuth client identifier.")
    market_url = urlsplit(args.marketplace_url)
    if market_url.scheme != "https" or not market_url.hostname or market_url.username or market_url.password or market_url.query or market_url.fragment:
        parser.error("The marketplace URL must be a public HTTPS website URL without credentials, query, or fragment.")
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    identity = signing_identity(args.signing_identity)
    with tempfile.TemporaryDirectory(prefix=".machelper-universal-", dir=dist) as temporary:
        products = Path(temporary)
        build_universal(products, args.host_only)
        host = dist / HOST
        sign(products / HOST, identity)
        (products / HOST).replace(host)
        if args.host_only:
            print(f"Built {host}")
            return
        bundle_app(dist, products, host, identity, args.marketplace_url, args.poe_client_id)


def bundle_app(dist, products, host, identity, marketplace_url, poe_client_id=None):
    subprocess.run([sys.executable, str(ROOT / "scripts/build-app-icon.py")], check=True)
    marketplace = ROOT / "ExtensionMarket-website"
    subprocess.run([sys.executable, str(marketplace / "discovery.py"),
                    "--registry", str(marketplace / "registry.json"), "--output", str(dist)], check=True)
    shutil.copytree(ROOT / "MacHelper/Runtime/DiscoveryPrompts", dist / "DiscoveryPrompts", dirs_exist_ok=True)
    (dist / "discovery-config.json").write_text(json.dumps({"schemaVersion": 1, "websiteURL": marketplace_url}) + "\n")
    legacy_artifact = dist / "Translation.app"
    if legacy_artifact.exists():
        shutil.rmtree(legacy_artifact)
    app = dist / "MacHelper.app"
    if app.exists():
        shutil.rmtree(app)
    contents = app / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    shutil.copy2(products / "MacHelperApp", contents / "MacOS/MacHelperApp")
    shutil.copy2(host, contents / "MacOS/mac-helper-host")
    metadata = {
        "CFBundleName": "MacHelper", "CFBundleDisplayName": "MacHelper",
        "CFBundleIdentifier": "com.localaibasetools.mac-helper", "CFBundleExecutable": "MacHelperApp",
        "CFBundlePackageType": "APPL", "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleShortVersionString": "6.12.1", "CFBundleVersion": "6121", "CFBundleIconFile": "AppIcon",
        "CFBundleDevelopmentRegion": "en",
        "CFBundleLocalizations": sorted(path.stem for path in (ROOT / "MacHelper/Runtime/Localization").glob("*.json")),
        "MacHelperMarketplaceURL": marketplace_url,
        "CFBundleURLTypes": [{"CFBundleURLName": "com.localaibasetools.marketplace", "CFBundleURLSchemes": ["machelper"], "CFBundleTypeRole": "Viewer"}],
        "LSMinimumSystemVersion": MINIMUM_MACOS, "NSPrincipalClass": "NSApplication",
        "NSHighResolutionCapable": True, "LSUIElement": False,
        "NSHumanReadableCopyright": "© 2026 LocalAIBaseTools contributors. MIT License.",
    }
    if poe_client_id:
        metadata["PoeOAuthClientID"] = poe_client_id
    with (contents / "Info.plist").open("wb") as stream:
        plistlib.dump(metadata, stream)
    worker = contents / "MacOS/MacHelperScriptWorker"
    shutil.copy2(products / "MacHelperScriptWorker", worker)
    sign(worker, identity)
    companion = contents / "MacOS/mac-helper-companion"
    shutil.copy2(products / "mac-helper-companion", companion)
    sign(companion, identity)
    resources = contents / "Resources"
    shutil.copytree(ROOT / "MacHelper/Runtime/Localization", resources / "Localization")
    shutil.copytree(ROOT / "MacHelper/Runtime/DiscoveryPrompts", resources / "DiscoveryPrompts")
    (resources / "Discovery").mkdir()
    for name in ["discovery-index.json", "discovery-manifest.json"]:
        shutil.copy2(dist / name, resources / "Discovery" / name)
    shutil.copy2(dist / "discovery-config.json", resources / "Discovery/discovery-config.json")
    # Explicit public documentation only; AI_DEPLOYMENT.md stays local.
    for relative in ["AI_EXTENSION_GUIDE.md", "docs/AI-Service-Setup.html", "docs/Extension-Development.md", "docs/Source-Extensions.md", "docs/Native-Extensions.md", "docs/MacHelper-Protocol.md"]:
        destination = resources / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / relative, destination)
    (resources / "NativeExtensionSDK").mkdir()
    shutil.copy2(ROOT / "MacHelper/NativeExtensionSDK/MacHelperNativeSDK.swift", resources / "NativeExtensionSDK/MacHelperNativeSDK.swift")
    shutil.copy2(ROOT / "MacHelper/Assets/AppIcon.icns", resources / "AppIcon.icns")
    sign(app, identity, "com.localaibasetools.mac-helper")
    print(f"Built {app}")


if __name__ == "__main__":
    main()
