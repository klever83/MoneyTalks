"""Сверка строк, извлечённых Swift при чистой сборке iOS, с каталогом приложения."""
import json
from pathlib import Path
import sys


def extracted(directory):
    keys = set()
    paths = list(directory.rglob("*.stringsdata"))
    for path in paths:
        data = json.loads(path.read_text(encoding="utf-8"))
        keys.update(item["key"] for item in data["tables"].get("Localizable", []))
    if not paths or (directory.name == "FinanceKit.build" and not keys):
        sys.exit(f"Нет данных о локализации в {directory.name}. Проверьте SWIFT_EMIT_LOC_STRINGS.")
    return keys


if __name__ == "__main__":
    build = Path(sys.argv[1]) / "Build/Intermediates.noindex"
    keys = extracted(build / "MoneyTalks.build") | extracted(build / "FinanceKit.build")
    catalog = json.loads(Path("MoneyTalks/Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
    issues = 0
    for key in sorted(keys):
        if key not in catalog:
            print(f"Отсутствует ключ {key!r}")
            issues += 1
            continue
        english = catalog[key].get("localizations", {}).get("en", {})
        unit = english.get("stringUnit", {})
        if not english.get("variations") and not (
            unit.get("state") == "translated" and (unit.get("value") or not key)
        ):
            print(f"Нет завершённого перевода на английский для {key!r}")
            issues += 1
    print(f"Проверено ключей — {len(keys)}, замечаний — {issues}")
    sys.exit(1 if issues else 0)
