"""Builds the browser extensions into build/extensions/{chromium,firefox,safari} from Extensions/ and branding.env.

The extensions' text comes from Extensions/_locales/<lang>/messages.json; {APP_NAME} in a message becomes the
product's name, and English's extensionDescription becomes branding.env's EXTENSION_DESCRIPTION.

Also writes build/extensions/ids.env with the Chromium extension ID, which build-app.sh puts in Info.plist
so the app can register the native host for exactly this extension.

The Chromium ID comes from the public key in Packaging/extension-key.pub (kept in git). It doesn't depend on the
product name, so the ID survives renames. The matching private key, Packaging/extension-key.pem, is only needed to
pack a .crx (nothing here does); it stays out of git. With a .pem present, the .pub is refreshed from it; with
neither, both are made.
"""
import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "Extensions"
OUT = ROOT / "build" / "extensions"
KEY = ROOT / "Packaging" / "extension-key.pem"
PUBLIC_KEY = ROOT / "Packaging" / "extension-key.pub"
ICON = ROOT / "Packaging" / "AppIcon.icns"


def read_branding(path):
    values = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, _, value = line.partition("=")
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        values[name.strip()] = re.sub(r"\$\{(\w+)\}", lambda m: values.get(m.group(1), ""), value)
    for required in ("APP_NAME", "NATIVE_HOST_NAME", "FIREFOX_EXTENSION_ID", "VERSION"):
        if not values.get(required):
            sys.exit(f"branding.env: {required} is missing")
    if not re.fullmatch(r"[a-z0-9_]+(\.[a-z0-9_]+)*", values["NATIVE_HOST_NAME"]):
        sys.exit("branding.env: NATIVE_HOST_NAME may only use lowercase letters, digits, dots and underscores")
    return values


def chromium_key():
    """Returns (public key for the manifest, extension ID)."""
    if not KEY.exists() and PUBLIC_KEY.exists():
        der = base64.b64decode(PUBLIC_KEY.read_text().strip())
    else:
        if not KEY.exists():
            KEY.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", str(KEY)],
                           check=True, capture_output=True)
            KEY.chmod(0o600)
        der = subprocess.run(["openssl", "pkey", "-in", str(KEY), "-pubout", "-outform", "DER"],
                             check=True, capture_output=True).stdout
        text = base64.b64encode(der).decode() + "\n"
        if not PUBLIC_KEY.exists() or PUBLIC_KEY.read_text() != text:
            PUBLIC_KEY.write_text(text)
    ext_id = hashlib.sha256(der).hexdigest()[:32].translate(str.maketrans("0123456789abcdef", "abcdefghijklmnop"))
    return base64.b64encode(der).decode(), ext_id


def fill(value, brand):
    if isinstance(value, str):
        return re.sub(r"\{\{(\w+)\}\}", lambda m: brand[m.group(1)], value)
    if isinstance(value, list):
        return [fill(v, brand) for v in value]
    if isinstance(value, dict):
        return {k: fill(v, brand) for k, v in value.items()}
    return value


# Copies of locales under a second name, for browsers that know the language by another code.
LOCALE_ALIASES = {"nb": "no"}  # Norwegian Bokmål: Firefox and Safari use nb, Chrome uses no.


def localized_messages(brand):
    """{folder name: messages} for every Extensions/_locales/<lang>, with the product's name filled in."""
    out = {}
    literal = lambda text: text.replace("$", "$$")  # $ starts a placeholder in messages.json
    for folder in sorted((SOURCE / "_locales").iterdir()):
        path = folder / "messages.json"
        if not folder.is_dir():
            continue
        if not path.exists():
            print(f"warning: {path.relative_to(ROOT)} is missing; {folder.name} left out", file=sys.stderr)
            continue
        try:
            messages = json.loads(path.read_text(encoding="utf-8"))
        except ValueError as error:
            sys.exit(f"{path.relative_to(ROOT)}: {error}")
        for entry in messages.values():
            if isinstance(entry, dict) and isinstance(entry.get("message"), str):
                entry["message"] = entry["message"].replace("{APP_NAME}", literal(brand["APP_NAME"]))
        if folder.name == "en" and brand.get("EXTENSION_DESCRIPTION") and "extensionDescription" in messages:
            messages["extensionDescription"]["message"] = literal(brand["EXTENSION_DESCRIPTION"])
        out[folder.name] = messages
    if "en" not in out:
        sys.exit("Extensions/_locales/en/messages.json is missing (the manifests' default_locale)")
    for name, alias in LOCALE_ALIASES.items():
        if name in out and alias not in out:
            out[alias] = out[name]
    return out


def write_locales(target, locales):
    for name, messages in locales.items():
        folder = target / "_locales" / name
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "messages.json").write_text(json.dumps(messages, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def make_icons(folder):
    folder.mkdir(parents=True, exist_ok=True)
    for size in (16, 32, 48, 128):
        subprocess.run(["sips", "-s", "format", "png", "-z", str(size), str(size), str(ICON),
                        "--out", str(folder / f"icon-{size}.png")], check=True, capture_output=True)


def main():
    # BRANDING_FILE: a separately named copy (see build-app.sh).
    brand = read_branding(Path(os.environ.get("BRANDING_FILE") or ROOT / "branding.env"))
    locales = localized_messages(brand)
    public_key, chromium_id = chromium_key()
    if OUT.exists():
        shutil.rmtree(OUT)
    icons = OUT / "_icons"
    make_icons(icons)
    brand_js = (
        "// Generated from branding.env by scripts/build-extensions.py. Edit branding.env, not this file.\n"
        f"globalThis.BRAND = Object.freeze({json.dumps({'appName': brand['APP_NAME'], 'hostName': brand['NATIVE_HOST_NAME']})});\n"
    )
    # Safari's copy goes inside the app (in its Safari extension); it has no downloads API (see background.js).
    for browser in ("chromium", "firefox", "safari"):
        target = OUT / browser
        shutil.copytree(SOURCE / "shared", target)
        shutil.copytree(icons, target / "icons")
        (target / "brand.js").write_text(brand_js)
        write_locales(target, locales)
        manifest = fill(json.loads((SOURCE / f"manifest.{browser}.json").read_text()), brand)
        if browser == "chromium":
            manifest["key"] = public_key
        (target / "manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    shutil.rmtree(icons)
    (OUT / "ids.env").write_text(f'CHROMIUM_EXTENSION_ID="{chromium_id}"\n')
    print(f"Built extensions in {OUT.relative_to(ROOT)} (Chromium ID {chromium_id})")


if __name__ == "__main__":
    main()
