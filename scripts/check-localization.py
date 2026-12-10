#!/usr/bin/env python3
"""Checks that every interface string has a translation.

Interface text is written in English in the code, as L("…"), and translated in
Resources/Localizable.xcstrings. A key missing from the catalog shows English in every
language, which is how upstream ended up showing raw Chinese/Korean. This catches that:
every L("…") literal must be in the catalog with a translation for each language below,
and every catalog entry must still be used.

A non-zero exit means a problem; scripts/build-app.sh stops on it.
"""
import glob
import json
import re
import sys

LANGUAGES = ["ja", "ko", "zh-Hans"]
CATALOG = "Resources/Localizable.xcstrings"
CALL = re.compile(r'\bL\(\s*"((?:[^"\\]|\\.)*)"')


def unescape(literal):
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), literal)


def main():
    with open(CATALOG, encoding="utf-8") as f:
        strings = json.load(f)["strings"]

    used = {}
    for path in sorted(glob.glob("Sources/PstscAgent/*.swift")):
        with open(path, encoding="utf-8") as f:
            for key in CALL.findall(f.read()):
                used.setdefault(unescape(key), path)

    problems = []
    for key, path in sorted(used.items()):
        entry = strings.get(key)
        if entry is None:
            problems.append(f"{path}: not in the catalog: {key!r}")
            continue
        for language in LANGUAGES:
            value = entry.get("localizations", {}).get(language, {}).get("stringUnit", {}).get("value")
            if not value:
                problems.append(f"{path}: no {language} translation: {key!r}")
            elif sorted(re.findall(r"%[@dlf]", value)) != sorted(re.findall(r"%[@dlf]", key)):
                problems.append(f"{path}: {language} placeholders differ from the English: {key!r}")
    for key in sorted(set(strings) - set(used)):
        problems.append(f"{CATALOG}: unused entry: {key!r}")

    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        sys.exit(1)
    print(f"Localization OK: {len(used)} strings, {len(LANGUAGES)} translations each")


if __name__ == "__main__":
    main()
