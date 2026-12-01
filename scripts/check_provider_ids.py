#!/usr/bin/env python3
"""Check provider and harness IDs throughout the JSON contract, and that no
Ruby under api/lib/ or api/app/ outside Leverage::Providers names a provider
and no Swift under mac/Sources/ outside the allowed paths compares with a
provider or harness case or keeps oneForTheMac (PRD FR-060, FR-062)."""

import argparse
import json
import re
import sys
from pathlib import Path

CONTRACT = Path(__file__).resolve().parent.parent / "api" / "contract"
# The name definition in the provider, harness and registry meta-schemas.
ID = re.compile(r"[a-z][a-z0-9]*(?:_[a-z0-9]+)*")
NAMESPACES = {"providers": "provider", "harnesses": "harness"}
NAMED_SCHEMAS = {"schemas", "$defs", "definitions"}
SCHEMA_VALUES = {"const", "default", "enum", "example", "examples"}
SCHEMA_CHILDREN = {"schema", "items", "prefixItems", "anyOf", "allOf", "oneOf", "not", "contains"}


def unique_fields(pairs):
    fields = {}
    for key, value in pairs:
        if key in fields:
            raise ValueError(f"duplicate JSON field {key!r}")
        fields[key] = value
    return fields


def read_contract(root, problems):
    documents = {}
    for path in sorted(root.rglob("*.json")):
        relative = path.relative_to(root)
        try:
            documents[relative] = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_fields)
        except (OSError, ValueError) as error:
            problems.append(f"{relative}: {error}")
    return documents


def valid_id(value, where, namespace, problems):
    if isinstance(value, str) and ID.fullmatch(value):
        return True
    problems.append(f"{where}: {namespace} ID {value!r} must be lowercase snake_case")
    return False


def declare(value, where, namespace, declarations, problems):
    if not valid_id(value, where, namespace, problems):
        return
    if value in declarations:
        problems.append(f"{where}: duplicate {namespace} ID {value!r}, already declared at {declarations[value]}")
    else:
        declarations[value] = where


def read_registry(registry, problems):
    providers = {}
    logins = set()
    entries = registry.get("credential_providers") if isinstance(registry, dict) else None
    if not isinstance(entries, list):
        problems.append("registry.json: credential_providers must be an array")
        return providers, logins
    for index, entry in enumerate(entries):
        entry = entry if isinstance(entry, dict) else {}
        provider = entry.get("provider")
        where = f"registry.json: credential_providers[{index}].provider"
        declare(provider, where, "provider", providers, problems)
        if isinstance(provider, str) and provider in providers and entry.get("kind") == "login":
            logins.add(provider)
    return providers, logins


def check_logins(descriptor, path, logins, problems):
    accepts = descriptor.get("accepts")
    accepted = accepts.get("logins") if isinstance(accepts, dict) else None
    families = accepts.get("api_token_wire_families") if isinstance(accepts, dict) else None
    # A harness that runs only tokens, as opencode does (ADR 0024 item 1),
    # accepts no login but at least one wire family.
    runs_tokens = isinstance(families, list) and bool(families)
    if not isinstance(accepted, list) or (not accepted and not runs_tokens):
        problems.append(f"{path}: accepts.logins must list at least one registry login provider, "
                        "or accepts.api_token_wire_families a wire family")
        return
    seen = {}
    for index, provider in enumerate(accepted):
        where = f"{path}: accepts.logins[{index}]"
        declare(provider, where, "login provider", seen, problems)
        if isinstance(provider, str) and provider not in logins:
            problems.append(f"{where}: {provider!r} is not a registry login provider")


def check_descriptors(documents, providers, logins, problems):
    declarations = {kind: {} for kind in NAMESPACES.values()}
    provider_files = set()
    for path, descriptor in documents.items():
        group = path.parts[0]
        if group not in NAMESPACES:
            continue
        kind = NAMESPACES[group]
        descriptor = descriptor if isinstance(descriptor, dict) else {}
        name = descriptor.get(kind)
        where = f"{path}: {kind}"
        declare(name, where, kind, declarations[kind], problems)
        matches_filename = path == Path(group, f"{name}.json")
        if not matches_filename:
            problems.append(f"{where}: descriptor ID {name!r} must match its filename in {group}/")
        if kind == "harness":
            check_logins(descriptor, path, logins, problems)
        elif isinstance(name, str) and name in providers:
            if matches_filename:
                provider_files.add(name)
        else:
            problems.append(f"{where}: provider {name!r} has no registry entry")
    for name in sorted(providers.keys() - provider_files):
        problems.append(f"providers/{name}.json: missing matching descriptor for registry provider {name!r}")
    return declarations["harness"]


def field_namespace(key, parent):
    if parent in NAMED_SCHEMAS:
        return {"ProviderName": "provider", "HarnessName": "harness"}.get(key)
    for plural, namespace in NAMESPACES.items():
        fields = (namespace, plural, f"{namespace}_id", f"{namespace}_ids")
        if key in fields or key.endswith(tuple(f"_{field}" for field in fields)):
            return namespace
    return None


def references(node, where, field=None, namespace=None):
    """Yield typed values. Schema keywords matter only under a typed field."""
    if isinstance(node, list):
        for index, value in enumerate(node):
            yield from references(value, f"{where}[{index}]", field, namespace)
    elif isinstance(node, dict):
        # OpenAPI parameter definitions put the field name beside its schema.
        if node.get("in") in ("path", "query", "header", "cookie") and "schema" in node and isinstance(node.get("name"), str):
            namespace = field_namespace(node["name"], None)
        for key, value in node.items():
            child = f"{where}.{key}"
            if namespace and field == "examples" and isinstance(value, dict) and "value" in value:
                yield from references(value["value"], f"{child}.value", "value", namespace)
                continue
            # A JSON Schema can itself be true or false.
            if isinstance(value, bool) and field in NAMED_SCHEMAS | {"properties"}:
                continue
            child_namespace = field_namespace(key, field)
            if namespace and key in SCHEMA_VALUES | SCHEMA_CHILDREN:
                child_namespace = namespace
            yield from references(value, child, key, child_namespace)
    elif namespace and node is not None and not (isinstance(node, bool) and field in SCHEMA_CHILDREN):
        yield node, where, namespace


def check(root):
    problems = []
    documents = read_contract(root, problems)
    registry = Path("registry.json")
    if registry not in documents:
        if not (root / registry).is_file():
            problems.append("registry.json: missing credential provider registry")
        return problems
    providers, logins = read_registry(documents[registry], problems)
    harnesses = check_descriptors(documents, providers, logins, problems)
    known = {"provider": providers, "harness": harnesses}
    for path, document in documents.items():
        for value, where, namespace in references(document, "$"):
            location = f"{path}: {where}"
            if valid_id(value, location, namespace, problems) and value not in known[namespace]:
                problems.append(f"{location}: unknown {namespace} ID {value!r}")
    return problems


# Provider names in code (PRD FR-060, FR-062, and the acceptance criteria
# of Providers and harnesses). Only api/lib/, api/app/ and mac/Sources/ are
# read: tests, fixtures and stand-ins (api/test/, mac/Tests/), the
# migrations (api/db/) and the contract itself name providers on purpose.
RUBY_FOLDERS = ("api/lib", "api/app")
SWIFT_FOLDERS = ("mac/Sources",)

# A Ruby file that may name a provider, and why.
RUBY_ALLOWED = {
    "api/lib/leverage/providers.rb":
        "Leverage::Providers, the one place the server reads provider facts from (FR-060)",
}

# A Swift path (a file, or a folder ending in /) that may compare with a
# provider or harness case, the kinds of naming it may use, and why.
COMPARISON, SWITCH_CASE, ONE_FOR_THE_MAC = "comparison", "case pattern", "oneForTheMac"
SWIFT_ALLOWED = {
    "mac/Sources/LeverageKit/Generated/": (
        {COMPARISON, SWITCH_CASE},
        "generated from the contract by scripts/generate_swift_contract.py"),
    "mac/Sources/LeverageKit/ProviderTables.swift": (
        {COMPARISON, SWITCH_CASE},
        "the one reader of the generated descriptors, which the Mac asks every fact (FR-062)"),
    "mac/Sources/LeverageKit/ProviderCatalog.swift": (
        {SWITCH_CASE},
        "loginUsage(for:): each harness's login usage source, data the descriptors do not carry yet, "
        "in an exhaustive switch with no default"),
    "mac/Sources/LeverageRunner/Harnesses/": (
        {COMPARISON, SWITCH_CASE},
        "the harness translations and their one exhaustive switch over Harness (FR-068)"),
    "mac/Sources/LeverageHelper/Readers/": (
        {COMPARISON, SWITCH_CASE},
        "the helper's login usage readers, one per harness's tool (ADR 0022 proposal, Lints)"),
}


def lower_camel(name):
    head, *rest = name.split("_")
    return head + "".join(part[:1].upper() + part[1:] for part in rest)


def code_names(documents):
    """The registry's provider names and the harness files' names."""
    registry = documents.get(Path("registry.json"))
    entries = registry.get("credential_providers", []) if isinstance(registry, dict) else []
    providers = sorted({entry["provider"] for entry in entries
                        if isinstance(entry, dict) and isinstance(entry.get("provider"), str)})
    harnesses = sorted({document["harness"] for path, document in documents.items()
                        if path.parts[0] == "harnesses" and isinstance(document, dict)
                        and isinstance(document.get("harness"), str)})
    return providers, harnesses


def ruby_pattern(names):
    """A provider name as a whole string or symbol literal: "gemini", 'grok',
    :codex, or a word of %w[...]. A comment line is prose and is not read."""
    names = "|".join(re.escape(name) for name in sorted(names, key=len, reverse=True))
    return re.compile(rf"([\"'])({names})\1|(?<![\w:]):({names})\b|%[wi][\[(].*\b({names})\b")


def swift_patterns(cases):
    cases = "|".join(re.escape(case) for case in sorted(cases, key=len, reverse=True))
    member = rf"(?:\b(?:Provider|Harness)|(?<![\w)\]?!]))\.({cases})\b"
    comparison = re.compile(rf"(?:==|!=)\s*(?:(?:Provider|Harness))?\.({cases})\b|{member}\s*(?:==|!=)")
    return comparison, re.compile(rf"^\.({cases})$")


def code_files(root, folders, suffix):
    for folder in folders:
        base = root / folder
        if base.is_dir():
            yield from (path for path in sorted(base.rglob(f"*{suffix}")) if path.is_file())


def ruby_offences(root, providers):
    if not providers:
        return []
    pattern = ruby_pattern(providers)
    offences = []
    for path in code_files(root, RUBY_FOLDERS, ".rb"):
        relative = path.relative_to(root).as_posix()
        if relative in RUBY_ALLOWED:
            continue
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if not line.lstrip().startswith("#") and pattern.search(line):
                offences.append(f"{relative}:{number}: a provider name outside Leverage::Providers "
                                f"(FR-060); read the fact from Leverage::Providers: {line.strip()}")
    return offences


def swift_allowed(relative, kind):
    for allowed, (kinds, _why) in SWIFT_ALLOWED.items():
        if (relative == allowed or (allowed.endswith("/") and relative.startswith(allowed))) and kind in kinds:
            return True
    return False


def switch_cases(line, single):
    """The enum cases a `case` pattern names: `case .a, .b:` or `if case .a = x`."""
    found = []
    for match in re.finditer(r"\bcase\s+([^:=]*)", line):
        for part in match[1].split(","):
            case = single.match(part.strip())
            if case:
                found.append(case[1])
    return found


def swift_offences(root, providers, harnesses):
    cases = {lower_camel(name) for name in providers + harnesses}
    if not cases:
        return []
    comparison, single = swift_patterns(cases)
    offences = []
    for path in code_files(root, SWIFT_FOLDERS, ".swift"):
        relative = path.relative_to(root).as_posix()
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            stripped = line.lstrip()
            if stripped.startswith(("//", "/*", "*")):
                continue
            kinds = []
            if "oneForTheMac" in line:
                kinds.append((ONE_FOR_THE_MAC, "oneForTheMac"))
            if comparison.search(line):
                kinds.append((COMPARISON, "a comparison with a provider or harness case"))
            if switch_cases(line, single):
                kinds.append((SWITCH_CASE, "a case pattern on a provider or harness"))
            for kind, what in kinds:
                if not swift_allowed(relative, kind):
                    offences.append(f"{relative}:{number}: {what} outside the allowed paths (FR-062); "
                                    f"read the fact from ProviderTables: {stripped}")
    return offences


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--contract", type=Path, default=CONTRACT)
    parser.add_argument("--root", type=Path, default=CONTRACT.parent.parent,
                        help="the repository whose api/lib, api/app and mac/Sources are read")
    arguments = parser.parse_args(argv)
    problems = check(arguments.contract)
    documents = read_contract(arguments.contract, [])
    providers, harnesses = code_names(documents)
    problems += ruby_offences(arguments.root, providers)
    problems += swift_offences(arguments.root, providers, harnesses)
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        return 1
    print("OK: contract provider and harness IDs agree with their declarations, "
          "and no code outside the allowed paths names a provider.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
