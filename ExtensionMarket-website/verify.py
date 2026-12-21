#!/usr/bin/env python3
"""Check the actual public build, full source archives, and downloadable app."""
import argparse
import hashlib
import html
import json
import plistlib
import subprocess
import sys
import zipfile
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from discovery import build_discovery_index, build_registered_discovery_index, discovery_documents, read_descriptor
from build import (PUBLIC_DOCUMENTS, PUBLIC_SDK_FILES, UNIVERSAL_DOWNLOAD, UNIVERSAL_INSTALLER, check_universal_archive,
                   historical_files, installer_enabled, retained_manifest, source_runtime, validate_registered_files,
                   verify_notarized_archive, versioned_download, versioned_installer)
from github_publication import collect_publications
from github_registry import read_registry

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent


def verify_downloads(helper, release, public_file):
    """Verify each public alias against its metadata and versioned bytes, then return the app ZIP."""
    version = helper["version"]
    assert version == release["version"]
    assert helper["architecture"] == release["architecture"] == "Apple Silicon and Intel"
    assert helper.get("notarized", False) is release.get("notarized", False)
    include_installer = installer_enabled(release)
    assert installer_enabled(helper) is include_installer
    for relative, record in retained_manifest(version if include_installer else None).items():
        retained = public_file(relative)
        assert retained.stat().st_size == record["size"] and hashlib.sha256(retained.read_bytes()).hexdigest() == record["sha256"], relative

    def download(alias, versioned, size, sha256):
        path = public_file(alias)
        assert path.stat().st_size == size and hashlib.sha256(path.read_bytes()).hexdigest() == sha256, alias
        assert path.read_bytes() == public_file(versioned).read_bytes(), "Universal release and alias differ: " + alias
        return path

    assert helper["downloadUrl"] == (UNIVERSAL_INSTALLER if include_installer else UNIVERSAL_DOWNLOAD)
    if include_installer:
        assert helper["zipUrl"] == UNIVERSAL_DOWNLOAD
        installer = download(UNIVERSAL_INSTALLER, versioned_installer(version), helper["size"], helper["sha256"])
        archive = download(UNIVERSAL_DOWNLOAD, versioned_download(version), helper["zipSize"], helper["zipSha256"])
    else:
        archive = download(UNIVERSAL_DOWNLOAD, versioned_download(version), helper["size"], helper["sha256"])
    check_universal_archive(archive)
    if helper.get("notarized"):
        verify_notarized_archive(archive)
        print("PASS the downloaded MacHelper app has a valid signature, stapled ticket and Gatekeeper assessment")
    if include_installer:
        from installer import verify_installer
        verify_installer(installer, archive)
        print("PASS the signed and notarized MacHelper installer contains the same app as the ZIP")
    return archive


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dist", type=Path, default=HERE / "dist")
    parser.add_argument("--local-sources", action="store_true", help="Check an explicit first-party developer build.")
    args = parser.parse_args()
    site = args.dist
    data = json.loads((site / "data/extensions.json").read_text())
    catalog = json.loads((site / "catalog.json").read_text())
    config = json.loads((HERE / "marketplace.config.json").read_text())
    if verification := config.get("googleVerificationFile"):
        assert (site / verification).read_bytes() == f"google-site-verification: {verification}".encode("ascii")
    assert data["schemaVersion"] == catalog["schemaVersion"] == 1
    assert len({tool["id"] for tool in data["extensions"]}) == len(data["extensions"])
    assert len({tool["slug"] for tool in data["extensions"]}) == len(data["extensions"])
    registry = HERE / "registry.json"
    registered = registry.is_file()
    assert data.get("developmentSources", False) == args.local_sources, "Use the matching source mode."
    if registered:
        sources = read_registry(registry, local_root=ROOT if args.local_sources else None)
        expected_tools, expected_catalog, expected_entries = collect_publications(sources, validate_registered_files)
        assert data["extensions"] == expected_tools and catalog == expected_catalog, "The published data does not match the approved source revisions."
        expected_index, _ = discovery_documents(expected_entries)
    else:
        folders = [p for p in (ROOT / "Extensions").iterdir() if p.is_dir() and not p.name.startswith(".") and p.name not in config.get("retiredTools", [])]
        assert len(folders) == len(data["extensions"]), "The website must list every current extension directory."
        expected_index, _ = build_discovery_index(ROOT, config)
    index_bytes = (site / "discovery-index.json").read_bytes()
    index = json.loads(index_bytes)
    discovery_manifest = json.loads((site / "discovery-manifest.json").read_bytes())
    assert index["extensions"] == expected_index["extensions"] and index["revision"] == expected_index["revision"]
    assert discovery_manifest["schemaVersion"] == index["schemaVersion"] == 1
    assert discovery_manifest["revision"] == index["revision"] and discovery_manifest["updatedAt"] == index["updatedAt"]
    assert discovery_manifest["indexUrl"] == "discovery-index.json"
    assert discovery_manifest["sha256"] == hashlib.sha256(index_bytes).hexdigest() and discovery_manifest["size"] == len(index_bytes)
    indexed = {entry["id"]: entry for entry in index["extensions"]}
    for tool in data["extensions"]:
        entry = indexed[tool["id"]]
        assert all(tool[key] == entry[key] for key in ["slug","name","version","summary","description","platforms","runtime","kind","translations","keywords","exampleQueries","limitations"])
        assert tool["features"] == entry["capabilities"]
        assert not set(entry) & {"files","source","code","screenshots","packageUrl"}, "Discovery must contain metadata only."
    print("PASS every current extension has consistent source-owned discovery metadata and verified index hashes")

    for relative, original in {**{path: path for path in PUBLIC_DOCUMENTS}, **PUBLIC_SDK_FILES}.items():
        assert (site / relative).read_bytes() == (ROOT / original).read_bytes(), relative
    assert {path.relative_to(site / "docs").as_posix() for path in (site / "docs").rglob("*") if path.is_file()} == {
        relative.removeprefix("docs/") for relative in PUBLIC_DOCUMENTS if relative.startswith("docs/")
    }, "Only allowlisted extension references may be published in docs/."
    assert not any(path.name == "AI_DEPLOYMENT.md" for path in site.rglob("*")), "Private deployment runbook entered the public website."
    guide = (ROOT / "AI_EXTENSION_GUIDE.md").read_text()
    assert html.escape(guide) in (site / "developer-guide.html").read_text(), "The readable AI guide differs from the downloadable source."
    print("PASS the AI guide and allowlisted public references match source; the private runbook is excluded")

    def public_file(relative):
        assert isinstance(relative, str) and not urlsplit(relative).scheme and not relative.startswith("/")
        assert all(part not in {"", ".", ".."} for part in relative.split("/"))
        assert urljoin(config["baseUrl"], relative).startswith(config["baseUrl"])
        path = site / relative
        assert path.is_file() and path.stat().st_size > 0, relative
        return path

    history = historical_files()
    for relative, raw in history.items():
        assert public_file(relative).read_bytes() == raw, "Historical package changed: " + relative
    print("PASS", len(history), "historical package files remain byte-identical at their published paths")

    if registered:
        public_packages = {path.relative_to(site).as_posix() for path in (site / "packages").rglob("*") if path.is_file()}
        assert public_packages == set(history), "Registered GitHub extensions must not be mirrored to website package paths."
        print("PASS pinned GitHub previews and source inventories match approved revisions; only historical packages are hosted")
    else:
        entries = {entry["identifier"]: entry for entry in catalog["extensions"]}
        for tool in data["extensions"]:
            public_file(tool["icon"])
            for screenshot in tool["screenshots"]: public_file(screenshot["src"])
            package = public_file(tool["packageUrl"])
            assert hashlib.sha256(package.read_bytes()).hexdigest() == tool["packageSha256"]
            assert package.stat().st_size == tool["packageSize"]
            with zipfile.ZipFile(package) as archive:
                assert all(not name.startswith("/") and ".." not in Path(name).parts for name in archive.namelist())
                assert all(Path(name).name != "AI_DEPLOYMENT.md" for name in archive.namelist()), "Private deployment runbook entered a source ZIP."
                if tool["kind"] == "mac-source":
                    entry = entries[tool["id"]]
                    prefix = tool["id"] + ".macsource/"
                    assert set(archive.namelist()) == {prefix + item["path"] for item in entry["files"]}
                    source = next(folder for folder in folders if (folder / "extension.json").exists() and json.loads((folder / "extension.json").read_text())["identifier"] == tool["id"])
                    manifest = json.loads((source / "extension.json").read_text())
                    assert source_runtime(manifest) == tool["runtime"]
                    for item in entry["files"]:
                        raw = public_file(item["url"]).read_bytes()
                        assert hashlib.sha256(raw).hexdigest() == item["sha256"] and len(raw) == item["size"]
                        assert archive.read(prefix + item["path"]) == raw
                        assert (source / item["path"]).read_bytes() == raw
                    assert {manifest["entryPoint"], "extension.json", "README.md", "LICENSE"}.issubset({item["path"] for item in entry["files"]})
                else:
                    source = next(folder for folder in folders if (folder / "manifest.json").exists() and read_descriptor(folder).get("identifier", config.get("tools", {}).get(folder.name, {}).get("id", "com.localaibasetools." + folder.name.lower())) == tool["id"])
                    prefix = source.name + "/"
                    for original in source.rglob("*"):
                        if original.is_file() and not any(part.startswith(".") or part in {"node_modules","__pycache__"} for part in original.relative_to(source).parts):
                            assert archive.read(prefix + original.relative_to(source).as_posix()) == original.read_bytes()
                    manifest = json.loads(archive.read(prefix + "manifest.json"))
                    paths = {manifest["background"]["service_worker"]}
                    if manifest.get("action", {}).get("default_popup"): paths.add(manifest["action"]["default_popup"])
                    for content in manifest.get("content_scripts", []): paths.update(content.get("js", []) + content.get("css", []))
                    assert all(prefix + path in archive.namelist() for path in paths)
                    assert prefix + "LICENSE" in archive.namelist() and prefix + "README.md" in archive.namelist()
        print("PASS source inventories, ZIP contents, hashes, icons, and previews match the actual projects")
        print("PASS all download and asset URLs remain within the mounted marketplace prefix")

    helper = data["macHelper"]
    assert helper["sourceUrl"] == config["macHelper"].get("sourceUrl", config["sourceUrl"]), "MacHelper must link to its matching source."
    if helper["available"]:
        package = verify_downloads(helper, config["macHelper"], public_file)
        with zipfile.ZipFile(package) as archive:
            app_info = plistlib.loads(archive.read("MacHelper.app/Contents/Info.plist"))
            assert app_info["CFBundleIdentifier"] == "com.localaibasetools.mac-helper"
            assert app_info["CFBundleShortVersionString"] == helper["version"]
            assert app_info["LSMinimumSystemVersion"] == "14.0"
            assert app_info["MacHelperMarketplaceURL"] == config["baseUrl"]
            assert app_info.get("PoeOAuthClientID") == config.get("poeOAuthClientID"), "The packaged Poe client ID differs from the publisher configuration."
            assert any("machelper" in item["CFBundleURLSchemes"] for item in app_info["CFBundleURLTypes"])
            assert "MacHelper.app/Contents/Resources/AppIcon.icns" in archive.namelist()
            locales = {path.stem: path for path in (ROOT / "MacHelper/Runtime/Localization").glob("*.json")}
            assert set(app_info["CFBundleLocalizations"]) == set(locales), "App language metadata is stale."
            for code, source in locales.items():
                assert archive.read("MacHelper.app/Contents/Resources/Localization/" + code + ".json") == source.read_bytes(), "App language catalog is stale: " + code
            for relative, original in {**{path: path for path in PUBLIC_DOCUMENTS}, **PUBLIC_SDK_FILES}.items():
                assert archive.read("MacHelper.app/Contents/Resources/" + relative) == (ROOT / original).read_bytes(), "App guide/reference is stale: " + relative
            bundled_index_bytes = archive.read("MacHelper.app/Contents/Resources/Discovery/discovery-index.json")
            bundled_index = json.loads(bundled_index_bytes)
            bundled_manifest = json.loads(archive.read("MacHelper.app/Contents/Resources/Discovery/discovery-manifest.json"))
            expected_seed = expected_index
            if registered and args.local_sources:
                expected_seed, _ = build_registered_discovery_index(read_registry(registry))
            assert bundled_index["extensions"] == expected_seed["extensions"] and bundled_index["revision"] == expected_seed["revision"], "The app discovery seed is stale."
            assert bundled_manifest["revision"] == bundled_index["revision"] and bundled_manifest["updatedAt"] == bundled_index["updatedAt"]
            assert bundled_manifest["sha256"] == hashlib.sha256(bundled_index_bytes).hexdigest() and bundled_manifest["size"] == len(bundled_index_bytes)
            assert "MacHelper.app/Contents/Resources/Discovery/discovery-config.json" in archive.namelist()
            assert not any(name.startswith(("MacHelper.app/Contents/Resources/SourceCatalog/", "MacHelper.app/Contents/Resources/SourceSeeds/"))
                           for name in archive.namelist()), "The app download must not contain an extension catalog or source seed."
            assert any(name.startswith("MacHelper.app/Contents/Resources/DiscoveryPrompts/") and name.endswith(".txt") for name in archive.namelist())
            assert all(Path(name).name != "AI_DEPLOYMENT.md" for name in archive.namelist()), "Private deployment runbook entered the app download."
            assert not any(name.endswith("/settings.json") or "/.env" in name for name in archive.namelist())
        print("PASS Universal MacHelper download has macOS 14 arm64 and x86_64 slices in every executable. Historical host and reviewer files are byte-identical.")
    else: print("SKIP developer-only build without the MacHelper download")


if __name__ == "__main__":
    try: main()
    except (AssertionError, KeyError, ValueError, OSError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
        print("Marketplace verification failed: " + str(error), file=sys.stderr)
        sys.exit(1)
