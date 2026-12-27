#!/usr/bin/env python3
"""Compare Mac and Windows worker transactions in memory using synthetic requests."""

import argparse
import base64
import io
import json
import re
import runpy
import struct
import subprocess as sp
import zipfile
from pathlib import Path


def packet(method, key, **args):
    message = dict(method=method, generation="sample-v1", id=key, **args)
    data = json.dumps(message, ensure_ascii=False).encode()
    return struct.pack("<I", len(data)) + data


def responses(data):
    records = []
    while data:
        (size,) = struct.unpack("<I", data[:4])
        if not (0 < size <= 256 * 1024 and size + 4 <= len(data)):
            raise ValueError("Invalid response length")
        records.append(json.loads(data[4 : size + 4]))
        data = data[4 + size :]
    return records


def synthetic():
    source = """
    MacHelper.define({commands:{async verify(input) {
        return await MacHelper.ai.transform({text:input.text, systemPrompt:MacHelper.readText("example.txt"),
            targetLanguage:MacHelper.settings.targetLanguage}, delta => input.reportProgress({text:delta.text}));
    }}})
    """
    return b"".join(
        [
            packet(
                "load",
                "a",
                entrySource=source,
                resources={"example.txt": "fixture"},
                settings={"targetLanguage": "zh-CN"},
                permissions=["ai.transform", "ui.panel"],
            ),
            packet("invoke", "b", command="verify", input={"text": "fixture"}),
            packet("capabilityProgress", "cap-1", progress={"text": "测试", "delta": "测试"}),
            packet("capabilityResult", "cap-1", ok=True, result={"text": "OK", "model": "fixture"}),
            packet("stop", "c"),
        ]
    )


def package_cases():
    # Use the same pinned file and digest checks as the VM staging script.
    stage = runpy.run_path(str(Path(__file__).with_name("test-windows-vm.py")))
    with zipfile.ZipFile(io.BytesIO(), "w") as archive:
        stage["fixtures"](archive)
        for project, command, selection, answer in [
            (
                "Translation",
                "translate",
                {"text": "come with", "sentence": "Does this come with tea?"},
                "OK",
            ),
            ("Polish-input", "polish", {"text": "Test text"}, "OK"),
            (
                "OnlineSubtitle",
                "translate-captions",
                {"text": '{"type":"translate","cues":[{"id":1,"text":"Test"}]}'},
                '{"translations":[{"id":1,"text":"OK"}]}',
            ),
            (
                "OnlineSubtitle",
                "explain-word",
                {"text": '{"type":"explainWord","word":"tea","sentence":"Try tea."}'},
                '{"meaning":"OK"}',
            ),
        ]:
            root = "TestPackages/" + project + "-MacHelper/"
            manifest = json.loads(archive.read(root + "extension.json"))
            schema = json.loads(archive.read(root + manifest["settingsSchema"]))
            settings = {f["key"]: f["default"] for f in schema["fields"] if f["type"] == "select"}
            entry = archive.read(root + manifest["entryPoint"]).decode()
            resources = {
                p[len(root) :]: archive.read(p).decode()
                for p in archive.namelist()
                if p.startswith(root + "prompts/")
            }
            yield (
                command,
                b"".join(
                    [
                        packet(
                            "load",
                            "a",
                            entrySource=entry,
                            resources=resources,
                            settings=settings,
                            permissions=manifest["permissions"],
                        ),
                        packet("invoke", "b", command=command, input=dict(selection, settings=settings)),
                        packet(
                            "capabilityResult",
                            "cap-1",
                            ok=True,
                            result={"text": answer, "model": "fixture"},
                        ),
                        packet("stop", "c"),
                    ]
                ),
            )


def compare(args, name, buf):
    mac = responses(sp.check_output([args.mac], input=buf, timeout=15))
    count = 5 if name == "verify" else 4
    if (
        len(mac) != count
        or mac[1].get("type") != "capability"
        or (count == 5 and mac[2].get("type") != "progress")
        or not all(mac[i].get("ok") for i in (0, -2, -1))
    ):
        raise ValueError(f"Unexpected Mac protocol for {name}")
    if (
        name in ("explain-word", "translate-captions")
        and not json.loads(mac[-2]["result"]["text"])["ok"]
    ):
        raise ValueError(f"Invalid sample for {name}")
    script = r"""
    $ErrorActionPreference='Stop'
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=Join-Path $env:LOCALAPPDATA 'LocalAIBaseTools\TestRuns\RUNID\app\WindowsHelper.exe'
    $info.Arguments='--script-worker'
    $info.UseShellExecute=$false
    $info.RedirectStandardInput=$true
    $info.RedirectStandardOutput=$true
    $process=[Diagnostics.Process]::Start($info)
    [Console]::OpenStandardInput().CopyTo($process.StandardInput.BaseStream)
    $process.StandardInput.BaseStream.Close()
    $output=New-Object IO.MemoryStream
    $process.StandardOutput.BaseStream.CopyTo($output)
    $process.WaitForExit()
    if($process.ExitCode -ne 0){throw 'Worker failed'}
    Write-Output ([Convert]::ToBase64String($output.ToArray()))
    """.replace("RUNID", args.run)
    reply = sp.check_output(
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
        input=buf,
        timeout=40,
    )
    windows = responses(base64.b64decode(reply))
    if mac != windows:
        raise ValueError(f"Worker protocol mismatch for {name}")
    print(f"PASS {name} matched {count} Mac and Windows messages", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("run", help="Parallels test-run folder (32 hex digits)")
    parser.add_argument("--vm", default="Windows 11")
    parser.add_argument(
        "--marketplace", action="store_true", help="Also exercise the three published tools"
    )
    parser.add_argument(
        "--mac",
        type=Path,
        default=Path("/Applications/MacHelper.app/Contents/MacOS/MacHelperScriptWorker"),
    )
    args = parser.parse_args()
    if not re.fullmatch("[0-9a-f]{32}", args.run):
        parser.error("invalid test run")
    compare(args, "verify", synthetic())
    if args.marketplace:
        for name, buf in package_cases():
            compare(args, name, buf)


if __name__ == "__main__":
    main()
