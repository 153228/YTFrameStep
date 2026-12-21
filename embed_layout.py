"""Merge the editor and preview exports by their stable layer IDs."""
import json
from pathlib import Path

root = Path(__file__).resolve().parent
layout = json.loads((root / "PanelLayout.json").read_text(encoding="utf-8"))
effects = json.loads((root / "PanelEffects.json").read_text(encoding="utf-8"))
rows = {(row["page"], row["id"]): row for row in effects["buttons"]}
assert len(rows) == len(effects["buttons"])
for page, spec in layout["pages"].items():
    items = spec.pop("items")
    spec["items"] = {}
    for item in items:
        name = item["label"]
        assert name not in spec["items"]
        spec["items"][name] = item
        row = rows.pop((page, item["id"]), {})
        if row:
            assert row["button"] == name and row["symbols"][0] == item["symbol"]
            for key in ("choices", "symbolColors", "alternateWeight", "markBadge"):
                if key in row:
                    item[key] = row[key]
            if len(row["symbols"]) == 2:
                item["alternateSymbol"] = row["symbols"][1]
assert not rows
pages = json.dumps(layout["pages"], ensure_ascii=False, separators=(",", ":"))
chunks = [pages[i:i + 480] for i in range(0, len(pages), 480)]
(root / "PanelLayout.inc").write_text(
    "// Generated from PanelLayout.json and PanelEffects.json.\n"
    "static NSString *const EmbeddedPanelLayout =\n"
    + "\n".join("@" + json.dumps(chunk, ensure_ascii=False) for chunk in chunks) + ";\n",
    encoding="utf-8",
)
