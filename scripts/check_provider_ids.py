#!/usr/bin/env python3
"""Check provider and harness IDs throughout the JSON contract."""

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
    if not isinstance(accepted, list) or not accepted:
        problems.append(f"{path}: accepts.logins must list at least one registry login provider")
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


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--contract", type=Path, default=CONTRACT)
    arguments = parser.parse_args(argv)
    problems = check(arguments.contract)
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        return 1
    print("OK: contract provider and harness IDs agree with their declarations.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
