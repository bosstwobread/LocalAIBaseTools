"""Offline tests of the shared host contract, including one-sided changes."""

import json
import runpy
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
with patch.object(sys, "path", [str(ROOT / "scripts"), *sys.path]):
    generator = runpy.run_path(str(ROOT / "scripts/generate-host-services.py"))


class HostServicesTests(unittest.TestCase):
    def setUp(self):
        self.schema = json.loads(
            (ROOT / "Shared/host-services.json").read_text(encoding="utf-8")
        )

    def render(self):
        return generator["host_bindings"](ROOT, self.schema)

    def test_coverage_and_platform_conventions(self):
        services = {entry["name"] for entry in self.schema["services"]}
        self.assertTrue(
            {
                "SelectionService",
                "SelectionPresentation",
                "AnswerService",
                "WorkerService",
                "ExtensionLifecycle",
                "ExtensionMarketplace",
                "ExtensionSettings",
                "ExtensionCommands",
                "CompanionCommands",
            }
            <= services
        )
        files = self.render()
        cs = files[ROOT / "WindowsHelper/Core/HostServices.g.cs"]
        for entry in self.schema["services"]:
            swift = files[
                ROOT / "MacHelper" / entry["module"] / "HostServices.generated.swift"
            ]
            self.assertIn(f"protocol {entry['name']}: AnyObject", swift)
            self.assertIn(f"interface I{entry['name']}", cs)
        swift = files[ROOT / "MacHelper/Capabilities/HostServices.generated.swift"]
        self.assertIn(
            "func capture(_ request: SelectionCaptureRequest) async -> SelectionSnapshot?",
            swift,
        )
        self.assertIn(
            "Task<SelectionSnapshot?> CaptureAsync(SelectionCaptureRequest request, CancellationToken ct)",
            cs,
        )
        self.assertIn("var sentence: String? { get }", swift)
        self.assertIn("string? Sentence { get; }", cs)

    def test_adding_an_operation_updates_both_interfaces(self):
        before = self.render()
        selection = next(
            s for s in self.schema["services"] if s["name"] == "SelectionService"
        )
        selection["methods"].append(
            {"name": "syntheticProbe", "mode": "async throws", "returns": "Flag"}
        )
        after = self.render()
        changes = [value for path, value in after.items() if before[path] != value]
        self.assertEqual(len(changes), 2)
        self.assertTrue(
            any("func syntheticProbe() async throws -> Bool" in v for v in changes)
        )
        self.assertTrue(
            any(
                "Task<bool> SyntheticProbeAsync(CancellationToken ct)" in v
                for v in changes
            )
        )

    def test_reject_unknown_types_labels_and_duplicate_methods(self):
        methods = self.schema["services"][0]["methods"]
        for extra in [
            {"name": "probe", "returns": "Undefined?"},
            {"name": "probe", "params": [["_ invalid name", "Flag"]]},
            {"name": "probe", "params": [["ct", "Flag"]]},
            {"name": "probe", "mode": "asnyc"},
            {"name": "probe", "return": "Flag"},
            methods[0],
        ]:
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                methods.append(extra)
                self.render()
            methods.pop()
        with self.assertRaises(ValueError):
            json.loads(
                '{"name":"capture","name":"apply"}',
                object_pairs_hook=generator["unique_pairs"],
            )

    def test_check_catches_drift_without_rewriting(self):
        generate = generator["generate"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Shared").mkdir()
            for filename in ("host-services.json", "ai.json"):
                shutil.copyfile(ROOT / "Shared" / filename, root / "Shared" / filename)
            for path in [*self.render(), *generator["ai_bindings"](ROOT)]:
                (root / path.relative_to(ROOT)).parent.mkdir(
                    parents=True, exist_ok=True
                )
            generate(root, check=False)
            generate(root, check=True)
            for path in [*self.render(), *generator["ai_bindings"](ROOT)]:
                fixture = root / path.relative_to(ROOT)
                original = fixture.read_bytes()
                fixture.write_bytes(b"out of sync")
                with self.assertRaisesRegex(SystemExit, fixture.name):
                    generate(root, check=True)
                self.assertEqual(fixture.read_bytes(), b"out of sync")
                fixture.write_bytes(original)

    def test_checked_in_bindings_are_current(self):
        generator["generate"](ROOT, check=True)

    def test_account_routes_and_tool_restrictions_are_explicit(self):
        ai = generator["ai_bindings"]
        files = ai(ROOT)
        windows = files[ROOT / "WindowsHelper/AI/AIContract.g.cs"]
        swift = files[ROOT / "MacHelper/Runtime/AIContract.generated.swift"]
        source = (ROOT / "Shared/ai.json").read_text(encoding="utf-8")
        for route in json.loads(source)["providers"]:
            self.assertIn(f'= "{route["id"]}"', swift)
            self.assertEqual(f'["{route["id"]}"]' in windows, not route.get("macOnly"))
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "Shared").mkdir()
            for case in ("account", "tools", "loopback", "limit"):
                data = json.loads(source)
                if case == "account":
                    next(r for r in data["providers"] if r["id"] == "poe-account")[
                        "macOnly"
                    ] = False
                elif case == "tools":
                    data["disabledFeatures"].remove("shell_tool")
                elif case == "loopback":
                    next(r for r in data["providers"] if r["auth"] == "local")[
                        "baseURL"
                    ] = "http://example.invalid:1234"
                else:
                    data["limits"]["textBytes"] = -1
                (root / "Shared/ai.json").write_text(json.dumps(data), encoding="utf-8")
                with self.subTest(case=case), self.assertRaises(ValueError):
                    ai(root)


if __name__ == "__main__":
    unittest.main()
