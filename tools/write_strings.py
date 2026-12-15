#!/usr/bin/env python3
"""Merges translations (a Python dict file) into Resources/fr.lproj/Localizable.strings, keeping existing ones."""
import os, re, sys, runpy
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
path = os.path.join(ROOT, "Resources", "fr.lproj", "Localizable.strings")
STR = r'"((?:[^"\\]|\\.)*)"'
def unesc(s): return s.replace('\\"', '"').replace("\\n", "\n").replace("\\\\", "\\")
def esc(s): return s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
table = {}
if os.path.exists(path):
    for m in re.finditer(STR + r'\s*=\s*' + STR + r'\s*;', open(path, encoding="utf-8").read()):
        table[unesc(m.group(1))] = unesc(m.group(2))
for f in sys.argv[1:]:
    table.update(runpy.run_path(f)["FR"])
with open(path, "w", encoding="utf-8") as out:
    out.write("/* Rebord — French. English source strings are the keys. Checked by tools/i18n_check.py */\n\n")
    for k in sorted(table, key=str.lower):
        out.write(f'"{esc(k)}" = "{esc(table[k])}";\n')
print(len(table), "translations")
