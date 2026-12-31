#!/usr/bin/env bash
set -euo pipefail

# Run this from any directory; all paths are resolved relative to this script.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

PYTHON_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kr-assets-update.XXXXXX")"
trap 'rm -rf -- "$PYTHON_TMP_DIR"' EXIT
PYTHON_SCRIPT="$PYTHON_TMP_DIR/update.py"
cat > "$PYTHON_SCRIPT" <<'PY'
import json
import os
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path.cwd()
V1 = ROOT / "v1"
SRC = V1 / "src"
VERSIONS_FILE = V1 / "versions.json"


def fail(message):
    print(f"ОШИБКА: {message}", file=sys.stderr)
    raise SystemExit(1)


def ask(prompt):
    if not sys.stdin.isatty():
        fail("нет интерактивного ввода; запусти скрипт напрямую в терминале")
    try:
        return input(prompt)
    except EOFError:
        fail("ввод прерван; файлы не изменены")


if not SRC.is_dir():
    fail(f"не найдена папка исходников: {SRC}")
if not VERSIONS_FILE.is_file():
    fail(f"не найден файл версий: {VERSIONS_FILE}")

try:
    versions = json.loads(VERSIONS_FILE.read_text(encoding="utf-8"))
except (OSError, json.JSONDecodeError) as exc:
    fail(f"не удалось прочитать versions.json: {exc}")
if not isinstance(versions, list):
    fail("versions.json должен содержать JSON-массив")

chapters = {}
for folder in sorted(SRC.glob("ch*")):
    manifest_path = folder / "manifest.json"
    if not folder.is_dir() or not manifest_path.is_file():
        continue
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        fail(f"не удалось прочитать {manifest_path}: {exc}")
    chapter_id = manifest.get("chapterId") if isinstance(manifest, dict) else None
    if not isinstance(chapter_id, str) or not chapter_id:
        fail(f"в {manifest_path} отсутствует строковый chapterId")
    if chapter_id != folder.name:
        fail(f"chapterId в {manifest_path} равен {chapter_id}, ожидался {folder.name}")
    chapters[chapter_id] = (folder, manifest)

if not chapters:
    fail(f"в {SRC} нет папок глав вида ch1/manifest.json")

version_by_id = {}
for item in versions:
    if not isinstance(item, dict) or not isinstance(item.get("chapterId"), str):
        fail("каждая запись versions.json должна быть объектом с chapterId")
    chapter_id = item["chapterId"]
    if chapter_id in version_by_id:
        fail(f"повтор chapterId {chapter_id} в versions.json")
    if not isinstance(item.get("version"), int) or isinstance(item.get("version"), bool):
        fail(f"у {chapter_id} в versions.json должна быть целая version")
    version_by_id[chapter_id] = item

print("Найденные главы:")
for chapter_id, (_, manifest) in chapters.items():
    current = version_by_id.get(chapter_id, {}).get("version", "нет записи")
    print(f"  {chapter_id}: {manifest.get('title', chapter_id)} (опубликованная версия: {current})")

requested = sys.argv[1:]
if requested:
    selected = requested
else:
    answer = ask("Какие главы изменились? Введи ID через пробел (например: ch1 ch2; all — все; Enter — выход): ").strip()
    if not answer:
        print("Отменено, файлы не изменены.")
        raise SystemExit(0)
    selected = list(chapters) if answer.lower() == "all" else answer.replace(",", " ").split()

unknown = [chapter_id for chapter_id in selected if chapter_id not in chapters]
if unknown:
    fail("неизвестные главы: " + ", ".join(unknown))
if len(set(selected)) != len(selected):
    fail("одна глава указана несколько раз")


def check_source(folder, manifest):
    """Validate JSON and local media references without treating cover URLs as local."""
    for path in folder.rglob("*.json"):
        try:
            json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            fail(f"некорректный JSON {path.relative_to(ROOT)}: {exc}")

    all_paths = list(folder.rglob("*"))
    for path in all_paths:
        if path.is_symlink():
            fail(f"символическая ссылка не поддерживается: {path.relative_to(ROOT)}")
    files = [path for path in all_paths if path.is_file()]
    by_name = {path.name for path in files}
    by_relative = {path.relative_to(folder).as_posix() for path in files}
    missing = []

    def visit(value, key=""):
        if isinstance(value, dict):
            for child_key, child in value.items():
                visit(child, child_key)
        elif isinstance(value, list):
            for child in value:
                visit(child, key)
        elif isinstance(value, str) and key in {"imageName", "audioName"} and value:
            clean = value.split("?", 1)[0].lstrip("/")
            if clean not in by_relative and Path(clean).name not in by_name:
                missing.append(value)

    visit(manifest)
    if missing:
        fail(f"{folder.name}: не найдены файлы из manifest.json: " + ", ".join(sorted(set(missing))))

    def check_games(value):
        if isinstance(value, dict):
            if value.get("type") == "game2d" and isinstance(value.get("id"), str):
                game_page = folder / "games" / value["id"] / "index.html"
                if not game_page.is_file():
                    fail(f"{folder.name}: для game2d {value['id']} не найден {game_page.relative_to(folder)}")
            for child in value.values():
                check_games(child)
        elif isinstance(value, list):
            for child in value:
                check_games(child)

    check_games(manifest)


# Build and validate every selected archive in a temporary directory first.
# No source or published file is touched if any selected chapter fails.
staged_archives = {}
staged_manifests = {}
next_versions = json.loads(json.dumps(versions))

with tempfile.TemporaryDirectory(prefix="kr-assets-build-", dir=V1) as temp_name:
    temp = Path(temp_name)

    for chapter_id in selected:
        folder, source_manifest = chapters[chapter_id]
        if chapter_id not in version_by_id:
            fail(f"для {chapter_id} нет записи в versions.json")

        current_version = version_by_id[chapter_id]["version"]
        manifest_version = source_manifest.get("version", 0)
        if not isinstance(manifest_version, int) or isinstance(manifest_version, bool):
            fail(f"у {chapter_id} в manifest.json поле version должно быть целым числом")
        new_version = max(current_version, manifest_version) + 1

        check_source(folder, source_manifest)
        staged_folder = temp / chapter_id
        shutil.copytree(folder, staged_folder)
        staged_manifest_path = staged_folder / "manifest.json"
        staged_manifest = json.loads(staged_manifest_path.read_text(encoding="utf-8"))
        staged_manifest["version"] = new_version
        staged_manifest_path.write_text(
            json.dumps(staged_manifest, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )

        staged_zip = temp / f"{chapter_id}.zip"
        with zipfile.ZipFile(staged_zip, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for path in sorted(staged_folder.rglob("*")):
                if path.is_file():
                    archive.write(path, path.relative_to(staged_folder).as_posix())

        # Re-open and parse the exact manifest that will be shipped.
        with zipfile.ZipFile(staged_zip) as archive:
            packaged_manifest = json.loads(archive.read("manifest.json"))
            if packaged_manifest.get("version") != new_version:
                fail(f"ошибка проверки собранного архива {chapter_id}.zip")

        staged_archives[chapter_id] = staged_zip
        staged_manifests[chapter_id] = staged_manifest_path
        entry = next(item for item in next_versions if item["chapterId"] == chapter_id)
        entry["version"] = new_version
        print(f"Проверено: {chapter_id}; новая версия будет {new_version}")

    staged_versions_file = temp / "versions.json"
    staged_versions_file.write_text(
        json.dumps(next_versions, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )

    print("\nБудут заменены:")
    for chapter_id in selected:
        print(f"  {staged_archives[chapter_id].name} -> v1/{chapter_id}.zip")
        print(f"  v1/src/{chapter_id}/manifest.json (version {next(item['version'] for item in next_versions if item['chapterId'] == chapter_id)})")
    print("  v1/versions.json (обновятся только выбранные главы)")
    if ask("Продолжить? [y/N]: ").strip().lower() not in {"y", "yes", "д", "да"}:
        print("Отменено, файлы не изменены.")
        raise SystemExit(0)

    # Replace only selected chapter outputs and their source manifests.
    for chapter_id in selected:
        os.replace(staged_manifests[chapter_id], chapters[chapter_id][0] / "manifest.json")
        os.replace(staged_archives[chapter_id], V1 / f"{chapter_id}.zip")
    os.replace(staged_versions_file, VERSIONS_FILE)

print("Готово. Архивы и версии выбранных глав обновлены; git push выполни отдельно.")
PY
python3 "$PYTHON_SCRIPT" "$@"
