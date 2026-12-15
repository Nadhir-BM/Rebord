#!/usr/bin/env python3
"""Lists every interface string of Rebord and checks that fr.lproj/Localizable.strings translates it.

Usage: python3 tools/i18n_check.py            -> report, exit 1 if a string is missing
       python3 tools/i18n_check.py --keys     -> print every key (one per line)
Looks at: t("…") in the HTML pages, data-i18n / data-i18n-title / data-i18n-ph attributes,
the titles of row()/head()/segs() in Settings, and L("…") in the Swift sources.
"""
import os, re, sys, glob

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STR = r'"((?:[^"\\]|\\.)*)"'


def unescape(s):
    return s.encode("utf-8").decode("unicode_escape").encode("latin-1").decode("utf-8") if "\\" in s else s


def web_keys():
    keys = set()
    for path in glob.glob(os.path.join(ROOT, "web", "*.html")) + glob.glob(os.path.join(ROOT, "web", "*.js")):
        src = open(path, encoding="utf-8").read()
        for m in re.finditer(r'(?<![\w.])t\(\s*' + STR, src):
            keys.add(unescape(m.group(1)))
        for m in re.finditer(r'data-i18n(?:-title|-ph)?="([^"]+)"', src):
            keys.add(m.group(1))
        for m in re.finditer(r'\brow\(\s*"[^"]*",\s*' + STR + r'(?:,\s*' + STR + r')?', src):
            keys.add(unescape(m.group(1)))
            if m.group(2):
                keys.add(unescape(m.group(2)))
        for m in re.finditer(r'\bhead\(\s*' + STR + r',\s*' + STR, src):
            keys.update([unescape(m.group(1)), unescape(m.group(2))])
        for m in re.finditer(r'\bsegs\(\s*"[^"]*",\s*\[(.*?\])\s*\]', src, re.S):
            for lm in re.finditer(r'\[\s*(?:"[^"]*"|\d+)\s*,\s*' + STR + r'\s*\]', m.group(1)):
                keys.add(unescape(lm.group(1)))
    # built from data at run time: t(f[0]) on the font names
    keys.update(["System", "Serif"])
    return keys


def swift_keys():
    keys = set()
    for path in glob.glob(os.path.join(ROOT, "Sources", "*.swift")):
        src = open(path, encoding="utf-8").read()
        for m in re.finditer(r'(?<![\w.])L\(\s*' + STR, src):
            keys.add(unescape(m.group(1)))
    return keys


def strings_file(path):
    table = {}
    if not os.path.exists(path):
        return table
    src = open(path, encoding="utf-8").read()
    for m in re.finditer(STR + r'\s*=\s*' + STR + r'\s*;', src):
        table[unescape(m.group(1))] = unescape(m.group(2))
    return table


# Names that stay the same in every language (brands, the app's own name, language names, shortcuts).
SAME = {"Rebord", "English", "Français", "Emoji", "Mono", "Aa", "iCloud"}

if __name__ == "__main__":
    keys = (web_keys() | swift_keys()) - {""}
    keys = {k for k in keys if not re.fullmatch(r"[\W\d_]*|%@", k)}
    if "--keys" in sys.argv:
        print("\n".join(sorted(keys)))
        sys.exit(0)
    fr = strings_file(os.path.join(ROOT, "Resources", "fr.lproj", "Localizable.strings"))
    missing = sorted(k for k in keys if k not in fr and k not in SAME)
    unused = sorted(k for k in fr if k not in keys)
    bad = sorted(k for k, v in fr.items() if k.count("%@") != v.count("%@"))
    print(f"{len(keys)} strings, {len(fr)} French translations")
    for k in missing:
        print("MISSING:", k)
    for k in bad:
        print("PLACEHOLDERS DIFFER:", k)
    for k in unused:
        print("unused:", k)
    sys.exit(1 if missing or bad else 0)
