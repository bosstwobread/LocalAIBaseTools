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

    def test_one_field_updates_both_concrete_models(self):
        before = self.render()
        model = self.schema["values"]["CapabilitySelectionInput"]
        model["fields"]["exampleLabels"] = "Text[]?"
        after = self.render()
        swift = ROOT / "MacHelper/Capabilities/HostServices.generated.swift"
        cs = ROOT / "WindowsHelper/Core/HostServices.g.cs"
        self.assertEqual({p for p in before if before[p] != after[p]}, {swift, cs})
        self.assertIn("public let exampleLabels: [String]?", after[swift])
        self.assertIn("string[]? ExampleLabels = null", after[cs])

    def test_platform_exceptions_remain_explicit(self):
        # Any new exception needs a documented, reviewed reason to bypass codegen.
        self.assertEqual(
            set(self.schema["opaque"]),
            {
                "SelectionObservationRequest",
                "SelectionCaptureRequest",
                "SelectionToolbarRequest",
                "SelectionPreviewRequest",
            },
        )
        self.assertEqual(set(self.schema["records"]), {"SelectionSnapshot"})
        self.assertEqual(
            set(self.schema["types"]),
            {
                "Text",
                "Flag",
                "Integer",
                "Warnings",
                "SourceLocation",
                "Object",
                "Settings",
                "SettingValue",
                "PrebuiltWorker",
                "ProviderID",
            },
        )

    def test_common_models_and_local_only_context(self):
        files = self.render()
        cs = files[ROOT / "WindowsHelper/Core/HostServices.g.cs"]
        for name, model in self.schema["values"].items():
            with self.subTest(model=name):
                swift = files[
                    ROOT
                    / "MacHelper"
                    / model["module"]
                    / "HostServices.generated.swift"
                ]
                cs_name = model.get("csName", name)
                self.assertRegex(swift, rf"struct {name}\b")
                self.assertIn(f"sealed partial record {cs_name}(", cs)
                self.assertIn(f"ToString() => nameof({cs_name});", cs)
                if "csharp" in model.get("context", []):
                    context = name.removesuffix("Request") + "Context"
                    self.assertIn(f"JsonIgnore] {context} Context", cs)
        for name, item in self.schema["enums"].items():
            swift = files[
                ROOT / "MacHelper" / item["module"] / "HostServices.generated.swift"
            ]
            self.assertIn(f"enum {name}: String", swift)
            self.assertIn(f"enum {name} {{", cs)
        app = files[ROOT / "MacHelper/App/HostServices.generated.swift"]
        self.assertIn("protocol ExtensionLibrary: ExtensionLifecycle", app)
        self.assertIn("interface IExtensionLibrary : IExtensionLifecycle", cs)
        self.assertIn("Task<AIProviderAnswer> TransformAsync(HelperRequest payload", cs)
        self.assertNotIn(
            "JsonObject", cs.split("internal interface ISelectionService", 1)[1]
        )

    def test_shared_defaults_do_not_make_wire_fields_optional(self):
        self.schema["values"]["HostCompanionStatus"]["defaults"]["type"] = "probe"
        files = self.render()
        swift = files[ROOT / "MacHelper/Runtime/HostServices.generated.swift"]
        cs = files[ROOT / "WindowsHelper/Core/HostServices.g.cs"]
        self.assertIn('type: String = "probe"', swift)
        self.assertIn('const string DefaultType = "probe";', cs)
        self.assertNotIn('string Type = "probe"', cs)

    def test_reject_invalid_shared_models(self):
        values = self.schema["values"]
        for extra in (
            {"fields": {"items": "Undefined[]?"}},
            {"defaults": {"text": 2}},
            {"defaults": {"missing": ""}},
            {"fields": {"size": "Integer"}, "defaults": {"size": 2**31}},
            {"context": ["linux"]},
            {"context": ["swift"], "codable": True},
            {"context": ["csharp"], "decodable": True},
            {"context": ["swift"], "fields": {"context": "Flag"}},
            {"csName": "HelperRequest"},
        ):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                values["Example"] = {
                    "module": "Runtime",
                    "fields": {"text": "Text"},
                    **extra,
                }
                self.render()
        del values["Example"]
        self.schema["groups"]["Example"] = ["WorkerService", "SelectionService"]
        with self.assertRaises(ValueError):
            self.render()
        del self.schema["groups"]["Example"]
        self.schema["enums"]["HelperAction"]["cases"].append("ping")
        with self.assertRaises(ValueError):
            self.render()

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
