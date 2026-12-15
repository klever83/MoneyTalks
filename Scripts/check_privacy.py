"""Проверка манифеста MoneyTalks в собранном приложении для iOS."""
from pathlib import Path
import plistlib
import sys
from xml.parsers.expat import ExpatError


# Ожидаемые декларации текущей версии. При появлении нового доступа
# проверьте его назначение у Apple и обновите манифест вместе с проверкой.
EXPECTED = {
    "NSPrivacyTracking": False,
    "NSPrivacyTrackingDomains": [],
    "NSPrivacyCollectedDataTypes": [],
    "NSPrivacyAccessedAPITypes": [
        {
            "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults",
            "NSPrivacyAccessedAPITypeReasons": ["CA92.1"],
        },
        {
            "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryFileTimestamp",
            "NSPrivacyAccessedAPITypeReasons": ["C617.1", "3B52.1"],
        }
    ],
}


def check(app):
    """Файл SDK во вложенном bundle не описывает использование API самим приложением."""
    path = Path(app) / "PrivacyInfo.xcprivacy"
    try:
        manifest = plistlib.loads(path.read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError) as error:
        raise ValueError("В корне .app отсутствует или повреждён PrivacyInfo.xcprivacy.") from error
    # В Python 0 == False, но для ключа NSPrivacyTracking нужен именно Boolean.
    if manifest != EXPECTED or manifest["NSPrivacyTracking"] is not False:
        raise ValueError("Декларации PrivacyInfo.xcprivacy отличаются от проверенных для MoneyTalks.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Укажите путь к собранному MoneyTalks.app.")
    try:
        check(sys.argv[1])
    except ValueError as error:
        sys.exit(str(error))
    print("Манифест MoneyTalks проверен в корне приложения.")
