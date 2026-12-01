#!/usr/bin/env python3
"""Check the model catalog, api/contract/models.json (contract decision UX-5, FR-070).

The catalog lists each login provider's models and the efforts each model
accepts, and each token provider's dated snapshot with every model's
vendor, tools, context window and price; the server refuses a model or an
effort it does not list, and the Mac reads the same list from the generated
ModelCatalog.swift. An entry is never invented: each says how it is known.
This check fails on

  * a token snapshot for a provider whose descriptor (--providers) names no
    api.wire_families, or one with a login's native_effort or default_model;
  * a token model with no vendor, no supports_tools true or false, no
    context window, or no price; a price whose evidence is not documented,
    whose source is no page or whose date is missing; a rate that is not a
    decimal string (cache_write may be null), or a long-prompt tier with no
    threshold (a model a source cannot price is left out, never guessed);
  * a login model that carries a price, supports_tools, context window or
    vendor (a login needs neither);

  * an evidence level outside the catalog's evidence_levels, or a catalog
    without them;
  * an empty source, or a missing date (checked_on) or one that is not a
    calendar date in the form YYYY-MM-DD;
  * a documented fact whose source is not a page address (https://);
  * a help or probe fact whose source is not a path to a file in the
    repository (a recorded reply, a probe, or a saved --help output), or a
    model id or default model whose cited file does not name it as a whole
    id (the file may name it anywhere: what the file says about it is for
    the reviewer of the pull request to read);
  * efforts whose evidence is not documented (a tool's --help lists efforts
    for the whole tool and never says which model accepts which);
  * an effort, or a model id, listed twice;
  * a default model that is not among the provider's models;
  * a provider that is not a provider of the registry, a provider
    listed twice, or a login provider missing.

No automated job reaches a provider: the catalog changes by a pull request
that edits models.json with the new entry's evidence and date (DEPLOY.md,
"Updating the model list").

Usage: python3 scripts/check_model_catalog.py [--models PATH] [--registry PATH] [--providers DIR] [--root PATH]
Standard library only; exits 0 when the catalog holds, 1 otherwise.
"""

import argparse
import datetime
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DATE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
DECIMAL = re.compile(r"^(0|[1-9][0-9]*)(\.[0-9]{1,6})?$")
NAME = re.compile(r"^[a-z][a-z0-9]*(_[a-z0-9]+)*$")
RECORDED = ("help", "probe", "probe (full environment)")


def fact_problems(where, fact, levels, root, value=None):
    """Problems with one fact; value is the model id or default it evidences."""
    problems = []
    evidence = fact.get("evidence")
    if evidence not in levels:
        problems.append(f"{where}: evidence {evidence!r} is not one of {', '.join(levels)}")
    source = fact.get("source")
    if not isinstance(source, str) or not source.strip():
        problems.append(f"{where}: the source is empty")
    elif evidence == "documented" and not source.startswith("https://"):
        problems.append(f"{where}: a documented fact must cite a page address (https://), not {source!r}")
    elif evidence in RECORDED:
        path = source.split("#", 1)[0]
        if "://" in source or path.startswith("/") or ".." in Path(path).parts:
            problems.append(f"{where}: a {evidence} fact must cite a repository path, not {source!r}")
        elif not (root / path).is_file():
            problems.append(f"{where}: {path} is not a file in the repository ({evidence} evidence)")
        elif isinstance(value, str) and not names(
                (root / path).read_text(encoding="utf-8", errors="replace"), value):
            problems.append(f"{where}: {path} does not name {value!r} ({evidence} evidence)")
    if not is_date(fact.get("checked_on")):
        problems.append(f"{where}: checked_on is missing or not a date")
    return problems


def names(text, value):
    """Whether text holds value as a whole id, not as part of a longer one.

    grok-4 is not named by a file that holds only grok-4.6 or grok-4-fast.
    A full stop that ends a sentence after the id does not count as part of
    it. Where in the file the id stands is not checked.
    """
    return re.search(rf"(?<![\w-]){re.escape(value)}(?![\w-]|\.\w)", text) is not None


def is_date(value):
    if not isinstance(value, str) or not DATE.match(value):
        return False
    try:
        datetime.date.fromisoformat(value)
    except ValueError:
        return False
    return True


def decimal_problems(where, prices):
    """Problems with one tier of a token model's price: each rate a decimal
    string, cache_write one or null."""
    problems = []
    for key in ("input", "output", "cache_read", "cache_write"):
        value = prices.get(key, "missing") if isinstance(prices, dict) else "missing"
        if key == "cache_write" and value is None:
            continue
        if not isinstance(value, str) or not DECIMAL.match(value):
            problems.append(f"{where}: {key} {value!r} is not a decimal string of US dollars per million tokens")
    return problems


def token_model_problems(where, model, levels, root):
    """FR-070: a token model states its vendor, whether it supports tools,
    its context window and a documented, dated price."""
    problems = fact_problems(where, model, levels, root)
    if not isinstance(model.get("vendor"), str) or not NAME.match(model["vendor"]):
        problems.append(f"{where}: vendor is missing or not a lower snake case name")
    if not isinstance(model.get("supports_tools"), bool):
        problems.append(f"{where}: supports_tools must say true or false (FR-070)")
    window = model.get("context_window")
    if not isinstance(window, int) or isinstance(window, bool) or window < 1:
        problems.append(f"{where}: context_window must be a whole number of tokens")
    price = model.get("price")
    if not isinstance(price, dict):
        return problems + [f"{where}: a token model has a price; leave out a model you cannot price (FR-077)"]
    if price.get("evidence") != "documented":
        problems.append(f"{where} price: the price must be documented, not {price.get('evidence')!r}")
    problems += fact_problems(f"{where} price", price, levels, root)
    problems += decimal_problems(f"{where} price", price)
    long_prompt = price.get("long_prompt", "missing")
    if long_prompt is not None:
        if not isinstance(long_prompt, dict):
            problems.append(f"{where} price: long_prompt is a tier or null")
        else:
            threshold = long_prompt.get("from_prompt_tokens")
            if not isinstance(threshold, int) or isinstance(threshold, bool) or threshold < 1:
                problems.append(f"{where} price long_prompt: from_prompt_tokens must be a whole number above 0")
            problems += decimal_problems(f"{where} price long_prompt", long_prompt)
    return problems


def token_entry_problems(name, entry, descriptor, levels, root):
    """A token provider's snapshot: only for a provider whose descriptor
    names its wire families (ADR 0024 item 5), with no login fields."""
    problems = []
    if not (descriptor.get("api") or {}).get("wire_families"):
        problems.append(f"{name}: a token snapshot needs the descriptor's api.wire_families, and "
                        f"providers/{name}.json names no wire family")
    for key in ("native_effort", "default_model"):
        if key in entry:
            problems.append(f"{name}: a token provider's entry has no {key}; its models carry prices")
    ids = []
    for model in entry.get("models", []):
        model_id = model.get("id")
        if model_id in ids:
            problems.append(f"{name} {model_id}: the model is listed twice")
        ids.append(model_id)
        problems += token_model_problems(f"{name} {model_id}", model, levels, root)
    return problems


def check(models, registry, root, providers_folder=None):
    problems = []
    levels = models.get("evidence_levels")
    if not isinstance(levels, list) or not levels:
        return ["models.json has no evidence_levels"]
    providers_folder = providers_folder or root / "api" / "contract" / "providers"
    logins = [entry["provider"] for entry in registry.get("credential_providers", []) if entry.get("kind") == "login"]
    tokens = [entry["provider"] for entry in registry.get("credential_providers", []) if entry.get("kind") == "api_token"]
    seen = []
    for entry in models.get("providers", []):
        name = entry.get("provider")
        if name in seen:
            problems.append(f"{name}: the provider is listed twice")
        seen.append(name)
        if name in tokens:
            path = providers_folder / f"{name}.json"
            descriptor = json.loads(path.read_text(encoding="utf-8")) if path.is_file() else {}
            problems += token_entry_problems(name, entry, descriptor, levels, root)
            continue
        if name not in logins:
            problems.append(f"{name}: not a provider of the registry ({', '.join(logins + tokens)})")
        for key in ("price", "supports_tools", "context_window", "vendor"):
            if any(key in model for model in entry.get("models", [])):
                problems.append(f"{name}: a login model carries no {key}: the tool, not Leverage, pays for its work")
        native = entry.get("native_effort") or {}
        problems += fact_problems(f"{name} native_effort", native, levels, root)
        default = entry.get("default_model")
        if default is not None:
            problems += fact_problems(f"{name} default_model", default, levels, root, default.get("value"))
        ids = []
        for model in entry.get("models", []):
            model_id = model.get("id")
            where = f"{name} {model_id}"
            if model_id in ids:
                problems.append(f"{where}: the model is listed twice")
            ids.append(model_id)
            problems += fact_problems(where, model, levels, root, model_id)
            efforts = model.get("efforts")
            if efforts is None:
                continue
            if efforts.get("evidence") != "documented":
                problems.append(f"{where}: efforts must be documented, not {efforts.get('evidence')!r}")
            problems += fact_problems(f"{where} efforts", efforts, levels, root)
            values = efforts.get("values", [])
            for value in sorted({v for v in values if values.count(v) > 1}):
                problems.append(f"{where}: the effort {value!r} is listed twice")
        if default is not None and default.get("value") not in ids:
            problems.append(f"{name}: the default model {default.get('value')!r} is not among its models")
    for name in logins:
        if name not in seen:
            problems.append(f"{name}: the login provider is missing from models.json")
    return problems


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--models", type=Path, default=ROOT / "api" / "contract" / "models.json")
    parser.add_argument("--registry", type=Path, default=ROOT / "api" / "contract" / "registry.json")
    parser.add_argument("--providers", type=Path, default=ROOT / "api" / "contract" / "providers")
    parser.add_argument("--root", type=Path, default=ROOT)
    arguments = parser.parse_args(argv)
    try:
        models = json.loads(arguments.models.read_text(encoding="utf-8"))
        registry = json.loads(arguments.registry.read_text(encoding="utf-8"))
        problems = check(models, registry, arguments.root.resolve(), arguments.providers)
    except (OSError, ValueError) as error:
        print(f"check_model_catalog: {error}", file=sys.stderr)
        return 1
    for problem in problems:
        print(problem)
    if problems:
        print(f"check_model_catalog: {len(problems)} problem(s) in models.json")
        return 1
    print("OK: the model catalog lists only evidenced entries.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
