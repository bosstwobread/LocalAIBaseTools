#!/usr/bin/env python3
"""Build a portable WindowsHelper, stage only its files + public fixtures via Parallels stdin, run the checks."""

import argparse
import hashlib
import json
import os
import re
import subprocess as sp
import tempfile
import zipfile
from pathlib import Path
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parents[1]
CATALOG = "https://local-ai-extension.nelson007.com/catalog.json"


def windows(vm, script, data=None, timeout=300):
    process = sp.run(
        [
            "prlctl",
            "exec",
            vm,
            "--current-user",
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "$ErrorActionPreference='Stop';" + script,
        ],
        stdin=None if data is None else data,
        timeout=timeout,
        check=False,
    )
    if process.returncode:
        raise SystemExit(f"Guest command failed ({process.returncode})")


def fetch(url):
    return sp.check_output(
        [
            "curl",
            "--fail",
            "--silent",
            "--show-error",
            "--retry",
            "2",
            "--max-time",
            "35",
            "--max-filesize",
            "1048576",
            "--proto",
            "=https",
            url,
        ]
    )


def fixtures(z):
    # Match the currently published release even if a sibling checkout is ahead.
    catalog = fetch(CATALOG)
    z.writestr("TestPackages/catalog.json", catalog)
    for entry in json.loads(catalog)["extensions"]:
        for f in entry["files"]:
            match = re.fullmatch(
                r"https://raw\.githubusercontent\.com/bosstwobread/([A-Za-z0-9_-]+)/([a-f0-9]{40})/MacHelperExtension/([A-Za-z0-9._/-]+)",
                f["url"],
            )
            if (
                not match
                or match[3] != f["path"]
                or not all(p not in ("", ".", "..") for p in match[3].split("/"))
            ):
                raise ValueError("unexpected package file")
            checkout = ROOT.parent / match[1]
            data = None
            if (checkout / ".git").is_dir():
                result = sp.run(
                    ["git", "-C", str(checkout), "show", match[2] + ":MacHelperExtension/" + match[3]],
                    capture_output=True,
                    check=False,
                )
                if not result.returncode:
                    data = result.stdout
            if data is None:
                data = fetch(f["url"])
            if len(data) != f["size"] or hashlib.sha256(data).hexdigest() != f["sha256"]:
                raise ValueError("catalog mismatch")
            z.writestr("TestPackages/" + match[1] + "/" + match[3], data)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--rid", choices=["win-arm64", "win-x64"], default="win-arm64")
    parser.add_argument("--vm", default="Windows 11")
    parser.add_argument(
        "--online",
        action="store_true",
        help="Re-download the public catalog and all published files in the guest",
    )
    parser.add_argument("--build-only", action="store_true")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "dist", help="Directory for the portable test ZIP")
    args = parser.parse_args()
    os.chdir(ROOT)
    sp.run(["python3", "scripts/generate-host-services.py", "--check"], check=True)
    sp.run(["python3", "scripts/generate-worker-bootstrap.py", "--check"], check=True)
    sp.run(["python3", "scripts/check-windows-providers.py"], check=True)
    version = ElementTree.parse(ROOT / "WindowsHelper/WindowsHelper.csproj").findtext("PropertyGroup/Version")
    if not version or not re.fullmatch(r"[0-9][a-z0-9.-]+", version):
        raise ValueError("invalid preview version")
    dest = args.output_dir / f"WindowsHelper-{version}-{args.rid}.zip"
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as d:
        output = Path(d) / "app"
        sp.run(
            [
                "dotnet",
                "publish",
                "WindowsHelper",
                "-c",
                "Release",
                "-r",
                args.rid,
                "--self-contained",
                "--no-restore",
                "-o",
                str(output),
            ],
            check=True,
        )
        with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED, compresslevel=3) as z:
            for file in sorted(output.rglob("*")):
                if file.is_file():
                    z.write(file, file.relative_to(output))
        print(dest.name, dest.stat().st_size, hashlib.sha256(dest.read_bytes()).hexdigest(), flush=True)
        if args.build_only:
            return
        stage = Path(d) / "test.zip"
        with zipfile.ZipFile(stage, "w", zipfile.ZIP_DEFLATED, compresslevel=2) as z:
            z.write(dest, "app.zip", compress_type=zipfile.ZIP_STORED)
            fixtures(z)
        digest = hashlib.sha256(stage.read_bytes()).hexdigest()
        print("Transferring verified bundle via Parallels Tools", flush=True)
        with stage.open("rb") as payload:
            windows(
                args.vm,
                r"""
$base=Join-Path $env:LOCALAPPDATA 'LocalAIBaseTools\TestRuns'
$dir=Join-Path $base ([guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
$zip=Join-Path $dir 'test.zip'
$stream=[IO.File]::Open($zip,'CreateNew')
try { [Console]::OpenStandardInput().CopyTo($stream) } finally { $stream.Dispose() }
if ((Get-FileHash -Algorithm SHA256 $zip).Hash -ne 'DIGEST') { throw 'Invalid transfer' }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::ExtractToDirectory($zip,$dir)
[IO.File]::Delete($zip)
$app=Join-Path $dir 'app'
[IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $dir 'app.zip'),$app)
[IO.File]::Delete((Join-Path $dir 'app.zip'))
Write-Output $app
Set-Location $dir
$exe=Join-Path $app 'WindowsHelper.exe'
& $exe --self-test ONLINEOPTION | Out-Host
exit $LASTEXITCODE
""".replace("DIGEST", digest).replace("ONLINEOPTION", "--catalog" if args.online else ""),
                payload,
            )


if __name__ == "__main__":
    main()
