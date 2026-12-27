#!/usr/bin/env python3
r"""Test the running WindowsHelper preview in a dedicated Parallels desktop.

Use %USERPROFILE%\Downloads\WindowsHelper-<version>-<arch> as the preview folder.
Enable Translation (Simplified Chinese) and Polish. The toolbar appears automatically.
Keep the VM desktop idle. 'toolbar' drags over synthetic text and checks both
buttons without invoking AI. 'live' also clicks Translate, Polish and Apply
using two synthetic samples and the selected ChatGPT connection. The fixture
uses a disposable native editor, never the clipboard or an existing document.
'stage-check' checks deployment without opening a window.
"""

import argparse
import hashlib
import io
import json
import re
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path
from xml.etree import ElementTree

SCRIPT = Path(__file__).resolve()
PROJECT = SCRIPT.parents[1] / "WindowsHelper" / "WindowsHelper.csproj"


def build_fixture(project, rid):
    """Build separately so no test executable or hook ships in WindowsHelper."""
    with tempfile.TemporaryDirectory() as directory:
        src = Path(directory)
        shutil.copyfile(SCRIPT.with_suffix(".cs"), src / "Program.cs")
        csproj = ElementTree.Element("Project", Sdk="Microsoft.NET.Sdk")
        props = ElementTree.SubElement(csproj, "PropertyGroup")
        ElementTree.SubElement(props, "OutputType").text = "Exe"
        for key in (
            "TargetFramework",
            "RuntimeFrameworkVersion",
            "EnableWindowsTargeting",
            "UseWPF",
            "Nullable",
            "ImplicitUsings",
            "SelfContained",
        ):
            ElementTree.SubElement(props, key).text = project.findtext(
                "PropertyGroup/" + key
            )
        ElementTree.ElementTree(csproj).write(src / "AutoQA.csproj")
        out = src / "out"
        subprocess.run(
            [
                "dotnet",
                "build",
                str(src),
                "-r",
                rid,
                "-c",
                "Release",
                "-o",
                str(out),
                "-v",
                "quiet",
                "-warnaserror",
            ],
            check=True,
            timeout=180,
        )
        # Transfer only the test executable and its own files. Reuse .NET from
        # the installed preview after checking against the host build's hashes.
        payload = io.BytesIO()
        with zipfile.ZipFile(payload, "w", zipfile.ZIP_DEFLATED) as z:
            for suffix in ("dll", "exe", "runtimeconfig.json", "deps.json"):
                file = out / ("AutoQA." + suffix)
                z.write(file, file.name)
            dependencies = [
                {"name": f.name, "sha256": hashlib.sha256(f.read_bytes()).hexdigest()}
                for f in out.glob("*.dll")
                if f.name != "AutoQA.dll"
            ]
            z.writestr("dependencies.json", json.dumps(dependencies))
        return payload.getvalue()


STAGE = r"""
$ErrorActionPreference = 'Stop'
$src = Join-Path $env:USERPROFILE 'EXPECTED'
$exe = Join-Path $src 'WindowsHelper.exe'
if (!(Test-Path -LiteralPath $exe)) { throw 'Missing expected preview' }
$mode = 'MODE'
if ($mode -ne 'stage-check') {
    $target = Get-Process -Name WindowsHelper -ErrorAction SilentlyContinue | Where-Object {
        $_.Path -eq $exe -and $_.SessionId -eq [Diagnostics.Process]::GetCurrentProcess().SessionId -and $_.MainWindowHandle -ne 0
    }
    if (@($target).Count -ne 1) { throw 'Expected one running preview instance' }
}
if ($mode -eq 'live') {
    $config = Join-Path $env:LOCALAPPDATA 'LocalAIBaseTools\WindowsHelper\connection.json'
    if ((Test-Path -LiteralPath $config) -and (Get-Content -Raw -LiteralPath $config | ConvertFrom-Json).Id -cne 'chatgpt') {
        throw 'Select ChatGPT before the live test'
    }
}
if ((Get-Item -LiteralPath $src).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked preview' }
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Use a non-elevated session' }
$path = Join-Path $env:TEMP ('WindowsEditFixture-' + [guid]::NewGuid().ToString('N'))
if (Test-Path -LiteralPath $path) { throw 'Unexpected existing fixture' }
[void][IO.Directory]::CreateDirectory($path)
$code = 1
try {
    $zip = Join-Path $path 'fixture.zip'
    $file = [IO.File]::Open($zip, 'CreateNew')
    try { [Console]::OpenStandardInput().CopyTo($file) } finally { $file.Dispose() }
    if ((Get-FileHash -LiteralPath $zip).Hash -ne 'HASH') { throw 'Fixture transfer failed' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $path)
    $requirements = Get-Content -Raw -LiteralPath (Join-Path $path 'dependencies.json') | ConvertFrom-Json
    foreach ($dep in $requirements) {
        $file = Get-Item -LiteralPath (Join-Path $src $dep.name)
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected file link' }
        Copy-Item -LiteralPath $file.FullName -Destination $path
        if ((Get-FileHash -LiteralPath (Join-Path $path $dep.name)).Hash -ne $dep.sha256) { throw 'Unverified runtime binary' }
    }
    if ($mode -eq 'stage-check') {
        Write-Output 'PASS disposable fixture runtime staged'
        $code = 0
    } else {
        $qa = Join-Path $path 'AutoQA.exe'
        & $qa $target.Id $exe $mode | Out-Host
        $code = $LASTEXITCODE
    }
} finally {
    if (!((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
exit $code
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["stage-check", "toolbar", "live"])
    parser.add_argument("--vm", default="Windows 11")
    parser.add_argument("--rid", choices=["win-arm64", "win-x64"], default="win-arm64")
    args = parser.parse_args()
    project = ElementTree.parse(PROJECT)
    version = project.findtext("PropertyGroup/Version")
    if not version or not re.fullmatch(r"[0-9][a-z0-9.-]+", version):
        raise ValueError("invalid preview version")
    expected = rf"Downloads\WindowsHelper-{version}-{args.rid.removeprefix('win-')}"
    payload = build_fixture(project, args.rid)
    script = (
        STAGE.replace("EXPECTED", expected)
        .replace("MODE", args.mode)
        .replace("HASH", hashlib.sha256(payload).hexdigest())
    )
    process = subprocess.run(
        [
            "prlctl",
            "exec",
            args.vm,
            "--current-user",
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            script,
        ],
        input=payload,
        check=False,
        timeout=430,
    )
    return process.returncode


if __name__ == "__main__":
    raise SystemExit(main())
