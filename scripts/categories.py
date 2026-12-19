"""Categories, subcategories and keyword rules for the converter tab.

A *label* is either "Category" or "Category/Subcategory" (subcategories are optional).
  * config/categories.json maps each category to its subcategories, e.g.
        {"Travel": ["Amtrak", "Uber"], "Groceries": []}
    A plain list of category names is also accepted.
  * config/category_rules.json maps a lowercase keyword to a label, e.g.
        {"amtrak mobile": "Travel/Amtrak", "kroger": "Groceries"}
The CSV stores the two parts in separate columns: Type (category) and Subcategory.
"""
import json
from pathlib import Path

import streamlit as st

CONFIG_DIR = Path(__file__).parent.parent / "config"
RULES_FILE = CONFIG_DIR / "category_rules.json"
CATEGORIES_FILE = CONFIG_DIR / "categories.json"
UNCAT = "Uncategorized"
SEP = "/"


# ---------------------------------------------------------------- label helpers
def split_label(label) -> tuple:
    """"Travel/Amtrak" -> ("Travel", "Amtrak"); "Travel" -> ("Travel", ""). Splits on the first "/"."""
    cat, _, sub = str(label or "").strip().partition(SEP)
    return cat.strip(), sub.strip()


def join_label(cat: str, sub: str = "") -> str:
    cat, sub = cat.strip(), sub.strip()
    return f"{cat}{SEP}{sub}" if cat and sub else cat


def clean_label(label) -> str:
    """Tidy spacing around the slash: "Travel / Amtrak" -> "Travel/Amtrak"."""
    return join_label(*split_label(label))


def parse_new_label(text: str, cmap: dict) -> tuple:
    """Validate a category typed into the new-category box ("Lyft" or "Travel/Lyft").
    Returns (label, None) or (None, error message). Existing categories and subcategories
    are matched ignoring case, so "travel/uber" reuses "Travel/Uber"."""
    s = str(text or "").strip()
    if not s:
        return None, "Please enter a category name."
    if s.count(SEP) > 1:
        return None, "Use at most one '/' (Category/Subcategory)."
    cat, sub = split_label(s)
    if not cat:
        return None, "The category name can't be empty."
    if SEP in s and not sub:
        return None, "The subcategory name can't be empty."
    if cat.lower() == UNCAT.lower():
        return None, f"'{UNCAT}' is reserved."
    cat = {c.lower(): c for c in cmap}.get(cat.lower(), cat)
    if sub:
        sub = {x.lower(): x for x in cmap.get(cat, [])}.get(sub.lower(), sub)
    return join_label(cat, sub), None


# ------------------------------------------------------------------ categories
def load_categories() -> dict:
    """{category: [subcategories]} from categories.json, in file order."""
    try:
        with open(CATEGORIES_FILE) as f:
            data = json.load(f)
        if isinstance(data, dict):
            items = data.items()
        elif isinstance(data, list):  # older format: just category names
            items = ((c, []) for c in data)
        else:
            raise TypeError
        out = {}
        for cat, subs in items:
            cat = str(cat).strip()
            if not cat:
                continue
            if SEP in cat:
                st.warning(f"Category '{cat}' in config/categories.json contains '/', which isn't allowed, so it was skipped.")
                continue
            if subs is None:
                subs = []
            elif isinstance(subs, str):
                subs = [subs]
            clean = []
            for s in subs:
                s = str(s).strip()
                if not s or s in clean:
                    continue
                if SEP in s:
                    st.warning(f"Subcategory '{s}' under '{cat}' in config/categories.json contains '/', so it was skipped.")
                    continue
                clean.append(s)
            out[cat] = clean
        return out
    except (FileNotFoundError, json.JSONDecodeError, TypeError, AttributeError):
        st.warning("config/categories.json is missing or invalid; only categories from saved rules will be offered.")
        return {}


def merge_extras(cmap: dict, labels) -> dict:
    """Copy of cmap that also includes the categories/subcategories used by the given labels
    (from saved rules or one-off choices) that aren't in categories.json."""
    out = {c: list(s) for c, s in cmap.items()}
    for label in sorted({clean_label(l) for l in labels}):
        cat, sub = split_label(label)
        if not cat or cat == UNCAT:
            continue
        subs = out.setdefault(cat, [])
        if sub and sub not in subs:
            subs.append(sub)
    return out


def label_list(cmap: dict) -> list:
    """Every selectable label: "Travel", "Travel/Amtrak", "Travel/Uber", "Utilities", ..."""
    out = []
    for cat, subs in cmap.items():
        out.append(cat)
        out.extend(join_label(cat, s) for s in subs)
    return out


def all_subcategories(cmap: dict) -> list:
    return sorted({s for subs in cmap.values() for s in subs})


def subcategory_mismatches(df, cmap: dict) -> tuple:
    """Rows whose Subcategory isn't one of their Type's subcategories.
    Returns (distinct (Type, Subcategory) pairs, number of rows)."""
    pairs = df[["Type", "Subcategory"]].dropna()
    pairs = pairs[pairs["Subcategory"].astype(str).str.strip() != ""]
    bad = pairs[[s not in cmap.get(t, []) for t, s in zip(pairs["Type"], pairs["Subcategory"])]]
    return sorted(set(bad.itertuples(index=False, name=None))), len(bad)


# ----------------------------------------------------------------------- rules
def load_rules() -> dict:
    try:
        with open(RULES_FILE) as f:
            data = json.load(f)
        rules = {str(k).strip().lower(): clean_label(v) for k, v in data.items()}
        return {k: v for k, v in rules.items() if k and v}
    except (FileNotFoundError, json.JSONDecodeError, AttributeError):
        return {}


def save_rules(rules: dict):
    CONFIG_DIR.mkdir(exist_ok=True)
    with open(RULES_FILE, "w") as f:
        json.dump(dict(sorted(rules.items())), f, indent=2)


def match_rule(desc: str, rules: dict):
    """Longest matching keyword wins (so 'uber eats' beats 'uber'). Returns a label or None."""
    d = desc.lower()
    hits = [k for k in rules if k in d]
    return rules[max(hits, key=len)] if hits else None