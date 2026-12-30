"""Check file-level Canvas entry points. A parent preview may exercise private child views."""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
view = re.compile(r"^\s*(?:(?:private|fileprivate|public|internal|package)\s+)?struct\s+\w+(?:<[^\n]+>)?\s*:\s*(?:SwiftUI\.)?View\b", re.M)
preview = re.compile(r"^\s*#Preview\s*[({]", re.M)
missing = []
files = cases = 0
for folder in ("VaultPass", "VaultPassiOS"):
    for path in sorted((root / folder).rglob("*.swift")):
        if any(part.endswith("Tests") for part in path.relative_to(root).parts):
            continue
        source = path.read_text(encoding="utf-8")
        if not view.search(source):
            continue
        files += 1
        count = len(preview.findall(source))
        cases += count
        if not count:
            missing.append(str(path.relative_to(root)))
print(f"{files} SwiftUI view files, {cases} preview declarations, {len(missing)} missing")
if missing:
    raise SystemExit("\n".join(missing))
