#!/usr/bin/python3 -I
"""Keeps the app's translations in step with its English text.

  extract <dir>   Read the .stringsdata files the compiler wrote into <dir> (build with
                  -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc <dir>) and write
                  Localization/en.lproj/Localizable.strings (every key) and Localizable.stringsdict (the plurals in
                  Localization/plurals.tsv).
  check           Compare every <lang>.lproj with English: missing and unknown keys, placeholders that don't match.
  prune           Drop entries English no longer has from every language (old keys, old plurals, Info.plist keys).
  missing <lang>  Print the English keys a language doesn't have yet, as a .strings file to translate.
  import <lang> <file.json>...
                  Merge translations into <lang>.lproj. Each JSON file may hold "strings" {key: text}, "plurals"
                  {key: {one/few/many/other/...: text}}, "infoplist" {key: text} and "services" {key: text}.
  extension-check Compare every Extensions/_locales/<lang>/messages.json (the browser extensions' text) with English:
                  valid JSON, missing and unknown ids, placeholders, {APP_NAME}, empty messages.
  extension-missing <lang>
                  Print, as JSON, the English extension messages a language doesn't have yet (message, description
                  and placeholders), to translate.

Keys are the English text. Plurals: one line per key in plurals.tsv: key<TAB>English one<TAB>English other.
"""
import json, os, plistlib, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOC = os.path.join(ROOT, "Localization")
# Languages whose "one" plural category also covers 21, 31, … (CLDR).
ONE_IS_MANY = {"ru", "uk", "be", "sr", "bs", "hr", "lt", "lv"}
SPEC = re.compile(r"%(?:(\d+)\$)?([-+ 0#]*\d*(?:\.\d+)?)(lld|ld|d|@|f|s|%|#@\w+@)")


def specifiers(text):
    """The argument types a format string uses, by position (%% ignored)."""
    out, n = {}, 0
    for m in SPEC.finditer(text):
        kind = m.group(3)
        if kind == "%":
            continue
        if kind.startswith("#@"):
            kind = "lld"
        n = int(m.group(1)) if m.group(1) else n + 1
        out[n] = "@" if kind in ("@", "s") else ("f" if kind == "f" else "lld")
    return out


def read_strings(path):
    data = subprocess.run(["/usr/bin/plutil", "-convert", "json", "-o", "-", path], capture_output=True)
    if data.returncode:
        raise SystemExit(f"{path}: {data.stderr.decode().strip()}")
    return json.loads(data.stdout)


def escape(s):
    return s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")


def write_strings(path, table, note):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(f"/* {note} */\n\n")
        for k in sorted(table, key=str.casefold):
            f.write(f'"{escape(k)}" = "{escape(table[k])}";\n')


def plurals():
    rows = {}
    with open(os.path.join(LOC, "plurals.tsv"), encoding="utf-8") as f:
        for line in f:
            if line.strip():
                key, one, other = line.rstrip("\n").split("\t")
                rows[key] = (one, other)
    return rows


def plural_argument(key, one):
    """Which argument picks the plural form: the last number before the first word that differs."""
    i = next((i for i, (a, b) in enumerate(zip(key, one)) if a != b), min(len(key), len(one)))
    count = 0
    position = None
    for m in SPEC.finditer(key):
        if m.group(3) == "%":
            continue
        count += 1
        if m.group(3) == "lld" and m.start() < i:
            position = count
    if position is None:
        position = next(n for n, t in sorted(specifiers(key).items()) if t == "lld")
    return position


def numbered(form, key):
    """The form with every placeholder numbered (%1$lld, %2$@). Foundation reads unnumbered ones in a plural form
    from the plural's own argument onwards, which shifts them when the plural isn't the first argument."""
    found = [m for m in SPEC.finditer(form) if m.group(3) != "%"]
    if not found or all(m.group(1) for m in found):
        return form
    if any(m.group(1) for m in found) or len(found) != len(specifiers(key)):
        raise ValueError(f"number every placeholder (%1$..., %2$...) in this plural form: {form!r} (key {key!r})")
    out, last = [], 0
    for n, m in enumerate(found, 1):
        out.append(form[last:m.start()] + f"%{n}${m.group(2)}{m.group(3)}")
        last = m.end()
    return "".join(out) + form[last:]


def stringsdict(entries):
    """entries: key -> (argument position, {category: text})."""
    out = {}
    for key, (position, forms) in entries.items():
        rule = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld"}
        try:
            rule.update({c: numbered(t, key) for c, t in forms.items()})
        except ValueError as e:
            print(f"skipped: {e}", file=sys.stderr)
            continue
        out[key] = {"NSStringLocalizedFormatKey": f"%{position}$#@n@", "n": rule}
    return out


def extract(folder):
    keys = {}
    for dirpath, _, files in os.walk(folder):
        for name in files:
            if not name.endswith(".stringsdata"):
                continue
            with open(os.path.join(dirpath, name), encoding="utf-8") as f:
                data = json.load(f)
            source = data.get("source", "")
            if "/Tests/" in source:
                continue
            for table, items in data.get("tables", {}).items():
                if table != "Localizable":
                    continue
                for item in items:
                    keys.setdefault(item["key"], item.get("comment") or "")
    plural = plurals()
    for key in plural:
        if key not in keys:
            print(f"note: plural key not in the code: {key!r}", file=sys.stderr)
    english = {k: k for k in keys}
    write_strings(os.path.join(LOC, "en.lproj", "Localizable.strings"), english,
                  "English text, generated by scripts/localization.py extract. Keys are the English text.")
    entries = {k: (plural_argument(k, one), {"one": one, "other": other}) for k, (one, other) in plural.items()}
    with open(os.path.join(LOC, "en.lproj", "Localizable.stringsdict"), "wb") as f:
        plistlib.dump(stringsdict(entries), f, sort_keys=True)
    comments = {k: c for k, c in keys.items() if c}
    with open(os.path.join(LOC, "comments.json"), "w", encoding="utf-8") as f:
        json.dump(comments, f, ensure_ascii=False, indent=1, sort_keys=True)
    print(f"{len(keys)} keys, {len(plural)} plurals, {len(comments)} with comments")


def languages():
    return sorted(d[:-6] for d in os.listdir(LOC) if d.endswith(".lproj") and d != "en.lproj")


def check():
    english = read_strings(os.path.join(LOC, "en.lproj", "Localizable.strings"))
    plural = plurals()
    problems = 0
    for lang in languages():
        folder = os.path.join(LOC, lang + ".lproj")
        issues = []
        path = os.path.join(folder, "Localizable.strings")
        table = read_strings(path) if os.path.exists(path) else {}
        missing = [k for k in english if k not in table and k not in plural]
        extra = [k for k in table if k not in english]
        if missing:
            issues.append(f"{len(missing)} missing, e.g. {missing[0]!r}")
        if extra:
            issues.append(f"{len(extra)} unknown, e.g. {extra[0]!r}")
        for k, v in table.items():
            if k in english and specifiers(k) != specifiers(v):
                issues.append(f"placeholders differ: {k!r} -> {v!r}")
        sd = os.path.join(folder, "Localizable.stringsdict")
        rules = plistlib.load(open(sd, "rb")) if os.path.exists(sd) else {}
        for k in plural:
            entry = rules.get(k)
            if not entry:
                issues.append(f"plural missing: {k!r}")
                continue
            want = specifiers(k)
            for cat, text in entry.get("n", {}).items():
                if cat.startswith("NSString"):
                    continue
                got = specifiers(text)
                # A form may leave out the number ("One download…"), never add or change a placeholder.
                if any(want.get(n) != t for n, t in got.items()):
                    issues.append(f"plural {cat} placeholders differ: {k!r} -> {text!r}")
            # Forms that cover more than one number must show it: few/many/other always, and "one" in languages
            # where it also means 21, 31, … (the number may be left out only where a form means exactly one value).
            arg = plural_argument(k, plural[k][0])
            for cat, text in entry.get("n", {}).items():
                if cat.startswith("NSString"):
                    continue
                needs = cat in ("few", "many", "other") or (cat == "one" and lang.split("-")[0] in ONE_IS_MANY)
                if needs and arg not in specifiers(text):
                    issues.append(f"plural {cat} must show the number: {k!r} -> {text!r}")
            if "other" not in entry.get("n", {}):
                issues.append(f"plural without 'other': {k!r}")
        for name in ("InfoPlist.strings", "ServicesMenu.strings"):
            if not os.path.exists(os.path.join(folder, name)):
                issues.append(f"no {name}")
        problems += len(issues)
        print(f"{lang}: {'ok' if not issues else str(len(issues)) + ' problems'}")
        for i in issues[:15]:
            print("   ", i)
    sys.exit(1 if problems else 0)


def merge_strings(path, new, note):
    table = read_strings(path) if os.path.exists(path) else {}
    table.update(new)
    write_strings(path, table, note)


def import_(lang, files):
    folder = os.path.join(LOC, lang + ".lproj")
    english = read_strings(os.path.join(LOC, "en.lproj", "Localizable.strings"))
    plural = plurals()
    for name in files:
        with open(name, encoding="utf-8") as f:
            data = json.load(f)
        strings = data.get("strings", {})
        unknown = [k for k in strings if k not in english]
        if unknown:
            print(f"{name}: {len(unknown)} keys that aren't in English, skipped, e.g. {unknown[0]!r}", file=sys.stderr)
        strings = {k: v for k, v in strings.items() if k in english and k not in plural}
        if strings:
            merge_strings(os.path.join(folder, "Localizable.strings"), strings, f"{lang}: the app's text. Keys are the English text.")
        if data.get("plurals"):
            path = os.path.join(folder, "Localizable.stringsdict")
            rules = plistlib.load(open(path, "rb")) if os.path.exists(path) else {}
            entries = {}
            for k, forms in data["plurals"].items():
                if k not in plural:
                    print(f"{name}: not a plural key, skipped: {k!r}", file=sys.stderr)
                    continue
                entries[k] = (plural_argument(k, plural[k][0]), {c: t for c, t in forms.items() if c in ("zero", "one", "two", "few", "many", "other")})
            rules.update(stringsdict(entries))
            os.makedirs(folder, exist_ok=True)
            with open(path, "wb") as f:
                plistlib.dump(rules, f, sort_keys=True)
        if data.get("infoplist"):
            merge_strings(os.path.join(folder, "InfoPlist.strings"), data["infoplist"], f"{lang}: Info.plist text. {{APP_NAME}} is filled in when the app is built.")
        if data.get("services"):
            merge_strings(os.path.join(folder, "ServicesMenu.strings"), data["services"], f"{lang}: the Services menu item. {{APP_NAME}} is filled in when the app is built.")
    print(f"{lang}: imported {len(files)} file(s)")


def prune():
    english = read_strings(os.path.join(LOC, "en.lproj", "Localizable.strings"))
    plural = plurals()
    info = read_strings(os.path.join(LOC, "en.lproj", "InfoPlist.strings"))
    services = read_strings(os.path.join(LOC, "en.lproj", "ServicesMenu.strings"))
    for lang in languages():
        folder = os.path.join(LOC, lang + ".lproj")
        dropped = 0
        for name, keep in (("Localizable.strings", lambda k: k in english and k not in plural),
                           ("InfoPlist.strings", lambda k: k in info), ("ServicesMenu.strings", lambda k: k in services)):
            path = os.path.join(folder, name)
            if not os.path.exists(path):
                continue
            table = read_strings(path)
            kept = {k: v for k, v in table.items() if keep(k)}
            if len(kept) != len(table):
                dropped += len(table) - len(kept)
                with open(path, encoding="utf-8") as f:
                    note = f.readline().strip()[3:-3]
                write_strings(path, kept, note)
        path = os.path.join(folder, "Localizable.stringsdict")
        if os.path.exists(path):
            rules = plistlib.load(open(path, "rb"))
            kept = {k: v for k, v in rules.items() if k in plural}
            if len(kept) != len(rules):
                dropped += len(rules) - len(kept)
                with open(path, "wb") as f:
                    plistlib.dump(kept, f, sort_keys=True)
        print(f"{lang}: dropped {dropped}")


EXT_LOCALES = os.path.join(ROOT, "Extensions", "_locales")
# $name$ in a message (a named placeholder); $$ is a literal $.
EXT_PLACEHOLDER = re.compile(r"\$([A-Za-z0-9_@]+)\$")


def read_messages(lang):
    with open(os.path.join(EXT_LOCALES, lang, "messages.json"), encoding="utf-8") as f:
        return json.load(f)


def extension_languages():
    return sorted(d for d in os.listdir(EXT_LOCALES) if d != "en" and os.path.isdir(os.path.join(EXT_LOCALES, d)))


def used_placeholders(text):
    return {m.lower() for m in EXT_PLACEHOLDER.findall(str(text).replace("$$", ""))}


def extension_check():
    english = read_messages("en")
    problems = 0
    for lang in extension_languages():
        issues = []
        try:
            table = read_messages(lang)
            if not isinstance(table, dict):
                raise ValueError("not a JSON object")
        except (OSError, ValueError) as e:
            table = None
            issues.append(f"not readable: {e}")
        if table is not None:
            missing = [k for k in english if k not in table]
            extra = [k for k in table if k not in english]
            if missing:
                issues.append(f"{len(missing)} missing, e.g. {missing[0]!r}")
            if extra:
                issues.append(f"{len(extra)} unknown, e.g. {extra[0]!r}")
            for k, en in english.items():
                entry = table.get(k)
                if entry is None:
                    continue
                text = entry.get("message") if isinstance(entry, dict) else None
                if not isinstance(text, str) or not text.strip():
                    issues.append(f"empty: {k!r}")
                    continue
                want = {n.lower(): v.get("content") for n, v in en.get("placeholders", {}).items()}
                listed = entry.get("placeholders") if isinstance(entry.get("placeholders"), dict) else {}
                got = {n.lower(): v.get("content") if isinstance(v, dict) else None for n, v in listed.items()}
                if set(want) != set(got):
                    issues.append(f"placeholders differ: {k!r} has {sorted(got)}, English {sorted(want)}")
                elif want != got:
                    issues.append(f"placeholder content differs: {k!r}")
                lost = used_placeholders(en["message"]) - used_placeholders(text)
                if lost:
                    issues.append(f"placeholder not used: {k!r} lacks " + ", ".join(f"${n.upper()}$" for n in sorted(lost)))
                if ("{APP_NAME}" in en["message"]) != ("{APP_NAME}" in text):
                    issues.append(f"{{APP_NAME}} {'missing' if '{APP_NAME}' in en['message'] else 'not in English'}: {k!r} -> {text!r}")
        problems += len(issues)
        print(f"{lang}: {'ok' if not issues else str(len(issues)) + ' problems'}")
        for i in issues[:15]:
            print("   ", i)
    sys.exit(1 if problems else 0)


def extension_missing(lang):
    english = read_messages("en")
    path = os.path.join(EXT_LOCALES, lang, "messages.json")
    table = read_messages(lang) if os.path.exists(path) else {}
    out = {}
    for k, en in english.items():
        entry = table.get(k)
        if isinstance(entry, dict) and isinstance(entry.get("message"), str) and entry["message"].strip():
            continue
        out[k] = {f: en[f] for f in ("message", "description", "placeholders") if f in en}
    print(json.dumps(out, ensure_ascii=False, indent=2))


def missing(lang):
    english = read_strings(os.path.join(LOC, "en.lproj", "Localizable.strings"))
    path = os.path.join(LOC, lang + ".lproj", "Localizable.strings")
    table = read_strings(path) if os.path.exists(path) else {}
    plural = plurals()
    for k in sorted(english, key=str.casefold):
        if k not in table and k not in plural:
            print(f'"{escape(k)}" = "{escape(k)}";')


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "extract" and len(sys.argv) == 3:
        extract(sys.argv[2])
    elif cmd == "prune":
        prune()
    elif cmd == "check":
        check()
    elif cmd == "import" and len(sys.argv) >= 4:
        import_(sys.argv[2], sys.argv[3:])
    elif cmd == "missing" and len(sys.argv) == 3:
        missing(sys.argv[2])
    elif cmd == "extension-check":
        extension_check()
    elif cmd == "extension-missing" and len(sys.argv) == 3:
        extension_missing(sys.argv[2])
    else:
        print(__doc__)
        sys.exit(2)
