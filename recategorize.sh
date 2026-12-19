#!/usr/bin/env bash
# Re-apply config/category_rules.json to every CSV in storage/parsed-data.
#
# Run it from anywhere after you change a keyword rule (category or subcategory):
#     bash recategorize.sh --dry-run    # preview what would change, writes nothing
#     bash recategorize.sh              # apply the changes
#
# For each saved CSV, every row whose Description matches a rule gets that rule's Type and
# Subcategory (longest matching keyword wins, same as the app). Rows that match no rule are
# left alone, so manual table edits and "this entry only" choices on unmatched rows survive.
# Rows that DO match a rule are overwritten, including ones you edited by hand.
# Before any CSV is changed, a copy is saved in storage/parsed-data-backups/<timestamp>/.
set -euo pipefail

# Project root = the folder this script lives in (pwd -W gives a Windows path under Git Bash)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && (pwd -W 2>/dev/null || pwd))"

# Pick a Python: $PYTHON if set, then the project's virtual environment, then the system one
if [[ -n "${PYTHON:-}" ]]; then
    PY="$PYTHON"
elif [[ -x "$ROOT/.venv/bin/python" ]]; then
    PY="$ROOT/.venv/bin/python"
elif [[ -x "$ROOT/.venv/Scripts/python.exe" ]]; then
    PY="$ROOT/.venv/Scripts/python.exe"
elif command -v python3 >/dev/null 2>&1; then
    PY="python3"
elif command -v python >/dev/null 2>&1; then
    PY="python"
else
    echo "Python not found. Activate your virtual environment or install Python 3." >&2
    exit 1
fi

exec "$PY" - "$ROOT" "$@" <<'PYEOF'
import argparse
import json
import logging
import os
import shutil
import sys
from collections import Counter
from datetime import datetime
from pathlib import Path

logging.getLogger("streamlit").setLevel(logging.ERROR)  # categories.py imports streamlit; keep it quiet
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(errors="replace")

root = Path(sys.argv[1])
sys.argv = [sys.argv[0]] + sys.argv[2:]
sys.path.insert(0, str(root / "scripts"))

try:
    import pandas as pd
    import categories as C
    from storage import PARSED_DIR
except ImportError as e:
    sys.exit(f"Couldn't import the app's modules ({e}). Activate your virtual environment "
             "(pip install -r requirements.txt) and run this from the project.")


def clip(s: str, n: int = 40) -> str:
    return s if len(s) <= n else s[: n - 3] + "..."


def label_of(type_: str, sub: str) -> str:
    return C.join_label(type_, sub) if type_ else "(blank)"


def load_usable_rules() -> dict:
    if not C.RULES_FILE.exists():
        sys.exit(f"{C.RULES_FILE} not found, so there are no rules to apply.")
    try:
        with open(C.RULES_FILE) as f:
            json.load(f)
    except json.JSONDecodeError as e:
        sys.exit(f"{C.RULES_FILE.name} isn't valid JSON ({e}). Fix it and run again.")
    rules = {}
    for kw, label in C.load_rules().items():
        if "/" in C.split_label(label)[1]:
            print(f'Warning: skipping rule "{kw}" -> "{label}" (use at most one "/").')
        else:
            rules[kw] = label
    # Typos like "Travle/Amtrak" would silently create a new category, so point them out
    cmap = C.load_categories()
    if cmap:
        for kw, label in rules.items():
            cat, sub = C.split_label(label)
            if cat not in cmap:
                print(f'Warning: rule "{kw}" -> "{label}": category "{cat}" is not in categories.json.')
            elif sub and sub not in cmap[cat]:
                print(f'Warning: rule "{kw}" -> "{label}": subcategory "{sub}" is not listed under "{cat}" in categories.json.')
    return rules


def recategorize(df: "pd.DataFrame", rules: dict):
    """Apply the rules to one CSV's rows. Returns (new_df, transitions, rows_changed) where
    transitions maps (old label, new label) to [count, example descriptions]."""
    types, subs = df["Type"].tolist(), df["Subcategory"].tolist()
    transitions, changed = {}, 0
    for i, desc in enumerate(df["Description"].tolist()):
        label = C.match_rule(desc, rules)
        if not label:
            continue
        cat, sub = C.split_label(label)
        if (cat, sub) == (types[i], subs[i]):
            continue
        key = (label_of(types[i], subs[i]), label_of(cat, sub))
        entry = transitions.setdefault(key, [0, []])
        entry[0] += 1
        if desc not in entry[1] and len(entry[1]) < 3:
            entry[1].append(desc)
        types[i], subs[i] = cat, sub
        changed += 1
    out = df.copy()
    out["Type"], out["Subcategory"] = types, subs
    return out, transitions, changed


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Re-apply config/category_rules.json to every CSV in storage/parsed-data.")
    ap.add_argument("-n", "--dry-run", action="store_true",
                    help="show what would change without writing or backing up anything")
    args = ap.parse_args()

    rules = load_usable_rules()
    if not rules:
        print("No usable rules found in category_rules.json. Nothing to do.")
        return 0
    files = sorted(PARSED_DIR.glob("*.csv")) if PARSED_DIR.is_dir() else []
    if not files:
        print(f"No CSV files found in {PARSED_DIR}. Nothing to do.")
        return 0

    verb = "would change" if args.dry_run else "changed"
    print(f"{len(rules)} rule(s), {len(files)} CSV file(s)" + ("  [dry run: nothing will be written]" if args.dry_run else ""))
    all_transitions, files_changed, rows_total, errors = {}, 0, 0, 0
    backup_dir = PARSED_DIR.parent / "parsed-data-backups" / datetime.now().strftime("%Y%m%d-%H%M%S")

    for path in files:
        try:
            df = pd.read_csv(path, dtype=str, keep_default_na=False)  # read as text so nothing else is altered
            missing = [c for c in ("Description", "Type") if c not in df.columns]
            if missing:
                print(f"  {path.name}: skipped (no {', '.join(missing)} column)")
                errors += 1
                continue
            if "Subcategory" not in df.columns:  # older CSV: add the column right after Type
                df.insert(df.columns.get_loc("Type") + 1, "Subcategory", "")
            new_df, transitions, changed = recategorize(df, rules)
            if not changed:
                continue
            if not args.dry_run:
                backup_dir.mkdir(parents=True, exist_ok=True)
                shutil.copy2(path, backup_dir / path.name)
                tmp = path.with_name(path.name + ".tmp")
                try:
                    new_df.to_csv(tmp, index=False)
                    os.replace(tmp, path)
                finally:
                    if tmp.exists():
                        tmp.unlink()
            print(f"  {path.name}: {changed} row(s) {verb}")
            files_changed += 1
            rows_total += changed
            for key, (n, examples) in transitions.items():
                agg = all_transitions.setdefault(key, [0, []])
                agg[0] += n
                for ex in examples:
                    if ex not in agg[1] and len(agg[1]) < 3:
                        agg[1].append(ex)
        except Exception as e:  # keep going so one bad file doesn't block the rest
            print(f"  {path.name}: skipped ({e})")
            errors += 1

    if all_transitions:
        print(f"\nWhat {verb}:")
        for (old, new), (n, examples) in sorted(all_transitions.items(), key=lambda kv: -kv[1][0]):
            print(f"  {old} -> {new}: {n} row(s)")
            print("      e.g. " + "; ".join(clip(x) for x in examples))
    print(f"\n{rows_total} row(s) in {files_changed} file(s) {verb}." if rows_total else "\nEverything already matches your rules. Nothing to change.")
    if rows_total and not args.dry_run:
        print(f"Originals were backed up to {backup_dir}")
        print("Reload the app (or rerun the page) to see the changes in the Analysis tab.")
    elif rows_total:
        print("Run again without --dry-run to apply.")
    if errors:
        print(f"{errors} file(s) had problems (see above).")
    return 1 if errors else 0


sys.exit(main())
PYEOF