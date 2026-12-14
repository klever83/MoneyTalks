"""Проверки файлов, включённых в Git. Запускать из корня проекта."""
import json
from pathlib import Path, PurePosixPath
import subprocess
import sys


def forbidden(path):
    parts = PurePosixPath(path).parts
    if "statements-private" in parts:
        return True
    suffix = PurePosixPath(path).suffix.lower()
    if suffix not in (".pdf", ".xls", ".xlsx", ".csv"):
        return False
    if parts[:3] == ("Packages", "FinanceKit", "Tests") and "Fixtures" in parts[3:-1]:
        return False
    return not (suffix == ".pdf" and any(p.endswith(".xcassets") for p in parts[:-1]))


def pins(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))["pins"]


if __name__ == "__main__":
    tracked = subprocess.check_output(["git", "ls-files", "-z"]).decode().split("\0")
    count = sum(forbidden(path) for path in tracked if path)
    if count:
        # Имена файлов могут содержать персональные данные.
        sys.exit(f"Потенциальные выписки вне разрешённых каталогов ({count}). Проверьте git ls-files локально.")
    app = "MoneyTalks.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    if pins(app) != pins("Packages/FinanceKit/Package.resolved"):
        sys.exit("Версии зависимостей приложения и FinanceKit различаются.")
