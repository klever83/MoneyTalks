"""Проверка импорта через интерфейс на отдельном временном симуляторе."""
import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[1]
SIMCTL = ("xcrun", "simctl")
MODELS = ("iPhone 17 Pro", "iPhone 16 Pro", "iPhone 15 Pro", "iPhone 17", "iPhone 16", "iPhone 15")


def run(*args, capture=False, timeout=600):
    result = subprocess.run(args, cwd=ROOT, text=True, check=True, timeout=timeout,
                            stdout=subprocess.PIPE if capture else None)
    if capture:
        return result.stdout.strip()


def destination(runtimes):
    """Выбираем одну обычную ширину iPhone из поддерживаемых установленной iOS."""
    def version(item):
        return tuple(int(part) for part in item["version"].split("."))

    available = [item for item in runtimes if item.get("isAvailable") and item.get("platform") == "iOS"]
    for runtime in sorted(available, key=version, reverse=True):
        if version(runtime) < (18,):
            continue
        models = {model["name"]: model["identifier"] for model in runtime["supportedDeviceTypes"]}
        for name in MODELS:
            if name in models:
                return models[name], runtime["identifier"]
    raise RuntimeError("Нужен iOS Simulator 18 или новее с одной из моделей " + ", ".join(MODELS))


@contextmanager
def temporary_device(model, runtime):
    """Не принимаем существующий UDID, даже для отладки. Удаляем только созданный экземпляр."""
    name = f"MoneyTalks Smoke {uuid.uuid4()}"
    value = run(*SIMCTL, "create", name, model, runtime, capture=True, timeout=60)
    device = str(uuid.UUID(value)).upper()
    print(f"Создан симулятор {name} ({device})", flush=True)

    def has_own_device():
        devices = json.loads(run(*SIMCTL, "list", "devices", "--json", capture=True, timeout=60))
        return any(item["udid"] == device and item["name"] == name
                   for item in devices["devices"].get(runtime, []))

    try:
        confirmed = has_own_device()
    except (OSError, ValueError, subprocess.SubprocessError):
        # При таймауте перепроверяем имя и идентификатор только ради очистки.
        # Удаление чужого симулятора опаснее оставшегося временного экземпляра.
        if has_own_device():
            run(*SIMCTL, "delete", device, timeout=60)
        raise
    if not confirmed:
        raise RuntimeError(f"Не удалось подтвердить создание {name}. Существующие устройства не трогаем")
    try:
        run(*SIMCTL, "bootstatus", device, "-b", timeout=180)
        yield device
    finally:
        try:
            run(*SIMCTL, "shutdown", device, timeout=60)
        except subprocess.SubprocessError:
            print("Не удалось остановить временный симулятор. Проверяю удаление.", file=sys.stderr)
        run(*SIMCTL, "delete", device, timeout=60)


def check_result(summary):
    # При исключении теста из схемы xcodebuild может завершиться успешно и без проверок.
    if summary.get("result") != "Passed" or summary.get("passedTests") != 1 or summary.get("totalTestCount") != 1:
        raise RuntimeError("Не подтверждено успешное выполнение одного UI-теста")


def smoke(work, result):
    if result.suffix != ".xcresult" or result.exists() or result.is_symlink() or not result.parent.is_dir():
        raise ValueError("Укажите новый путь с расширением .xcresult в существующей папке")
    runtimes = json.loads(run(*SIMCTL, "list", "runtimes", "--json", capture=True, timeout=60))
    model, runtime = destination(runtimes["runtimes"])
    app = work / "App"
    run("xcodebuild", "build", "-quiet", "-project", "MoneyTalks.xcodeproj", "-scheme", "MoneyTalks",
        "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", app, "-jobs", "2",
        "-onlyUsePackageVersionsFromResolvedFile", "CODE_SIGNING_ALLOWED=NO")
    with temporary_device(model, runtime) as device:
        run(*SIMCTL, "install", device, app / "Build/Products/Debug-iphonesimulator/MoneyTalks.app", timeout=90)
        run("xcodebuild", "test", "-quiet", "-project", "Tests/MoneyTalksSmoke/MoneyTalksSmoke.xcodeproj",
            "-scheme", "MoneyTalksSmoke", "-destination", f"id={device}", "-parallel-testing-enabled", "NO",
            "-derivedDataPath", work / "UI", "-resultBundlePath", result, "-jobs", "2",
            f"SMOKE_DEVICE_ID={device}")
    summary = run("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", result, capture=True)
    check_result(json.loads(summary))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--result", type=Path, help="Сохранить отчёт со снимками в новом .xcresult")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="MoneyTalksSmoke-") as directory:
        work = Path(directory)
        result = options.result.expanduser().absolute() if options.result else work / "Smoke.xcresult"
        smoke(work, result)
    print("Импорт, разбор, перезапуск, остаток и защита от дублей проверены")
    if options.result:
        print(result)


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"Проверка не завершена. {error}")
