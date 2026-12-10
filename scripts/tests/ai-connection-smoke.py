#!/usr/bin/env python3
"""Run the real AI Connection views without touching everyday settings, Keychain or external AI."""
import http.server
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading

ROOT = pathlib.Path(__file__).resolve().parents[2]
PKG = ROOT / "MacHelper"

class Fixture(http.server.BaseHTTPRequestHandler):
    calls = []
    def log_message(self, *_): pass
    def send(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        assert self.path == "/api/tags", self.path
        self.calls.append("models")
        self.send({"models": [{"model": "fixture-model"}]})
    def do_POST(self):
        assert self.path == "/api/chat"
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert payload["model"] == "fixture-model" and payload["messages"] == [
            {"role": "system", "content": "Answer with only the word OK."},
            {"role": "user", "content": "Reply with OK."}]
        self.calls.append("probe")
        self.send({"model": "fixture-model", "done": True, "message": {"role": "assistant", "content": "OK"}})

def main():
    subprocess.run(["swift", "build", "--package-path", str(PKG), "--product", "MacHelper"], check=True)
    products = pathlib.Path(subprocess.check_output(["swift", "build", "--package-path", str(PKG), "--show-bin-path"], text=True).strip())
    with tempfile.TemporaryDirectory(prefix="mac-helper-appkit-smoke-") as work, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        root = pathlib.Path(work).resolve()
        binary = root / "ui-smoke"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-I", str(products),
                        "-I", str(PKG / "System/Removefile"),
                        "-Xcc", "-fmodule-map-file=" + str(next((PKG / ".build").glob("**/Debug/**/MacHelperExtensionSDK.modulemap"))),
                        str(products / "libMacHelper.a"),
                        *(str(PKG / "App" / name) for name in ["AssistantListView.swift", "AISettingsViewController.swift", "SettingsHostClient.swift"]),
                        str(pathlib.Path(__file__).with_name("AIConnectionAppKitSmoke.swift")),
                        "-o", str(binary)], check=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        for language in sys.argv[1:] or ["en", "zh-Hans", "de"]:
            home = root / ("user-" + language)
            home.mkdir()
            (home / "isolated-ui-test").touch()
            Fixture.calls.clear()
            env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), MACHELPER_SMOKE_HOME=str(home),
                       MACHELPER_SMOKE_ADDRESS=f"http://127.0.0.1:{server.server_port}", MACHELPER_INTERFACE_LANGUAGE=language,
                       PACKAGE_RESOURCE_BUNDLE_PATH=str(products))
            subprocess.run([str(binary)], cwd=home, env=env, check=True, timeout=35)
            assert Fixture.calls == ["models", "probe"], Fixture.calls
        server.shutdown()

if __name__ == "__main__":
    main()
