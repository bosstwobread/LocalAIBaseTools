"""Offline checks for the common answer policy and Windows route picker."""

import json
import re
from pathlib import Path

from ai_bindings import ai_bindings

ROOT = Path(__file__).resolve().parents[1]
for path, expected in ai_bindings(ROOT).items():
    if not path.exists() or path.read_text(encoding="utf-8") != expected:
        raise SystemExit(
            f"Outdated {path.name}. Run python3 scripts/generate-host-services.py"
        )

data = json.loads((ROOT / "Shared/ai.json").read_text(encoding="utf-8"))
routes = {row["id"]: row for row in data["providers"] if not row.get("macOnly")}
source = (ROOT / "WindowsHelper/AI/AIProviderClient.cs").read_text(encoding="utf-8")
picker = source.split("Array.AsReadOnly<ProviderInfo>([", 1)[1].split("]);", 1)[0]
labels = re.findall(r'new\("([^"]+)", "[^"]+"\)', picker)
if sorted(labels) != sorted(routes) or labels[0] != "chatgpt":
    raise SystemExit(
        "Windows provider labels must cover every shared route exactly once, with ChatGPT first."
    )
print(
    f"PASS {len(routes)} Windows AI routes, common answer policy and generated Swift/C# bindings"
)
