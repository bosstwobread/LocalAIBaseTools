#!/usr/bin/env python3
r"""Exercise WindowsHelper's approved Edge companion in an isolated VM profile.

Use the installed, running portable preview in %USERPROFILE%\Downloads with
marketplace OnlineSubtitle, simplified Chinese output and Edge approved.
Default is status/settings only. --live also asks the selected ChatGPT service
to translate a synthetic caption and explain one word. No browser registration,
settings, login, or existing profile is created or changed by this test.
"""

import argparse
import base64
import hashlib
import io
import json
import re
import subprocess
import uuid
import zipfile
from pathlib import Path
from xml.etree import ElementTree

SCRIPT = Path(__file__).resolve()
ROOT = SCRIPT.parents[1]
# Pinned by the Edge entry in marketplace OnlineSubtitle 0.7.4.
PACKAGE = "BrowserCompanions/releases/0.7.3/chromium-companion.json"
COMMIT = "341f49148c1f9068f396a9a578b5306a94393d07"
SHA256 = "ecb0b3ac78555683cd0b47079038a42093e1ce02c4fea2f773dd07ae5cbe1f1f"
PAGE = b"""<!doctype html>
<html lang=en><meta charset=utf-8><title>OnlineSubtitle fixture</title>
<main id=player><video src="video.webm" width=320 height=176 loop muted></video>
<div id=root><div id=stack><div id=original></div><div id=translated></div></div></div></main>
<script src="managed-transport.js"></script>
<script src="sentences.js"></script>
<script src="subtitle-interactions.js"></script>
<script src="qa.js"></script>
</html>
"""


def fixture():
    local = ROOT.parent / "OnlineSubtitle-MacHelper" / PACKAGE
    if local.is_file():
        package = local.read_bytes()
    else:
        url = f"https://raw.githubusercontent.com/bosstwobread/OnlineSubtitle-MacHelper/{COMMIT}/{PACKAGE}"
        package = subprocess.check_output(
            [
                "curl",
                "--fail",
                "--silent",
                "--show-error",
                "--max-time",
                "35",
                "--max-filesize",
                "1048576",
                url,
            ]
        )
    if hashlib.sha256(package).hexdigest() != SHA256:
        raise ValueError("Unexpected Edge companion digest")
    # Append only a local QA page and a generated silent video. The shipped
    # transport, manifest, origin permissions and all other files stay intact.
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, encoded in json.loads(package)["files"].items():
            if not re.fullmatch(r"[a-zA-Z0-9_./-]+", name) or any(
                x in ("", ".", "..") for x in name.split("/")
            ):
                raise ValueError("Unexpected companion path")
            archive.writestr(name, base64.b64decode(encoded, validate=True))
        video = subprocess.check_output(
            [
                "ffmpeg",
                "-hide_banner",
                "-loglevel",
                "error",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=duration=8:size=320x176:rate=6",
                "-an",
                "-c:v",
                "libvpx",
                "-crf",
                "38",
                "-b:v",
                "38K",
                "-f",
                "webm",
                "pipe:1",
            ],
            timeout=30,
        )
        archive.writestr("video.webm", video)
        archive.writestr("qa.html", PAGE)
        archive.writestr("qa.js", SCRIPT.with_suffix(".js").read_bytes())
    return data.getvalue()


STAGE = r"""
# Invoked by test-windows-browser.py via Parallels. Read-only preflight.
$ErrorActionPreference = 'Stop'
if ($mode -notin @('status', 'live') -or $folder -notmatch '^WindowsHelper-[0-9][a-z0-9.-]+-(arm64|x64)$') {
    throw 'Run test-windows-browser.py first'
}
$expected = Join-Path $env:USERPROFILE ('Downloads\' + $folder + '\WindowsHelper.exe')
$base = Join-Path $env:LOCALAPPDATA 'LocalAIBaseTools\WindowsHelper'
$hostName = 'com.localaibasetools.companion'
$origin = 'chrome-extension://ndmbmmhddeibbojclldpaabmkcielfmj/'
$key = 'HKCU:\Software\Microsoft\Edge\NativeMessagingHosts\' + $hostName
$manifest = (Get-Item -LiteralPath $key).GetValue('')
if ($manifest -ne (Join-Path $base 'NativeMessagingHosts\edge.json')) { throw 'Unexpected Edge registration' }
$hostInfo = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
if ($hostInfo.path -ne $expected -or $hostInfo.name -ne $hostName -or $hostInfo.type -ne 'stdio' -or
    $hostInfo.allowed_origins -cnotcontains $origin) { throw 'Unexpected host or missing companion' }
if (!(Get-Process -Name WindowsHelper -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $expected })) {
    throw 'WindowsHelper is not running from the expected folder'
}
if ($mode -eq 'live') {
    $settings = Join-Path $base 'connection.json'
    if ((Test-Path -LiteralPath $settings) -and (Get-Content -LiteralPath $settings -Raw | ConvertFrom-Json).Id -cne 'chatgpt') {
        throw 'Select ChatGPT before the live test'
    }
}

if (Test-Path -LiteralPath $root) { throw 'Unexpected existing profile' }
[void][IO.Directory]::CreateDirectory($root)
$zip = Join-Path $root 'fixture.zip'
$file = [IO.File]::Open($zip, 'CreateNew')
try { [Console]::OpenStandardInput().CopyTo($file) } finally { $file.Dispose() }
if ((Get-FileHash -LiteralPath $zip).Hash -ne $digest) { throw 'Invalid transfer' }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::ExtractToDirectory($zip, (Join-Path $root 'companion'))

"""

CLEANUP = r"""
$ErrorActionPreference = 'Stop'
if (!(Test-Path -LiteralPath $root)) { exit 0 }
if ((Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked profile' }
if (Get-CimInstance Win32_Process -Filter 'Name=''msedge.exe''' | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($root) }) {
    throw 'Disposable Edge instance still running'
}
for ($i = 0; $i -lt 12 -and (Test-Path -LiteralPath $root); $i++) {
    Start-Sleep -Milliseconds 250
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if (Test-Path -LiteralPath $root) { throw 'Could not remove disposable Edge folder' }
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--vm", default="Windows 11")
    parser.add_argument("--arch", choices=("arm64", "x64"), default="arm64")
    parser.add_argument(
        "--live", action="store_true", help="Send the synthetic samples through ChatGPT"
    )
    args = parser.parse_args()
    version = ElementTree.parse(ROOT / "WindowsHelper/WindowsHelper.csproj").findtext(
        "PropertyGroup/Version"
    )
    if not version or not re.fullmatch(r"[0-9][a-z0-9.-]+", version):
        raise ValueError("Invalid preview version")
    data = fixture()
    mode = "live" if args.live else "status"
    run_id = uuid.uuid4().hex
    params = (
        f"$mode='{mode}';$folder='WindowsHelper-{version}-{args.arch}';"
        f"$digest='{hashlib.sha256(data).hexdigest()}';"
        rf"$root=Join-Path $env:LOCALAPPDATA 'LocalAIBaseTools\EdgeChecks\{run_id}';"
    )

    def guest(script, payload=None, timeout=45):
        command = [
            "prlctl",
            "exec",
            args.vm,
            "--current-user",
            "powershell.exe",
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            params + script,
        ]
        result = subprocess.run(command, input=payload, timeout=timeout, check=False)
        if result.returncode:
            raise SystemExit(f"Guest test failed ({result.returncode})")

    # Stay below Parallels Tools' per-command limit. Only the fixture files
    # cross stdin, and the runner is separate from all registration logic.
    guest(STAGE, data)
    try:
        guest(SCRIPT.with_suffix(".ps1").read_text(), timeout=175 if args.live else 55)
    finally:
        guest(CLEANUP)


if __name__ == "__main__":
    main()
