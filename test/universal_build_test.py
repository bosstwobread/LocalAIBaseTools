"""Check the release architecture and minimum OS checks with real Mach-O files."""
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("build_apps", ROOT / "scripts/build-apps.py")
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)


@unittest.skipUnless(sys.platform == "darwin", "Requires macOS build tools")
class UniversalBuildTests(unittest.TestCase):
    def test_release_requires_both_architectures_at_the_minimum_os(self):
        with tempfile.TemporaryDirectory() as name:
            tmp = Path(name)
            def compile_slice(arch, version):
                binary = tmp / (arch + "-" + version)
                subprocess.run(["xcrun", "clang", "-target", arch + "-apple-macosx" + version,
                                "-x", "c", "-", "-o", binary],
                               input="int main(void) { return 0; }", text=True, check=True)
                return binary

            arm = compile_slice("arm64", "14.0")
            intel = compile_slice("x86_64", "14.0")
            for thin in (arm, intel):
                with self.assertRaisesRegex(ValueError, "expected"):
                    builder.verify_universal(thin)
            for i, x86 in enumerate((intel, compile_slice("x86_64", "15.0"))):
                fat = tmp / f"universal-{i}"
                subprocess.run(["xcrun", "lipo", "-create", arm, x86, "-output", fat], check=True)
                if x86 == intel:
                    builder.verify_universal(fat)
                else:
                    with self.assertRaisesRegex(ValueError, "x86_64 must target macOS 14.0"):
                        builder.verify_universal(fat)
