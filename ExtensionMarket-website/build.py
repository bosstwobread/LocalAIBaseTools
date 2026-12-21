#!/usr/bin/env python3
"""Build the static marketplace and complete, hash-verified source downloads."""
import argparse
import hashlib
import html
import io
import json
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import tempfile
import unicodedata
import zipfile
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import quote, urlsplit
from discovery import discovery_documents, read_descriptor, write_discovery_documents, write_discovery_index
from github_publication import collect_publications
from github_registry import read_registry

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent

# Keep publication deliberate. Never copy the repository tree or local runbooks.
PUBLIC_DOCUMENTS = (
    "AI_EXTENSION_GUIDE.md",
    "docs/AI-Service-Setup.html",
    "docs/Source-Extensions.md",
    "docs/Extension-Development.md",
    "docs/MacHelper-Protocol.md",
    "docs/Native-Extensions.md",
)
PUBLIC_SDK_FILES = {
    "NativeExtensionSDK/MacHelperNativeSDK.swift": "MacHelper/NativeExtensionSDK/MacHelperNativeSDK.swift",
}
UNIVERSAL_DOWNLOAD = "downloads/MacHelper-macOS-universal.zip"
UNIVERSAL_INSTALLER = "downloads/MacHelper-macOS-universal.pkg"
APP_EXECUTABLES = ("MacHelperApp", "mac-helper-host", "MacHelperScriptWorker", "mac-helper-companion")


def versioned_download(version):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Invalid MacHelper release version.")
    return f"downloads/MacHelper-{version}-macOS-universal.zip"


def versioned_installer(version):
    return Path(versioned_download(version)).with_suffix(".pkg").as_posix()


def installer_enabled(mac):
    enabled = mac.get("installer", False)
    if type(enabled) is not bool:
        raise ValueError("macHelper.installer must be a boolean.")
    if enabled and mac.get("notarized") is not True:
        raise ValueError("macHelper.installer requires macHelper.notarized to be true.")
    return enabled


def developer_id_identity(fingerprint=None):
    identities = subprocess.check_output(
        ["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    matches = re.findall(r'([0-9A-F]{40}) "Developer ID Application:[^"]+"', identities)
    if fingerprint:
        matches = [identity for identity in matches if identity == fingerprint.upper()]
    if not matches:
        raise ValueError("A valid Developer ID Application certificate and its private key are required.")
    if len(matches) != 1:
        raise ValueError("Select one Developer ID Application certificate with --developer-id SHA1.")
    return matches[0]


def archive_app(app, destination):
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent",
                    app, destination], check=True)


def prepare_signed_app(app, staged, identity):
    """Sign the MacHelper staging copy for either interactive or Keychain submission."""
    if staged.name != "MacHelper.app" or staged.exists() or staged.is_symlink():
        raise ValueError("Use an unused staging path named MacHelper.app.")
    subprocess.run(["/usr/bin/ditto", app, staged], check=True)
    executables = staged / "Contents/MacOS"
    if any(path.is_symlink() for path in staged.rglob("*")) or \
            {path.name for path in executables.iterdir()} != set(APP_EXECUTABLES):
        raise ValueError("Unexpected files or links in the MacHelper signing input.")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", "--all-architectures", staged], check=True)
    # Signing the enclosing bundle signs MacHelperApp last and seals the helpers.
    targets = [executables / name for name in APP_EXECUTABLES if name != "MacHelperApp"]
    for target in [*targets, staged]:
        subprocess.run(["codesign", "--force", "--sign", identity, "--options", "runtime",
                        "--timestamp", target], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", "--all-architectures", staged], check=True)


def notarize_app(app, destination, profile, identity):
    """Sign only a staging copy. Apple's first ZIP is for submission, never publication."""
    with tempfile.TemporaryDirectory(prefix="machelper-notary-") as temporary:
        folder = Path(temporary)
        staged = folder / "MacHelper.app"
        prepare_signed_app(app, staged, identity)
        submission = folder / "submission.zip"
        archive_app(staged, submission)
        check_universal_archive(submission)
        response = subprocess.check_output(
            ["xcrun", "notarytool", "submit", submission, "--keychain-profile", profile,
             "--wait", "--output-format", "json"], text=True)
        receipt = json.loads(response)
        if receipt.get("status") != "Accepted":
            raise ValueError(f"Apple did not accept submission {receipt.get('id')}. Check the notarytool log.")
        subprocess.run(["xcrun", "stapler", "staple", staged], check=True)
        archive_app(staged, destination)


def verify_notarized_archive(package):
    """Check the actual ZIP, including any previously pinned release."""
    with tempfile.TemporaryDirectory(prefix="machelper-gatekeeper-") as temporary:
        app = Path(temporary) / "MacHelper.app"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", package, temporary], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", "--all-architectures", app], check=True)
        subprocess.run(["xcrun", "stapler", "validate", app], check=True)
        subprocess.run(["spctl", "--assess", "--type", "execute", "--verbose=2", app], check=True)


def check_universal_archive(package):
    """Check the published bytes, including each separate subprocess/bridge."""
    with zipfile.ZipFile(package) as archive, tempfile.TemporaryDirectory() as tmp:
        for name in APP_EXECUTABLES:
            member = f"MacHelper.app/Contents/MacOS/{name}"
            if archive.namelist().count(member) != 1:
                raise ValueError("Missing or duplicate MacHelper executable: " + name)
            item = archive.getinfo(member)
            if not stat.S_ISREG(item.external_attr >> 16) or not (item.external_attr >> 16) & 0o111 or not 0 < item.file_size < 96 * 1024 * 1024:
                raise ValueError("Invalid executable in MacHelper archive: " + name)
            binary = Path(tmp) / name
            binary.write_bytes(archive.read(item))
            archs = subprocess.check_output(["/usr/bin/lipo", "-archs", str(binary)], text=True).split()
            if sorted(archs) != ["arm64", "x86_64"]:
                raise ValueError("Expected Apple Silicon and Intel slices in " + name)
            for arch in archs:
                info = subprocess.check_output(["/usr/bin/vtool", "-arch", arch, "-show-build", str(binary)], text=True)
                if not re.search(r"(?m)^\s*platform MACOS\s*$", info) or not re.search(r"(?m)^\s*minos 14\.0(?:\.0)?\s*$", info):
                    raise ValueError("Expected a macOS 14.0 deployment target in " + name + " (" + arch + ")")


def retained_manifest(installer_version=None):
    records = json.loads((HERE / "retained-files.json").read_text())
    for relative, record in records.items():
        if (not re.fullmatch(r"(?:downloads|review)/(?:[\w-]+/)*[\w.-]+", relative)
                or any(p.startswith(".") for p in relative.split("/")) or relative in (UNIVERSAL_DOWNLOAD, UNIVERSAL_INSTALLER)
                or type(record.get("size")) is not int or not 0 < record["size"] <= 64 * 1024 * 1024
                or not re.fullmatch("[0-9a-f]{64}", record.get("sha256", ""))):
            raise ValueError("Invalid retained marketplace file: " + relative)
    if installer_version is not None:
        for relative in (versioned_download(installer_version), versioned_installer(installer_version)):
            if relative not in records:
                raise ValueError("Installer releases require a checksum pin in retained-files.json for " + relative)
    return records


def retain_public_files(stage, prior, base, installer_version=None):
    for relative, record in retained_manifest(installer_version).items():
        path = prior / relative
        if path.is_file() and not path.is_symlink() and path.resolve().is_relative_to(prior.resolve()):
            if path.stat().st_size != record["size"]:
                raise ValueError("Size mismatch for retained marketplace file: " + relative)
            raw = path.read_bytes()
        else:
            # A clean checkout can recover the exact reviewed, previously published bytes.
            raw = subprocess.check_output(["/usr/bin/curl", "--fail", "--silent", "--show-error",
                                           "--proto", "=https", "--max-time", "90", "--retry", "2",
                                           "--max-filesize", str(record["size"]), base + relative])
        if len(raw) != record["size"] or digest(raw) != record["sha256"]:
            raise ValueError("Checksum mismatch for retained marketplace file: " + relative)
        write_package(stage / relative, raw)


def copy_public_documents(stage):
    for relative, original in {**{path: path for path in PUBLIC_DOCUMENTS}, **PUBLIC_SDK_FILES}.items():
        source = ROOT / original
        if source.is_symlink() or not source.is_file():
            raise ValueError("A public authoring document must be an ordinary file: " + relative)
        destination = stage / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)
    guide = html.escape((ROOT / "AI_EXTENSION_GUIDE.md").read_text())
    # Escaped Markdown is readable without JS, preserves complete copyable code,
    # and cannot turn document content into executable HTML.
    (stage / "developer-guide.html").write_text("""<!doctype html>
<html lang="en"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="description" content="Create or customize a MacHelper source extension with your AI coding assistant.">
<title>AI Extension Guide — LocalAI BaseTools</title><link rel="icon" href="./assets/mac-helper.png" type="image/png"><link rel="stylesheet" href="./styles.css"></head>
<body><main class="shell guide-page"><a class="text-link" href="./#developers">← Back to the Extension Market</a>
<p class="eyebrow">CREATE &amp; CUSTOMIZE</p><h1>Build a tool with your AI.</h1>
<p class="guide-intro">Download this Markdown file and give it to your AI coding assistant. Ask it to create an independent MacHelper source extension, or open an installed tool with Edit Source and ask it to help change the behavior. The complete guide appears below in its original, copyable format.</p>
<div class="guide-actions"><a class="button button-dark" href="./AI_EXTENSION_GUIDE.md" download="AI_EXTENSION_GUIDE.md">Download AI_EXTENSION_GUIDE.md ↓</a><a class="text-link" href="./#browse">Explore source tools ↗</a></div>
<nav class="guide-references" aria-label="Extension reference documents"><a href="./docs/Source-Extensions.md" download>Source extension reference ↓</a><a href="./docs/Extension-Development.md" download>Development reference ↓</a><a href="./docs/MacHelper-Protocol.md" download>AI protocol reference ↓</a><a href="./docs/Native-Extensions.md" download>Native worker reference ↓</a><a href="./NativeExtensionSDK/MacHelperNativeSDK.swift" download>Swift worker SDK ↓</a></nav>
<article class="guide-document" aria-label="Complete AI extension guide"><pre>""" + guide + """</pre></article></main></body></html>\n""")


def source_runtime(manifest):
    runtime = manifest.get("runtime")
    if manifest.get("schemaVersion") != 2 or runtime not in {"javascript", "native"}:
        raise ValueError("Unsupported marketplace source runtime.")
    entry = manifest.get("entryPoint")
    if not isinstance(entry, str) or not entry.endswith(".swift" if runtime == "native" else ".js"):
        raise ValueError("The source entry point does not match its declared runtime.")
    permissions = manifest.get("permissions")
    if not isinstance(permissions, list) or ("native.execute" in permissions) != (runtime == "native"):
        raise ValueError("Native source requires native.execute; JavaScript cannot request it.")
    return runtime


def validate_source_files(manifest, files, *, require_prebuilt_worker=False):
    icon = manifest.get("icon")
    if icon is not None:
        if (not isinstance(icon, str) or not icon.endswith(".png") or len(icon.encode("utf-8")) > 512
                or len(icon.split("/")) > 12
                or not all(re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_. -]{0,119}", part) for part in icon.split("/"))):
            raise ValueError("The extension icon must use a safe relative PNG resource path.")
        art = files.get(icon, b"")
        if (not 33 <= len(art) <= 128 * 1024
                or not art.startswith(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")
                or not all(1 <= dimension <= 512 for dimension in struct.unpack_from(">II", art, 16))):
            raise ValueError("The extension icon must be a PNG of up to 512 pixels per side and 128 KiB.")
        offset = 8
        while offset + 12 <= len(art):
            size, kind = struct.unpack_from(">I4s", art, offset)
            offset += size + 12
            if kind == b"acTL":
                raise ValueError("The extension icon must be a static PNG.")
            if kind == b"IEND" and size == 0 and offset == len(art):
                break
        else:
            raise ValueError("The extension icon has incomplete PNG data.")
    entry = manifest["entryPoint"]
    if entry not in files:
        raise ValueError("The source package entry point is missing.")
    try:
        if not files[entry].decode("utf-8").strip():
            raise ValueError("The source entry point is empty.")
        if manifest["runtime"] == "native":
            swift_files = sorted(path for path in files if Path(path).suffix.lower() == ".swift")
            if swift_files != [entry]:
                raise ValueError("Native source packages require exactly one Swift entry; the SDK is supplied by MacHelper.")
            for name, data in files.items():
                if name != icon:
                    data.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ValueError("Native source packages and source entry points require UTF-8 text, not prebuilt binaries.") from error
    validate_prebuilt_worker(manifest, files[entry], required=require_prebuilt_worker)


    resource_suffixes = {".js", ".json", ".txt", ".md", ".prompt"}
    if manifest["runtime"] == "native":
        resource_suffixes.add(".swift")
    resources = {name: data for name, data in files.items()
                 if name != "discovery.json" and not name.lower().startswith("readme") and Path(name).suffix.lower() in resource_suffixes}
    if sum(map(len, resources.values())) > 96 * 1024:
        raise ValueError("The source runtime text resources exceed 96 KiB.")
    path = manifest.get("localizations")
    if path is not None:
        if not isinstance(path, str) or not path.endswith(".json") or len(path.encode("utf-8")) > 512 or \
                len(path.split("/")) > 12 or any(not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_. -]{0,119}", part) for part in path.split("/")):
            raise ValueError("The UI translation catalog must use a safe relative JSON resource path.")
        data = resources.get(path)
        if data is None or len(data) > 64 * 1024:
            raise ValueError("The UI translation catalog is missing or exceeds 64 KiB.")
        try:
            catalog = json.loads(data.decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as error:
            raise ValueError("The UI translation catalog must be UTF-8 JSON.") from error
        if not isinstance(catalog, dict) or type(catalog.get("schemaVersion")) is not int or catalog["schemaVersion"] != 1 or \
                not isinstance(catalog.get("translations"), dict) or len(catalog["translations"]) > 32:
            raise ValueError("The UI translation catalog is invalid.")
        for locale, table in catalog["translations"].items():
            if not re.fullmatch(r"[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8}){0,3}", locale) or not isinstance(table, dict) or len(table) > 256:
                raise ValueError("The UI translation catalog has invalid language tables.")
            for source, translation in table.items():
                if not isinstance(translation, str) or not source or not translation or \
                        len(source.encode("utf-8")) > 2000 or len(translation.encode("utf-8")) > 8000 or "\0" in source or "\0" in translation:
                    raise ValueError("The UI translation catalog has invalid labels.")


def validate_prebuilt_worker(manifest, source, *, required):
    if "prebuiltWorker" not in manifest:
        if required and manifest["runtime"] == "native":
            raise ValueError("Marketplace native tools require a prebuiltWorker declaration.")
        return
    if manifest["runtime"] != "native":
        raise ValueError("Only native source can declare a prebuiltWorker.")
    worker = manifest["prebuiltWorker"]
    fields = {"url", "sha256", "size", "sourceSHA256", "teamIdentifier", "architecture", "minimumOSVersion", "protocolVersion"}
    if not isinstance(worker, dict) or worker.keys() != fields:
        raise ValueError("Invalid prebuiltWorker fields.")
    url = worker["url"]
    if not pinned_github_source(url, raw=True) or urlsplit(url).path.split("/")[2].endswith(".git"):
        raise ValueError("The prebuiltWorker URL must be a direct GitHub raw path pinned to a full commit.")
    if not isinstance(worker["sha256"], str) or not re.fullmatch(r"[0-9a-f]{64}", worker["sha256"]):
        raise ValueError("The prebuiltWorker needs a lowercase SHA-256 digest.")
    if worker["sourceSHA256"] != hashlib.sha256(source).hexdigest():
        raise ValueError("The prebuiltWorker sourceSHA256 must match the exact Swift entry file bytes.")
    if type(worker["size"]) is not int or not 0 < worker["size"] <= 64 * 1024 * 1024:
        raise ValueError("The prebuiltWorker needs a positive byte size of at most 64 MiB.")
    if not isinstance(worker["teamIdentifier"], str) or not re.fullmatch(r"[A-Z0-9]{10}", worker["teamIdentifier"]):
        raise ValueError("The prebuiltWorker needs a 10-character Developer ID Team ID.")
    version = worker["minimumOSVersion"]
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]{1,2}\.[0-9]{1,2}(?:\.[0-9]{1,2})?", version) or int(version.split(".")[0]) == 0:
        raise ValueError("The prebuiltWorker has an invalid minimum macOS version.")
    if worker["architecture"] not in ("arm64", "x86_64") or type(worker["protocolVersion"]) is not int or worker["protocolVersion"] != 1:
        raise ValueError("The prebuiltWorker needs a supported architecture and worker protocol version 1.")


def validate_registered_files(manifest, files):
    runtime = source_runtime(manifest)
    validate_source_files(manifest, files, require_prebuilt_worker=True)
    allowed = {"selection.read", "selection.replace", "selection.paste", "clipboard.read", "ai.transform", "ui.panel",
               "companion.message"}
    if runtime == "native":
        allowed.add("native.execute")
    declared = manifest["permissions"]
    if any(not isinstance(item, str) or item not in allowed for item in declared) or len(set(declared)) != len(declared):
        raise ValueError("Registered source declares unsupported or duplicate permissions.")
    permissions = set(declared)
    if ("selection.replace" in permissions and "selection.read" not in permissions
            or "selection.paste" in permissions and not {"selection.read", "selection.replace"} <= permissions):
        raise ValueError("Registered source is missing the selection permissions required for Apply.")
    schema = manifest.get("settingsSchema")
    if schema is not None and (not isinstance(schema, str) or schema not in files):
        raise ValueError("The declared settings schema is missing from registered source.")
    commands = manifest.get("commands")
    if not isinstance(commands, list) or not 1 <= len(commands) <= 16:
        raise ValueError("Registered source requires between 1 and 16 commands.")
    identifiers = set()
    for command in commands:
        if not isinstance(command, dict):
            raise ValueError("Invalid registered extension command.")
        identifier, title, trigger = (command.get(key) for key in ("identifier", "title", "trigger"))
        if (not isinstance(identifier, str) or not re.fullmatch(r"[a-z][a-z0-9-]{0,47}", identifier)
                or identifier in identifiers or not isinstance(title, str) or not title.strip()
                or len(title.encode("utf-8")) > 160
                or any(unicodedata.category(char) in {"Cc", "Cf"} for char in title)
                or trigger not in ("selection", "manual", "companion")
                or (trigger == "selection" and "selection.read" not in permissions)):
            raise ValueError("Invalid registered extension command.")
        symbol = command.get("systemSymbolName")
        if symbol is not None and (not isinstance(symbol, str) or not re.fullmatch(r"[a-z0-9][a-z0-9.-]{0,99}", symbol)):
            raise ValueError("Invalid registered extension command icon.")
        identifiers.add(identifier)

    companion = manifest.get("companion")
    has_companion_permission = "companion.message" in permissions
    has_companion_command = any(command["trigger"] == "companion" for command in commands)
    if companion is not None or has_companion_permission or has_companion_command:
        if not isinstance(companion, dict) or not has_companion_permission or not has_companion_command:
            raise ValueError("Companion commands require a companion declaration and companion.message permission.")
        validate_browser_companions(companion)


def validate_browser_companions(companion):
    browsers = companion.get("browsers")
    requirement = "Marketplace browser companions must include Chrome, Edge, and Safari."
    if companion.get("chromeExtensionID") is not None or not isinstance(browsers, list) or len(browsers) > 4:
        raise ValueError(requirement + " Declare one companion per browser in companion.browsers.")
    identifiers = {
        "chrome": r"[a-p]{32}",
        "edge": r"[a-p]{32}",
        "firefox": r"(?:[A-Za-z0-9._-]*@[A-Za-z0-9._-]+|\{[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\})",
        "safari": r"[A-Za-z0-9][A-Za-z0-9-]*(?:\.[A-Za-z0-9][A-Za-z0-9-]*)+",
    }
    declared = set()
    for item in browsers:
        if not isinstance(item, dict):
            raise ValueError("Invalid browser companion descriptor.")
        browser, identifier = item.get("browser"), item.get("identifier")
        if (not isinstance(browser, str) or browser not in identifiers or browser in declared
                or not isinstance(identifier, str) or len(identifier.encode("utf-8")) > (80 if browser == "firefox" else 128)
                or not re.fullmatch(identifiers[browser], identifier)):
            raise ValueError("Invalid or duplicate browser companion identity.")
        declared.add(browser)
        validate_browser_companion_links(browser, identifier, item)

    required = {"chrome": "Chrome", "edge": "Edge", "safari": "Safari"}
    missing = [name for browser, name in required.items() if browser not in declared]
    if missing:
        raise ValueError(requirement + " Missing " + ", ".join(missing) + ".")


def validate_browser_companion_links(browser, identifier, item):
    store = item.get("storeURL")
    if store is not None:
        store_patterns = {
            "chrome": rf"chromewebstore\.google\.com/detail/(?:[A-Za-z0-9_-]+/)?{re.escape(identifier)}/?",
            "edge": rf"microsoftedge\.microsoft\.com/addons/detail/(?:[A-Za-z0-9_-]+/)?{re.escape(identifier)}/?",
            "firefox": r"addons\.mozilla\.org/(?:[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*/)?firefox/addon/[A-Za-z0-9_-]+/?",
            "safari": r"apps\.apple\.com/(?:[A-Za-z]{2}/)?app/(?:[A-Za-z0-9_-]+/)?id[0-9]+/?",
        }
        if not isinstance(store, str) or len(store) > 2048 or not re.fullmatch("https://" + store_patterns[browser], store):
            raise ValueError("A browser companion must link to its official store listing.")
    source, package, checksum = (item.get(name) for name in ("sourceURL", "packageURL", "packageSHA256"))
    if source is not None and not pinned_browser_source(source, raw=False):
        raise ValueError("Browser companion source must be a pinned GitHub file or folder.")
    if package is not None or checksum is not None:
        if (browser == "safari" or not pinned_browser_source(package, raw=True)
                or not isinstance(checksum, str) or not re.fullmatch(r"[0-9a-f]{64}", checksum)):
            raise ValueError("The browser companion development package needs a pinned GitHub JSON file and SHA-256.")


def pinned_browser_source(address, *, raw):
    return pinned_github_source(address, raw=raw) and (not raw or address.endswith(".json"))


def pinned_github_source(address, *, raw):
    host = r"raw\.githubusercontent\.com" if raw else r"github\.com"
    ref = r"[0-9a-f]{40}" if raw else r"(?:tree|blob)/[0-9a-f]{40}"
    pattern = rf"https://{host}/[A-Za-z0-9-]{{1,39}}/[A-Za-z0-9_.-]{{1,100}}/{ref}(?:/[A-Za-z0-9_.-]+)+"
    return (isinstance(address, str) and len(address) <= 2048 and re.fullmatch(pattern, address)
            and all(part not in {".", ".."} for part in urlsplit(address).path.split("/")))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def json_file(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def historical_files(folder=None):
    """Retain bounded public package bytes; never import arbitrary release files."""
    folder = folder or ROOT / "legacy" / "MarketplacePackages"
    if folder.is_symlink():
        raise ValueError("Historical packages cannot be a symbolic link.")
    if not folder.exists():
        return {}
    if not folder.is_dir():
        raise ValueError("Historical packages must be an ordinary directory.")
    result = {}
    for path in sorted(folder.rglob("*")):
        relative = path.relative_to(folder)
        if relative.parts[0] != "packages" or any(part.startswith(".") for part in relative.parts):
            raise ValueError("Historical files must use non-hidden packages/ paths: " + str(relative))
        mode = path.lstat().st_mode
        if stat.S_ISDIR(mode):
            continue
        if len(relative.parts) < 2 or not stat.S_ISREG(mode):
            raise ValueError("Historical packages cannot contain links or special files: " + str(relative))
        limit = 4 * 1024 * 1024 if relative.suffix == ".zip" else 512 * 1024
        if path.stat().st_size > limit:
            raise ValueError("Historical package file exceeds its limit: " + str(relative))
        result[relative.as_posix()] = path.read_bytes()
        if len(result) > 256 or sum(map(len, result.values())) > 8 * 1024 * 1024:
            raise ValueError("Historical package inventory exceeds its limits.")
    return result


def write_package(path, data):
    """Published versioned paths are immutable, including retained releases."""
    if path.exists() and path.read_bytes() != data:
        raise ValueError("A build cannot replace published package bytes: " + str(path))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


def source_files(folder):
    """Package every ordinary non-hidden source file, including docs/licenses."""
    result = {}
    for path in sorted(folder.rglob("*")):
        relative = path.relative_to(folder)
        if relative.parts[0] == "marketplace" or any(part.startswith(".") or part in {"node_modules", "__pycache__"} for part in relative.parts):
            continue
        if path.is_symlink():
            raise ValueError("Source downloads cannot contain symbolic links: " + str(relative))
        if path.is_file():
            data = path.read_bytes()
            if len(data) > 512 * 1024:
                raise ValueError("An extension source file exceeds the package limit: " + str(relative))
            result[relative.as_posix()] = data
    if not result or len(result) > 128 or sum(map(len, result.values())) > 4 * 1024 * 1024:
        raise ValueError("The source inventory is empty or exceeds its package limits: " + folder.name)
    return result


def write_source_zip(path, folder_name, files):
    """Stable archives make source checksums reproducible across deployments."""
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name, data in sorted(files.items()):
            item = zipfile.ZipInfo(folder_name + "/" + name, date_time=(2026, 1, 1, 0, 0, 0))
            item.compress_type = zipfile.ZIP_DEFLATED
            item.external_attr = 0o100644 << 16
            archive.writestr(item, data)
    write_package(path, buffer.getvalue())


def updated_at(folder):
    result = subprocess.run(["git", "log", "-1", "--format=%cI", "--", str(folder.relative_to(ROOT))],
                            cwd=ROOT, text=True, capture_output=True)
    if result.returncode == 0 and result.stdout.strip():
        return result.stdout.strip().split("T", 1)[0]
    return datetime.fromtimestamp(max(p.stat().st_mtime for p in folder.rglob("*") if p.is_file()), timezone.utc).date().isoformat()


def build_legacy_catalog(stage, config, allow_legacy_discovery):
    discovery_index, _ = write_discovery_index(ROOT, stage, config, allow_legacy_discovery)
    discovery_by_id = {item["id"]: item for item in discovery_index["extensions"]}
    catalog = {"schemaVersion": 1, "extensions": []}
    tools = []
    known = config.get("tools", {})
    seen_ids = set()
    seen_slugs = set()
    for folder in sorted((ROOT / "Extensions").iterdir()):
        if not folder.is_dir() or folder.name.startswith(".") or folder.name in config.get("retiredTools", []):
            continue
        metadata = known.get(folder.name, {})
        native_manifest = folder / "extension.json"
        browser_manifest = folder / "manifest.json"
        if native_manifest.exists():
            manifest = json.loads(native_manifest.read_text())
            runtime = source_runtime(manifest)
            kind = "mac-source"
            identifier = manifest["identifier"]
            name = manifest["displayName"]
            summary = manifest["summary"]
            permissions = manifest["permissions"]
            platforms = ["macOS"]
        elif browser_manifest.exists():
            manifest = json.loads(browser_manifest.read_text())
            kind = "browser"
            runtime = "browser"
            identifier = metadata.get("id", "com.localaibasetools." + folder.name.lower())
            name = manifest["name"]
            summary = manifest["description"]
            permissions = manifest.get("permissions", [])
            platforms = ["macOS", "Chrome", "Edge"]
        else:
            raise ValueError("An extension directory has no supported manifest: " + folder.name)
        discovery = read_descriptor(folder, {"summary": summary}, allow_legacy_discovery)
        if kind == "browser":
            identifier = discovery.get("identifier", identifier)
        platforms = discovery["platforms"]
        version = manifest["version"]
        if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?", version):
            raise ValueError("The source version must be a safe semantic version: " + folder.name)
        if not isinstance(identifier, str) or not re.fullmatch(r"[a-z][a-z0-9-]*(?:\.[a-z0-9-]+)+", identifier) or len(identifier) > 128:
            raise ValueError("The source identifier must use reverse-domain notation: " + folder.name)
        slug = metadata.get("slug", folder.name.lower())
        if not slug or any(char not in "abcdefghijklmnopqrstuvwxyz0123456789-" for char in slug):
            raise ValueError("The extension slug is not URL-safe: " + slug)
        if identifier in seen_ids or slug in seen_slugs:
            raise ValueError("Duplicate extension identifier or slug.")
        seen_ids.add(identifier); seen_slugs.add(slug)
        files = source_files(folder)
        if kind == "mac-source":
            validate_source_files(manifest, files)
            inventory = []
            for relative, data in files.items():
                url = "packages/" + slug + "/" + quote(version, safe="") + "/" + quote(relative, safe="/")
                destination = stage / "packages" / slug / version / relative
                write_package(destination, data)
                inventory.append({"path": relative, "url": url, "sha256": digest(data), "size": len(data)})
            catalog["extensions"].append({
                "identifier": identifier, "displayName": name, "version": version,
                "summary": summary, "files": inventory,
            })
            package_name = "packages/" + slug + "-" + version + ".macsource.zip"
            write_source_zip(stage / package_name, identifier + ".macsource", files)
        else:
            package_name = "packages/" + slug + "-" + version + ".zip"
            complete = dict(files)
            complete.setdefault("LICENSE", (ROOT / "LICENSE").read_bytes())
            complete.setdefault("README.md", ("# " + name + "\n\n" + summary + "\n\n" +
                "\n".join(str(i + 1) + ". " + step for i, step in enumerate(discovery.get("installSteps", []))) +
                "\n\nComplete source: " + config["sourceUrl"] + "/tree/main/Extensions/" + folder.name + "\n").encode())
            write_source_zip(stage / package_name, folder.name, complete)
        item = {
            "id": identifier, "slug": slug, "name": name, "version": version,
            "summary": summary, "description": discovery["description"],
            "category": metadata.get("category", "Productivity"), "platforms": platforms,
            "kind": kind, "runtime": runtime,
            "icon": metadata.get("icon", "assets/mac-helper.png"),
            "screenshots": metadata.get("screenshots", []), "features": discovery["capabilities"],
            "keywords": discovery["keywords"], "exampleQueries": discovery["exampleQueries"],
            "limitations": discovery["limitations"], "translations": discovery["translations"],
            "permissions": permissions, "installSteps": discovery.get("installSteps", []),
            "sourceUrl": config["sourceUrl"] + "/tree/main/Extensions/" + quote(folder.name),
            "packageUrl": package_name, "packageSha256": digest((stage / package_name).read_bytes()),
            "packageSize": (stage / package_name).stat().st_size,
            "catalogUrl": "catalog.json" if kind == "mac-source" else None,
            "license": "MIT", "author": "LocalAIBaseTools contributors", "updatedAt": updated_at(folder),
        }
        if item["id"] not in discovery_by_id:
            raise ValueError("Published tool is missing from discovery metadata.")
        tools.append(item)
    return tools, catalog


def build(output, app, without_app=False, allow_legacy_discovery=False, local_sources=False, retained_from=None,
          notary_profile=None, developer_id=None):
    config = json.loads((HERE / "marketplace.config.json").read_text())
    mac = dict(config["macHelper"])
    require_notarization = mac.get("notarized", False)
    if type(require_notarization) is not bool:
        raise ValueError("macHelper.notarized must be a boolean.")
    include_installer = installer_enabled(mac)
    if developer_id is not None and not notary_profile:
        raise ValueError("--developer-id requires --notary-profile.")
    if notary_profile is not None:
        if not notary_profile.strip() or without_app or local_sources or not require_notarization:
            raise ValueError("Use a Keychain profile with a public app build and macHelper.notarized set to true.")
        if versioned_download(mac["version"]) in retained_manifest():
            raise ValueError("This release is already pinned. Choose a new MacHelper version for notarization.")
        identity = developer_id_identity(developer_id)
    base = config["baseUrl"]
    parsed = urlsplit(base)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password or parsed.query or parsed.fragment or not base.endswith("/"):
        raise ValueError("The published marketplace baseUrl must be an absolute HTTPS directory URL.")
    output = output.resolve()
    if output == HERE or HERE not in output.parents or output.name != "dist":
        raise ValueError("The build output must be a dist directory inside ExtensionMarket-website.")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".market-build-", dir=HERE) as temporary:
        stage = Path(temporary) / "site"
        stage.mkdir()
        for relative, data in historical_files().items():
            write_package(stage / relative, data)
        for filename in ["index.html", "styles.css", "locales.js", "i18n.js", "app.js"]:
            shutil.copy2(HERE / filename, stage / filename)
        if verification := config.get("googleVerificationFile"):
            if not re.fullmatch(r"google[0-9a-f]{16}\.html", verification):
                raise ValueError("Invalid Search Console verification filename.")
            (stage / verification).write_bytes(f"google-site-verification: {verification}".encode("ascii"))
        shutil.copytree(HERE / "assets", stage / "assets")
        shutil.copy2(ROOT / "MacHelper/Assets/AppIcon.png", stage / "assets/mac-helper.png")
        copy_public_documents(stage)
        registry = HERE / "registry.json"
        if registry.is_file():
            sources = read_registry(registry, local_root=ROOT if local_sources else None)
            tools, catalog, entries = collect_publications(sources, validate_registered_files)
            write_discovery_documents(stage, *discovery_documents(entries))
        else:
            tools, catalog = build_legacy_catalog(stage, config, allow_legacy_discovery)
        mac.setdefault("sourceUrl", config["sourceUrl"])
        mac.update({"marketplaceUrl": base,
                    "downloadUrl": UNIVERSAL_DOWNLOAD, "available": not without_app})
        if not without_app:
            info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
            if info.get("CFBundleIdentifier") != "com.localaibasetools.mac-helper" or info.get("CFBundleShortVersionString") != mac["version"]:
                raise ValueError("Build the matching MacHelper " + mac["version"] + " app before publishing its download.")
            if mac.get("architecture") != "Apple Silicon and Intel" or info.get("LSMinimumSystemVersion") != "14.0":
                raise ValueError("Expected the Universal MacHelper build for macOS 14+.")
            retain_public_files(stage, retained_from or output, base, mac["version"] if include_installer else None)
            versioned = stage / versioned_download(mac["version"])
            if not versioned.exists():
                versioned.parent.mkdir(parents=True, exist_ok=True)
                if notary_profile:
                    notarize_app(app, versioned, notary_profile, identity)
                else:
                    archive_app(app, versioned)
            # Promote the exact artifact tested on both architectures. Repacking a
            # frozen release could change its ZIP bytes or code signature.
            check_universal_archive(versioned)
            if require_notarization:
                verify_notarized_archive(versioned)
            destination = stage / UNIVERSAL_DOWNLOAD
            shutil.copyfile(versioned, destination)
            if include_installer:
                from installer import verify_installer
                package = stage / versioned_installer(mac["version"])
                verify_installer(package, versioned)
                mac.update(downloadUrl=UNIVERSAL_INSTALLER, zipUrl=UNIVERSAL_DOWNLOAD,
                           zipSha256=digest(destination.read_bytes()), zipSize=destination.stat().st_size)
                destination = stage / UNIVERSAL_INSTALLER
                shutil.copyfile(package, destination)
            mac["sha256"] = digest(destination.read_bytes())
            mac["size"] = destination.stat().st_size
        else:
            mac["downloadUrl"] = None
        json_file(stage / "catalog.json", catalog)
        data = {"schemaVersion": 1, "name": config["name"], "extensions": tools, "macHelper": mac}
        if local_sources:
            data["developmentSources"] = True
        json_file(stage / "data/extensions.json", data)
        (stage / "robots.txt").write_text("User-agent: *\nAllow: /\n")
        # A failed build never replaces the last complete website.
        previous = output.with_name(".previous-market-build")
        if previous.exists(): shutil.rmtree(previous)
        if output.exists(): output.rename(previous)
        try: stage.rename(output)
        except BaseException:
            if previous.exists(): previous.rename(output)
            raise
        if previous.exists(): shutil.rmtree(previous)
    return tools, mac


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=HERE / "dist")
    parser.add_argument("--app", type=Path, default=ROOT / "dist/MacHelper.app")
    parser.add_argument("--without-app", action="store_true", help="Local website development only; omits the app download.")
    parser.add_argument("--local-sources", action="store_true", help="Preview working-tree first-party files. This output cannot be deployed.")
    parser.add_argument("--retained-from", type=Path, help="Use a previous public site as a source of checksum-pinned historical downloads and reviewer files.")
    parser.add_argument("--notary-profile", help="Sign a new public release and submit it to Apple using this notarytool Keychain profile.")
    parser.add_argument("--developer-id", help="Select a Developer ID Application certificate by SHA-1 fingerprint.")
    args = parser.parse_args()
    try:
        tools, mac = build(args.output, args.app, args.without_app, local_sources=args.local_sources,
                           retained_from=args.retained_from, notary_profile=args.notary_profile,
                           developer_id=args.developer_id)
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, "Marketplace build failed: " + str(error) + "\n")
    print("Built", args.output, "with", len(tools), "extensions and", len([t for t in tools if t["kind"] == "mac-source"]), "installable MacHelper extensions.")
    print("MacHelper download:", "included" if mac["available"] else "omitted for local development")


if __name__ == "__main__":
    main()
