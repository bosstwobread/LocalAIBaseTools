import json
import os
import re
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CHROMIUM_ID = "abcdefghijklmnopabcdefghijklmnop"
FIREFOX_ID = "example-addon@example.org"
SAFARI_ID = "org.example.tool.safari"
TOOL_ID = "org.example.tool"


def frame(message):
    body = json.dumps(message, ensure_ascii=False).encode()
    return struct.pack("<I", len(body)) + body


def read_frame(descriptor):
    deadline = time.monotonic() + 4

    def exact(size):
        result = bytearray()
        while len(result) < size:
            remaining = max(0, deadline - time.monotonic())
            if not select.select([descriptor], [], [], remaining)[0]:
                raise TimeoutError("the bridge did not send a complete frame")
            fragment = os.read(descriptor, size - len(result))
            if not fragment:
                raise EOFError("the bridge disconnected before a reply")
            result.extend(fragment)
        return result

    size = struct.unpack("<I", exact(4))[0]
    if not 0 < size <= 131_072:
        raise ValueError("the bridge sent an invalid frame length")
    return json.loads(exact(size))


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "macOS Swift is required")
class CompanionBridgeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build_directory = tempfile.TemporaryDirectory(prefix="mac-helper-companion-test-")
        cls.addClassCleanup(cls.build_directory.cleanup)
        cls.build = Path(cls.build_directory.name)
        sources = ROOT / "MacHelper/CompanionBridge"
        cls.hosts = {}
        chrome = cls.build / "mac-helper-companion-chrome"
        subprocess.run(["swiftc", "-D", "MACHELPER_COMPANION_TESTING", str(sources / "main.swift"),
                        str(sources / "CompanionBrokerClient.swift"), "-o", str(chrome)], check=True)
        cls.hosts["chrome"] = chrome
        for browser in ["edge", "firefox"]:
            path = cls.build / ("mac-helper-companion-" + browser)
            shutil.copy2(chrome, path)
            cls.hosts[browser] = path
        # Compile the same socket client in the one-shot mode used by Safari.
        # Apple's extension sandbox and Safari's loader are separate checks.
        safari = cls.build / "safari"
        safari.mkdir()
        (safari / "main.swift").write_text("""
import Foundation
let message: [String: Any] = ["type": "getStatus", "extension": "org.example.tool"]
let reply = try CompanionBrokerClient.safariReply(to: message, extensionBundleIdentifier: "org.example.tool.safari")
let encoded = try JSONSerialization.data(withJSONObject: reply)
FileHandle.standardOutput.write(encoded)
""")
        cls.safari = safari / "adapter-fixture"
        subprocess.run(["swiftc", "-D", "MACHELPER_COMPANION_TESTING", str(safari / "main.swift"),
                        str(sources / "CompanionBrokerClient.swift"), "-o", str(cls.safari)], check=True)

    def setUp(self):
        root = tempfile.TemporaryDirectory(prefix="mhb-", dir="/tmp")
        self.addCleanup(root.cleanup)
        self.directory = Path(root.name)
        self.socket_name = ("1" * 32) + ".sock"
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(self.listener.close)
        self.listener.bind(str(self.directory / self.socket_name))
        self.listener.listen()
        self.listener.settimeout(4)
        pointer = self.directory / "endpoint"
        pointer.write_text(self.socket_name)
        pointer.chmod(0o600)
        self.env = dict(os.environ, MACHELPER_COMPANION_TEST_DIRECTORY=str(self.directory))

    def start(self, browser, message=None, arguments=None):
        if arguments is None:
            arguments = ([str(self.directory / "com.localaibasetools.companion.json"), FIREFOX_ID]
                         if browser == "firefox" else [f"chrome-extension://{CHROMIUM_ID}/"])
        process = subprocess.Popen([self.hosts[browser], *arguments], env=self.env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.stop, process)
        if message is not None:
            process.stdin.write(frame(message))
            process.stdin.flush()
        return process

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.kill()
        process.communicate(timeout=4)

    def accept(self):
        connection, _ = self.listener.accept()
        self.addCleanup(connection.close)
        connection.settimeout(4)
        return connection

    def test_invoke_keeps_the_payload_opaque_and_exact_browser_identity(self):
        payload = '{"title":"日本語","result":"the worker owns this format"}'
        message = {"type": "invoke", "extension": TOOL_ID, "command": "render", "payload": payload}
        for browser in self.hosts:
            with self.subTest(browser=browser):
                process = self.start(browser, message)
                connection = self.accept()
                identifier = FIREFOX_ID if browser == "firefox" else CHROMIUM_ID
                self.assertEqual(read_frame(connection.fileno()),
                                 dict(message, browser=browser, companion=identifier))
                reply = {"ok": True, "payload": "any worker response"}
                connection.sendall(frame(reply))
                self.assertEqual(read_frame(process.stdout.fileno()), reply)
                self.assertEqual(process.wait(timeout=4), 0)

    def test_browser_payload_cannot_choose_a_companion_or_broker_operation(self):
        for message in [{"type": "watchStatus", "extension": TOOL_ID, "browser": "safari"},
                        {"type": "replace", "extension": TOOL_ID},
                        {"type": "uninstallSelf", "extension": TOOL_ID},
                        {"type": "watchRemoval", "extension": TOOL_ID, "companion": CHROMIUM_ID},
                        {"type": "invoke", "extension": TOOL_ID, "command": "render", "payload": "x" * 32769},
                        {"type": "invoke", "extension": TOOL_ID, "command": "render\n", "payload": "x"}]:
            with self.subTest(operation=message["type"]):
                process = self.start("chrome", message)
                self.assertEqual(read_frame(process.stdout.fileno()), {"ok": False, "error": "invalid"})
        self.listener.settimeout(0.1)
        with self.assertRaises(TimeoutError):
            self.listener.accept()

    def test_invalid_native_arguments_never_open_a_socket(self):
        pairs = [("chrome", [f"https://{CHROMIUM_ID}/"]),
                 ("edge", [f"chrome-extension://{CHROMIUM_ID}/extra"]),
                 ("firefox", ["com.localaibasetools.companion.json", FIREFOX_ID]),
                 ("firefox", ["/tmp/com.localaibasetools.companion.json", "not-an-extension-id"])]
        for browser, arguments in pairs:
            with self.subTest(browser=browser, arguments=arguments):
                process = self.start(browser, arguments=arguments)
                self.assertEqual(process.communicate(timeout=4), (b"", b""))
        self.listener.settimeout(0.1)
        with self.assertRaises(TimeoutError):
            self.listener.accept()

    def test_status_stream_and_browser_disconnect_close_the_broker_socket(self):
        process = self.start("edge", {"type": "watchStatus", "extension": TOOL_ID})
        connection = self.accept()
        self.assertEqual(read_frame(connection.fileno()),
                         {"type": "watchStatus", "extension": TOOL_ID, "browser": "edge", "companion": CHROMIUM_ID})
        for enabled in [False, True, False]:
            status = {"type": "status", "enabled": enabled}
            connection.sendall(frame(status))
            self.assertEqual(read_frame(process.stdout.fileno()), status)
        process.stdin.close()
        self.assertEqual(connection.recv(1), b"")
        self.assertEqual(process.wait(timeout=4), 0)
        # communicate() tries to flush stdin when the attribute is still set.
        process.stdin = None

    def test_removal_subscription_relays_only_the_matching_browser_receipt(self):
        self.env["MACHELPER_COMPANION_TEST_BROKER"] = "fixture"
        token = "e4567890-abcd-4abc-8abc-ab1234567890"
        request = {"type": "uninstallSelf", "requestID": token}
        for browser in self.hosts:
            with self.subTest(browser=browser):
                process = self.start(browser, {"type": "watchRemoval", "extension": TOOL_ID})
                connection = self.accept()
                identity = FIREFOX_ID if browser == "firefox" else CHROMIUM_ID
                self.assertEqual(read_frame(connection.fileno()), {"type": "watchRemoval", "browser": browser,
                                                                   "companion": identity, "extension": TOOL_ID})
                ready = {"type": "removalReady"}
                connection.sendall(frame(ready) + frame(request))
                self.assertEqual(read_frame(process.stdout.fileno()), ready)
                self.assertEqual(read_frame(process.stdout.fileno()), request)
                receipt = {"type": "uninstallResult", "requestID": token, "status": "accepted"}
                process.stdin.write(frame(receipt))
                process.stdin.flush()
                self.assertEqual(read_frame(connection.fileno()), receipt)
                commit = {"type": "confirmUninstallSelf", "requestID": token}
                connection.sendall(frame(commit))
                self.assertEqual(read_frame(process.stdout.fileno()), commit)
                self.assertEqual(read_frame(connection.fileno()), {"type": "uninstallDispatched", "requestID": token})
                receipt["status"] = "failed"
                if browser == "edge":
                    process.stdin.write(frame(receipt))
                elif browser == "firefox":
                    # EOF in the middle of a response is a failure too.
                    process.stdin.write(frame(receipt)[:-1])
                process.stdin.close()
                process.stdin = None
                if browser == "chrome":
                    self.assertEqual(connection.recv(1), b"")
                else:
                    self.assertEqual(read_frame(connection.fileno()), receipt)
                self.assertEqual(process.wait(timeout=4), 0)

        for spoof in [dict(request, extension=TOOL_ID), dict(request, requestID="invalid"), {"type": "invoke"}]:
            process = self.start("edge", {"type": "watchRemoval", "extension": TOOL_ID})
            connection = self.accept()
            read_frame(connection.fileno())
            connection.sendall(frame(ready) + frame(spoof))
            self.assertEqual(read_frame(process.stdout.fileno()), ready)
            self.assertEqual(read_frame(process.stdout.fileno()), {"ok": False, "error": "invalid"})

        process = self.start("chrome", {"type": "watchRemoval", "extension": TOOL_ID})
        connection = self.accept()
        read_frame(connection.fileno())
        connection.sendall(frame(ready) + frame(request))
        read_frame(process.stdout.fileno())
        read_frame(process.stdout.fileno())
        process.stdin.write(frame({"type": "uninstallResult", "requestID": token[:-1] + "1", "status": "accepted"}))
        process.stdin.flush()
        self.assertEqual(connection.recv(1), b"")

    def test_removal_requires_a_signed_broker_with_the_bridge_team_and_app_identifier(self):
        identities = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
        identity = re.search(r'([0-9A-F]{40}) "(?:Developer ID Application|Apple Development):', identities)
        if not identity:
            self.skipTest("an Apple development or distribution identity is required for the signed peer fixture")
        # The browser bridge's production signature check uses the kernel peer
        # audit token. The fixture must create its own listening socket.
        self.listener.close()
        path = self.directory / self.socket_name
        path.unlink()
        source = self.directory / "peer.c"
        source.write_text(r'''
#include <sys/socket.h>
#include <sys/un.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    if (argc != 2 || strlcpy(addr.sun_path, argv[1], sizeof(addr.sun_path)) >= sizeof(addr.sun_path)) return 1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0 || bind(fd, (struct sockaddr *)&addr, sizeof(addr)) || listen(fd, 1)) return 2;
    puts("ready");
    fflush(stdout);
    int peer = accept(fd, NULL, NULL);
    char buf[256];
    ssize_t count;
    while ((count = read(peer, buf, sizeof(buf))) > 0) write(STDOUT_FILENO, buf, count);
    return 0;
}
''')
        signed_bridge = self.directory / "mac-helper-companion-chrome"
        shutil.copy2(self.hosts["chrome"], signed_bridge)
        def sign(target, signer, identifier):
            subprocess.run(["codesign", "--force", "--sign", signer, "--identifier", identifier,
                            "--timestamp=none", str(target)], check=True, capture_output=True)
        sign(signed_bridge, identity[1], "com.localaibasetools.companion.fixture")
        template = self.directory / "fixture"
        subprocess.run(["cc", str(source), "-o", str(template)], check=True)
        for index, (signer, identifier, trusted) in enumerate([
                (identity[1], "com.localaibasetools.mac-helper", True),
                (identity[1], "com.example.other", False),
                ("-", "com.localaibasetools.mac-helper", False)]):
            with self.subTest(identifier=identifier, trusted=trusted):
                binary = self.directory / f"peer-{index}"
                shutil.copy2(template, binary)
                sign(binary, signer, identifier)
                server = subprocess.Popen([binary, path], stdout=subprocess.PIPE, bufsize=0)
                self.addCleanup(self.stop, server)
                self.assertTrue(select.select([server.stdout], [], [], 4)[0])
                self.assertEqual(server.stdout.readline(), b"ready\n")
                bridge = subprocess.Popen([signed_bridge, f"chrome-extension://{CHROMIUM_ID}/"], env=self.env,
                                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                self.addCleanup(self.stop, bridge)
                bridge.stdin.write(frame({"type": "watchRemoval", "extension": TOOL_ID}))
                bridge.stdin.flush()
                if trusted:
                    self.assertEqual(read_frame(server.stdout.fileno())["type"], "watchRemoval")
                else:
                    self.assertEqual(read_frame(bridge.stdout.fileno()), {"ok": False, "error": "unavailable"})
                    self.assertEqual(server.wait(timeout=4), 0)
                    self.assertEqual(server.stdout.read(), b"")
                self.stop(bridge)
                server.wait(timeout=4)
                path.unlink()

    def test_rejects_symlink_endpoint_and_non_boolean_broker_replies(self):
        pointer = self.directory / "endpoint"
        pointer.rename(self.directory / "other")
        pointer.symlink_to("other")
        message = {"type": "getStatus", "extension": TOOL_ID}
        process = self.start("chrome", message)
        self.assertEqual(read_frame(process.stdout.fileno()), {"ok": False, "error": "unavailable"})
        pointer.unlink()
        (self.directory / "other").rename(pointer)
        process = self.start("chrome", message)
        connection = self.accept()
        self.assertEqual(read_frame(connection.fileno())["type"], "watchStatus")
        connection.sendall(frame({"type": "status", "enabled": 1}))
        self.assertEqual(read_frame(process.stdout.fileno()), {"ok": False, "error": "unavailable"})

    def test_safari_native_receiver_can_read_one_status_without_stdin(self):
        process = subprocess.Popen([self.safari], env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.stop, process)
        connection = self.accept()
        self.assertEqual(read_frame(connection.fileno()),
                         {"type": "watchStatus", "extension": TOOL_ID, "browser": "safari", "companion": SAFARI_ID})
        status = {"type": "status", "enabled": True}
        connection.sendall(frame(status))
        stdout, stderr = process.communicate(timeout=4)
        self.assertEqual(stderr, b"")
        self.assertEqual(json.loads(stdout), status)
        self.assertEqual(connection.recv(1), b"")


if __name__ == "__main__":
    unittest.main()
