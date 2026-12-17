#!/usr/bin/env python3
"""Self-test for generate_swift_contract.py.

Runs the generator on the real registry and interface schema, whose output
must equal the committed Swift file, and on doctored copies written to a
temporary folder, each of which must change the output or fail and say
why. Each case is a drift the generator or its --check must catch, or a
naming it could get wrong.

Usage: python3 scripts/test_generate_swift_contract.py [-v]
Standard library only; exits 0 when every case behaves as expected.
"""

import copy
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SCRIPT = HERE / "generate_swift_contract.py"
REGISTRY = ROOT / "api" / "contract" / "registry.json"
OPENAPI = ROOT / "api" / "contract" / "openapi.json"
HOOKS = ROOT / "api" / "contract" / "hooks.json"
READERS = ROOT / "api" / "contract" / "readers.json"
OUTPUT = ROOT / "mac" / "Sources" / "LeverageKit" / "Generated" / "Contract.swift"
AGENT_TOOLS = OUTPUT.with_name("AgentTools.swift")
GATED_AGENT_TOOLS = OUTPUT.with_name("GatedAgentTools.swift")
MODEL_CATALOG = OUTPUT.with_name("ModelCatalog.swift")
MODELS = ROOT / "api" / "contract" / "models.json"
PROVIDERS = ROOT / "api" / "contract" / "providers"
HARNESSES = ROOT / "api" / "contract" / "harnesses"
SCHEMAS = ROOT / "api" / "contract" / "meta"
STAND_INS = ROOT / "mac" / "Tests" / "StandIns" / "providers.json"
ROLES = ROOT / "api" / "contract" / "roles.json"
VERBOSE = "-v" in sys.argv[1:]


def load(path):
    return json.loads(path.read_text(encoding="utf-8"))


def run(registry, openapi, *arguments, output_text=None, hooks=None, readers=None):
    """Run the generator on the given objects; return (code, output, Swift)."""
    with tempfile.TemporaryDirectory() as folder:
        registry_path = Path(folder) / "registry.json"
        openapi_path = Path(folder) / "openapi.json"
        hooks_path = Path(folder) / "hooks.json"
        readers_path = Path(folder) / "readers.json"
        output_path = Path(folder) / "Contract.swift"
        registry_path.write_text(json.dumps(registry), encoding="utf-8")
        openapi_path.write_text(json.dumps(openapi), encoding="utf-8")
        hooks_path.write_text(json.dumps(hooks if hooks is not None else load(HOOKS)), encoding="utf-8")
        if readers is not None:
            readers_path.write_text(json.dumps(readers), encoding="utf-8")
            arguments = ("--readers", str(readers_path), *arguments)
        if output_text is not None:
            output_path.write_text(output_text, encoding="utf-8")
        result = subprocess.run(
            [sys.executable, "-I", str(SCRIPT),
             "--registry", str(registry_path), "--openapi", str(openapi_path),
             "--hooks", str(hooks_path), "--output", str(output_path), *arguments],
            capture_output=True, text=True, check=False)
        swift = output_path.read_text(encoding="utf-8") if output_path.exists() else None
    return result.returncode, result.stdout + result.stderr, swift


def run_catalog(models, *arguments, catalog_text=None):
    """Run the generator on the real registry and the given model catalog;
    return (code, output, ModelCatalog.swift)."""
    with tempfile.TemporaryDirectory() as folder:
        models_path = Path(folder) / "models.json"
        models_path.write_text(json.dumps(models), encoding="utf-8")
        output_path = Path(folder) / "Contract.swift"
        catalog_path = output_path.with_name("ModelCatalog.swift")
        if catalog_text is not None:
            output_path.write_text(OUTPUT.read_text(encoding="utf-8"), encoding="utf-8")
            output_path.with_name("AgentTools.swift").write_text(AGENT_TOOLS.read_text(encoding="utf-8"),
                                                                  encoding="utf-8")
            output_path.with_name("GatedAgentTools.swift").write_text(
                GATED_AGENT_TOOLS.read_text(encoding="utf-8"), encoding="utf-8")
            catalog_path.write_text(catalog_text, encoding="utf-8")
        result = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "--models", str(models_path),
             "--output", str(output_path), *arguments],
            capture_output=True, text=True, check=False)
        swift = catalog_path.read_text(encoding="utf-8") if catalog_path.exists() else None
    return result.returncode, result.stdout + result.stderr, swift


def check_model_catalog(cases):
    """ModelCatalog.swift is the contract's model catalog for the Mac
    (contract decisions UX-4, UX-5): every login provider's models, the
    efforts each accepts, its minimum tool version, the default model and
    whether the driver passes an effort, each with its evidence."""
    models = load(MODELS)
    committed = MODEL_CATALOG.read_text(encoding="utf-8") if MODEL_CATALOG.exists() else ""
    code, out, swift = run_catalog(models)
    swift = swift or ""
    cases.check("ModelCatalog.swift is generated and equals the committed file",
                code == 0 and swift == committed and swift != "", out)
    cases.check("ModelCatalog.swift says it is generated from models.json",
                "Generated by scripts/generate_swift_contract.py" in swift and "models.json" in swift
                and "Do not edit" in swift)
    for entry in models["providers"]:
        provider = re.sub(r"_(.)", lambda match: match[1].upper(), entry["provider"])
        cases.check(f"ModelCatalog.swift has {entry['provider']}'s entry",
                    f"provider: .{provider}," in swift)
        for model in entry["models"]:
            cases.check(f"ModelCatalog.swift lists {entry['provider']} {model['id']}",
                        f'id: {json.dumps(model["id"])},' in swift)
    cases.check("an evidence level is the kit's Evidence",
                "evidence: .documented" in swift and "evidence: .probeFullEnvironment" in swift)
    cases.check("a model's efforts are listed in the vendor's order",
                'values: ["low", "medium", "high", "xhigh", "max"]' in swift)

    doctored = copy.deepcopy(models)
    doctored["providers"][0]["models"].append(dict(doctored["providers"][0]["models"][0], id="made-up-model"))
    code, out, new_swift = run_catalog(doctored)
    cases.check("a model added to the catalog is generated",
                code == 0 and 'id: "made-up-model",' in (new_swift or ""), out)
    code, out, _ = run_catalog(doctored, "--check", catalog_text=committed)
    cases.check("--check fails when the catalog gained a model",
                code == 1 and "ModelCatalog.swift differs" in out, out)

    doctored = copy.deepcopy(models)
    doctored["providers"][0]["models"][0]["evidence"] = "unverified"
    code, out, _ = run_catalog(doctored)
    cases.check("an evidence level the kit does not have fails",
                code == 1 and "unverified" in out, out)

    check_token_catalog(cases, models, swift)


def token_entry(models, name):
    return next(entry for entry in models["providers"] if entry["provider"] == name)


def check_token_catalog(cases, models, swift):
    """Token providers' model snapshots (FR-070, ADR 0024 item 14): each
    model's vendor, tools, context window and price, generated as
    ModelCatalog.tokenProviders; a provider without wire families refused."""
    cases.check("token providers are generated apart from the login providers",
                "public static let tokenProviders: [TokenProviderModels] = [" in swift
                and "provider: .openrouter," in swift)
    cases.check("a token model's vendor, tools and context window are generated",
                'id: "anthropic/claude-opus-5.5", evidence: .documented' in swift
                and 'vendor: "anthropic", supportsTools: true, contextWindow: 1000000,' in swift)
    cases.check("a price is generated as exact decimals, with its long-prompt tier",
                'cacheRead: Decimal(string: "0.075")!' in swift
                and "longPrompt: CatalogLongPromptPrice(fromPromptTokens: 272001," in swift
                and "cacheWrite: nil" in swift)

    def doctored(change):
        data = copy.deepcopy(models)
        change(data)
        return data

    code, out, _ = run_catalog(doctored(lambda m: token_entry(m, "openrouter")["models"][0].pop("price")))
    cases.check("a token model with no price fails and names it",
                code == 1 and "anthropic/claude-opus-5.5" in out and "price" in out, out)
    code, out, _ = run_catalog(doctored(lambda m: token_entry(m, "openrouter")["models"][0].pop("supports_tools")))
    cases.check("a token model that does not say whether it supports tools fails",
                code == 1 and "supports_tools" in out, out)
    code, out, _ = run_catalog(doctored(
        lambda m: token_entry(m, "openrouter")["models"][0]["price"].update(input="four")))
    cases.check("a price that is not a decimal fails", code == 1 and "four" in out, out)

    with tempfile.TemporaryDirectory() as folder:
        providers = Path(folder) / "providers"
        shutil.copytree(PROVIDERS, providers)
        def no_wire(data):
            for key in ("wire_families", "chat_base_url", "http_outcomes"):
                del data["api"][key], data["sources"]["api." + key]
        edit(providers / "grok_api.json", no_wire)
        code, out, _ = run_catalog(models, "--providers", str(providers))
    cases.check("a token provider whose descriptor names no wire family is refused in the catalog",
                code == 1 and "grok_api" in out and "wire famil" in out, out)


def tool_declarations(path):
    text = path.read_text(encoding="utf-8") if path.exists() else ""
    quoted = r'("(?:[^"\\]|\\.)*")'
    return re.findall(
        rf"^        \.init\(id: {quoted}, method: \.(get|post), path: {quoted}, "
        rf"summary: {quoted}, inputSchema: {quoted}, roles: \[([^\]]*)\]"
        rf"(?:, agentActionsInputSchema: {quoted})?\),$",
        text, re.MULTILINE)


def is_gated(openapi, op):
    return "x-leverage-gated" in openapi["paths"][op["path"]][op["method"].lower()]


def check_agent_tools(cases, registry, openapi):
    plain_rows = tool_declarations(AGENT_TOOLS)
    gated_rows = tool_declarations(GATED_AGENT_TOOLS)
    agent = [op for op in registry["operations"] if op["tag"] == "agent"]
    plain = [op["operation_id"] for op in agent if not is_gated(openapi, op)]
    gated = [op["operation_id"] for op in agent if is_gated(openapi, op)]
    cases.check("AgentTools.swift has all 48 ungated agent operations in registry order "
                "(including add_comment, FR-047, the run transcript operations, FR-201, "
                "and the agent management calls, FR-208 and FR-209)",
                [json.loads(row[0]) for row in plain_rows] == plain
                and len(plain_rows) == 48, f"found {len(plain_rows)} tool declarations")
    cases.check("GatedAgentTools.swift has exactly the agent operations marked x-leverage-gated "
                "(get_project_board, FR-215), and AgentTools.swift none of them",
                [json.loads(row[0]) for row in gated_rows] == gated == ["get_project_board"],
                f"found {[json.loads(row[0]) for row in gated_rows]}")
    rows = plain_rows + gated_rows
    operations = agent
    roles = load(ROLES)["roles"]
    check_switched_schemas(cases, rows)
    rows = [row[:6] for row in rows]
    for raw_id, method, raw_path, raw_summary, raw_schema, role_list in rows:
        tool_id = json.loads(raw_id)
        path = json.loads(raw_path)
        summary = json.loads(raw_summary)
        schema = json.loads(json.loads(raw_schema))
        op = next((op for op in operations if op["operation_id"] == tool_id), None)
        cases.check(f"{tool_id} matches the registry method and path",
                    op and (method.upper(), path) == (op["method"], op["path"]))
        if not op:
            continue
        interface = openapi["paths"][op["path"]][op["method"].lower()]
        cases.check(f"{tool_id} matches the interface summary", summary == interface["summary"])
        cases.check(f"{tool_id} lists the roles allowed by roles.json",
                    role_list == ", ".join("." + role["role"] for role in roles
                                           if tool_id in role["operations"]))
        cases.check(f"{tool_id} has an object schema with every reference resolved",
                    schema["type"] == "object" and '"$ref"' not in json.dumps(schema))
        path_fields = set(re.findall(r"\{(\w+)\}", path))
        body = interface.get("requestBody", {}).get("content", {}).get("application/json", {}).get("schema", {})
        if "$ref" in body:
            body = openapi["components"]["schemas"][body["$ref"].split("/")[-1]]
        expected_fields = path_fields | set(body.get("required", []))
        cases.check(f"{tool_id} requires every path and required body field",
                    expected_fields <= set(schema.get("properties", {}))
                    and expected_fields <= set(schema.get("required", [])))
        parameters = [openapi["components"]["parameters"][p["$ref"].split("/")[-1]] if "$ref" in p else p
                      for p in interface.get("parameters", [])]
        for parameter in parameters:
            if parameter["in"] != "query":
                continue
            name = parameter["name"]
            cases.check(f"{tool_id} carries the {name} query shape and required flag",
                        schema["properties"].get(name) == parameter["schema"]
                        and (name in schema["required"]) == parameter.get("required", False))
        if tool_id == "submit_job_result":
            result = schema.get("properties", {}).get("result", {})
            cases.check("submit_job_result retains its five resolved result alternatives and path id",
                        "id" in schema.get("required", []) and len(result.get("oneOf", [])) == 5
                        and {"outcome", "answer", "basis"} in [
                            set(alternative.get("required", [])) for alternative in result["oneOf"]])


def check_switched_schemas(cases, rows):
    """While the API's agent actions switch is off an agent's tools are what
    they were before it existed; the fields it adds appear only in the
    schema for the switch on (FR-210, FR-211, FR-212)."""
    off = {json.loads(row[0]): json.loads(json.loads(row[4])) for row in rows}
    on = {json.loads(row[0]): json.loads(json.loads(row[6])) for row in rows if row[6]}
    cases.check("only create_task, start_action and submit_job_result change with the switch",
                sorted(on) == ["create_task", "start_action", "submit_job_result"], sorted(on))
    cases.check("no tool schema keeps a switch marker",
                not any("x-leverage-switch" in json.dumps(schema) for schema in [*off.values(), *on.values()]))
    create_off, create_on = off.get("create_task", {}), on.get("create_task", {})
    cases.check("create_task names actions only with the switch on",
                "actions" not in create_off.get("properties", {})
                and "actions" in create_on.get("properties", {})
                and "No outward actions" in create_off.get("description", "")
                and "No outward actions" not in create_on.get("description", ""))
    action_on = create_on.get("properties", {}).get("actions", {}).get("items", {})
    cases.check("an action input has an id and a condition only with the switch on",
                {"id", "condition"} <= set(action_on.get("properties", {}))
                and '"condition"' not in json.dumps(off.get("submit_job_result", {}))
                and '"condition"' in json.dumps(on.get("submit_job_result", {})))
    cases.check("start_action takes evidence only with the switch on",
                "evidence" not in off.get("start_action", {}).get("properties", {})
                and "evidence" in on.get("start_action", {}).get("properties", {}))


def check_role_facts(cases):
    """AgentTools.swift gives each seat role the roles it acts as and whether
    it gets a role file, from roles.json (contract decisions GA-1, GA-2)."""
    tools_text = AGENT_TOOLS.read_text(encoding="utf-8") if AGENT_TOOLS.exists() else ""
    roles = load(ROLES)["roles"]
    for property_name, value in (
        ("actsAs: [SeatRole]", lambda role: "[" + ", ".join("." + name for name in role["acts_as"]) + "]"),
        ("hasRoleFile: Bool", lambda role: "true" if role["role_file"] else "false"),
    ):
        match = re.search(rf"^    public var {re.escape(property_name)} \{{\n(.*?)^    \}}",
                          tools_text, re.MULTILINE | re.DOTALL)
        body = match[1] if match else ""
        entries = dict(re.findall(r"^        case \.(\w+): return (.*)$", body, re.MULTILINE))
        cases.check(f"SeatRole.{property_name} has one case per role of roles.json",
                    len(entries) == len(roles) and len(roles) > 0, body)
        for role in roles:
            cases.check(f"SeatRole.{property_name} matches roles.json for {role['role']}",
                        entries.get(role["role"]) == value(role) if "acts_as" in role and "role_file" in role
                        else False, entries.get(role["role"], "missing"))
    # GA-7: the rules a General seat's job material carries, as the runner's
    # job prompts and the eval's General mode read them.
    match = re.search(r"^    public var jobRules: \[String\] \{\n(.*?)^    \}", tools_text, re.MULTILINE | re.DOTALL)
    body = match[1] if match else ""
    entries = dict(re.findall(r"^        case \.(\w+): return (\[.*\])$", body, re.MULTILINE))
    cases.check("SeatRole.jobRules has one case per role of roles.json",
                len(entries) == len(roles) and len(roles) > 0, body)
    for role in roles:
        try:
            actual = json.loads(entries.get(role["role"], "null"))
        except json.JSONDecodeError:
            actual = None
        cases.check(f"SeatRole.jobRules matches roles.json for {role['role']}",
                    "job_rules" in role and actual == role["job_rules"], entries.get(role["role"], "missing"))
    cases.check("SeatRole.jobRules is not empty for a role with no role file",
                all(role.get("job_rules") for role in roles if role.get("role_file") is False)
                and any(role.get("role_file") is False for role in roles))


def check_readers(cases, swift, readers):
    for property_name, values in (
        ("testedToolVersions", lambda reader: reader["tested_tool_versions"]),
        ("figureLabels", lambda reader: [figure["label"] for figure in reader["figures"]]),
    ):
        property_match = re.search(
            rf"^    public var {property_name}: \[String\] \{{\n(.*?)^    \}}",
            swift, re.MULTILINE | re.DOTALL)
        body = property_match[1] if property_match else ""
        entries = re.findall(r"^        case \.(\w+): return (\[.*\])$", body, re.MULTILINE)
        actual = {name: json.loads(array) for name, array in entries}
        cases.check(f"{property_name} has exactly one case for each of the nine readers",
                    len(entries) == len(actual) == len(readers) == 9)
        for reader in readers:
            provider = reader["provider"]
            name = re.sub(r"_(.)", lambda match: match[1].upper(), provider)
            cases.check(f"{property_name} matches readers.json for {provider}",
                        actual.get(name) == values(reader))


def run_descriptors(change=None, *arguments):
    """Run the generator on copies of the provider and harness descriptors and
    their schemas, after `change(providers, harnesses, schemas)` edits the
    copies' folders; return (code, output, Contract.swift, providers.json)."""
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        providers, harnesses, schemas = root / "providers", root / "harnesses", root / "meta"
        shutil.copytree(PROVIDERS, providers)
        shutil.copytree(HARNESSES, harnesses)
        schemas.mkdir()
        for name in ("providers.schema.json", "harnesses.schema.json"):
            shutil.copy(SCHEMAS / name, schemas / name)
        if change:
            change(providers, harnesses, schemas)
        output = root / "out" / "Contract.swift"
        output.parent.mkdir()
        for name in ("Contract.swift", "AgentTools.swift", "GatedAgentTools.swift", "ModelCatalog.swift"):
            shutil.copy(OUTPUT.with_name(name), output.with_name(name))
        shutil.copy(STAND_INS, output.with_name("providers.json"))
        result = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "--providers", str(providers), "--harnesses", str(harnesses),
             "--schemas", str(schemas), "--output", str(output), *arguments],
            capture_output=True, text=True, check=False)
        swift = output.read_text(encoding="utf-8")
        stand_ins = output.with_name("providers.json").read_text(encoding="utf-8")
    return result.returncode, result.stdout + result.stderr, swift, stand_ins


def edit(path, change):
    """Rewrite one JSON file through `change(data)`."""
    data = json.loads(path.read_text(encoding="utf-8"))
    change(data)
    path.write_text(json.dumps(data), encoding="utf-8")


def check_descriptors(cases):
    """The provider and harness descriptors (ADR 0022, PRD FR-059, FR-078):
    generated as Provider.descriptor and Harness.descriptor and as the
    stand-ins' JSON copy, and refused when they break the contract."""
    committed = OUTPUT.read_text(encoding="utf-8")
    code, out, swift, stand_ins = run_descriptors()
    cases.check("the descriptors generate the committed Contract.swift and providers.json",
                code == 0 and swift == committed and stand_ins == STAND_INS.read_text(encoding="utf-8"), out)
    cases.check("Contract.swift has the closed Harness enum and both descriptor switches",
                "public enum Harness: String" in swift and "case claudeCode = \"claude_code\"" in swift
                and "public var descriptor: ProviderDescriptor {" in swift
                and "public var descriptor: HarnessDescriptor {" in swift)
    cases.check("Antigravity cannot review, from its harness file",
                re.search(r"harness: \.agy,(?:\n.*?){5}canReview: false", swift) is not None)
    for path in sorted(HARNESSES.glob("*.json")):
        descriptor = load(path)
        isolation = str(descriptor["can_disable_file_and_shell_tools"]).lower()
        block = re.search(r"harness: \." + re.sub(r"_([a-z])", lambda m: m[1].upper(), descriptor["harness"])
                          + r",.*?canDisableFileAndShellTools: (true|false),", swift, re.S)
        cases.check(f"{descriptor['harness']} carries its tools-off support into Swift",
                    block is not None and block.group(1) == isolation)

        image = str(descriptor["has_image_tool"]).lower()
        block = re.search(r"harness: \." + re.sub(r"_([a-z])", lambda m: m[1].upper(), descriptor["harness"])
                          + r",.*?hasImageTool: (true|false),", swift, re.S)
        cases.check(f"{descriptor['harness']} carries its image tool into Swift",
                    block is not None and block.group(1) == image)

    def no_image_tool_field(providers, harnesses, schemas):
        edit(harnesses / "codex.json", lambda d: d.pop("has_image_tool"))
    missing_code, missing_output, _, _ = run_descriptors(no_image_tool_field)
    cases.check("an omitted image-tool fact fails before Swift is generated",
                missing_code == 1 and "has_image_tool" in missing_output, missing_output)

    # FR-221, ADR 0046 item 3: the two subagent facts reach Swift with their
    # evidence and tool version, and a way to turn subagents off names the
    # version it was read on.
    usage_cases = {"true": "yes", "false": "no", "unknown": "unknown"}
    off_cases = {"none": "noneKnown", "build_agent_deny_rule": "buildAgentDenyRule"}
    for path in sorted(HARNESSES.glob("*.json")):
        descriptor = load(path)
        usage, off = descriptor["subagent_usage_read"], descriptor["subagent_off"]
        block = re.search(r"harness: \." + re.sub(r"_([a-z])", lambda m: m[1].upper(), descriptor["harness"])
                          + r",.*?subagents: SubagentFacts\(usageRead: Evidenced\(\.(\w+), \.(\w+)\), "
                          + r"usageReadVersion: ([^,]+), off: Evidenced\(\.(\w+), \.(\w+)\), offVersion: ([^)]+)\)",
                          swift, re.S)
        version = (lambda value: "nil" if value is None else f'"{value}"')
        cases.check(f"{descriptor['harness']} carries its subagent facts into Swift",
                    block is not None and block.group(1) == usage_cases[usage["value"]]
                    and block.group(3) == version(usage["tool_version"])
                    and block.group(4) == off_cases[off["way"]] and block.group(6) == version(off["tool_version"]))

    def way_without_version(providers, harnesses, schemas):
        def change(descriptor):
            descriptor["subagent_off"] = {"way": "build_agent_deny_rule", "tool_version": None}
        edit(harnesses / "codex.json", change)
    way_code, way_output, _, _ = run_descriptors(way_without_version)
    cases.check("a way to turn subagents off without its tool version fails before Swift is generated",
                way_code == 1 and "subagent_off" in way_output, way_output)

    for path in sorted(HARNESSES.glob("*.json")):
        descriptor = load(path)
        best_effort = str(descriptor["best_effort_isolation"]).lower()
        block = re.search(r"harness: \." + re.sub(r"_([a-z])", lambda m: m[1].upper(), descriptor["harness"])
                          + r",.*?allowsBestEffortIsolation: (true|false),", swift, re.S)
        cases.check(f"{descriptor['harness']} carries the owner's best-effort isolation into Swift",
                    block is not None and block.group(1) == best_effort)

    def no_best_effort_field(providers, harnesses, schemas):
        edit(harnesses / "grok.json", lambda d: d.pop("best_effort_isolation"))
    missing_code, missing_output, _, _ = run_descriptors(no_best_effort_field)
    cases.check("an omitted best-effort isolation fact fails before Swift is generated",
                missing_code == 1 and "best_effort_isolation" in missing_output, missing_output)

    def no_tools_off_field(providers, harnesses, schemas):
        edit(harnesses / "codex.json", lambda d: d.pop("can_disable_file_and_shell_tools"))
    missing_code, missing_output, _, _ = run_descriptors(no_tools_off_field)
    cases.check("an omitted tools-off declaration fails before Swift is generated",
                missing_code == 1 and "can_disable_file_and_shell_tools" in missing_output, missing_output)
    copy_json = json.loads(stand_ins)
    cases.check("the stand-ins' copy names each token's validity endpoint and each tool's provider",
                copy_json["providers"]["openrouter"]["endpoint"] == "/api/v1/key"
                and copy_json["tools"]["agy"]["provider"] == "gemini"
                and copy_json["tools"]["claude"]["account_variable"] == "CLAUDE_CONFIG_DIR")

    def flip_review(providers, harnesses, schemas):
        edit(harnesses / "grok.json", lambda data: data.update(can_review=False))
    code, out, _, _ = run_descriptors(flip_review, "--check")
    cases.check("--check fails when a harness fact changed", code == 1 and "Contract.swift differs" in out, out)

    def bump(providers, harnesses, schemas):
        edit(providers / "claude.json", lambda data: data.update(schema_version=2))
    code, out, _, _ = run_descriptors(bump)
    cases.check("an unknown schema_version fails", code == 1 and "schema_version 2" in out, out)

    def drop(providers, harnesses, schemas):
        (providers / "openrouter.json").unlink()
    code, out, _, _ = run_descriptors(drop)
    cases.check("a registry provider with no file fails and names it", code == 1 and "openrouter" in out, out)

    def extra(providers, harnesses, schemas):
        shutil.copy(providers / "openrouter.json", providers / "made_up.json")
        edit(providers / "made_up.json", lambda data: data.update(provider="made_up"))
    code, out, _, _ = run_descriptors(extra)
    cases.check("a provider file the registry does not list fails and names it", code == 1 and "made_up" in out, out)

    def unknown_login(providers, harnesses, schemas):
        edit(harnesses / "codex.json", lambda data: data["accepts"].update(logins=["codex", "openrouter"]))
    code, out, _, _ = run_descriptors(unknown_login)
    cases.check("a harness that accepts no registry login fails and names it",
                code == 1 and "openrouter" in out and "login" in out, out)

    for address, why in (("https://example.com/v1", "a host off the allow-list"),
                         ("https://127.0.0.1/v1", "a loopback address"),
                         ("https://localhost/v1", "the loopback name"),
                         ("https://openrouter.ai:8443/api/v1", "a port"),
                         ("http://openrouter.ai/api/v1", "plain http")):
        def move(providers, harnesses, schemas, address=address):
            edit(providers / "openrouter.json", lambda data: data["api"].update(base_url=address))
        code, out, _, _ = run_descriptors(move)
        cases.check(f"a base address with {why} fails", code == 1 and "base_url" in out, out)

    def allow_loopback(providers, harnesses, schemas):
        edit(schemas / "providers.schema.json",
             lambda data: data["$defs"]["allowed_host"]["enum"].append("localhost"))
    code, out, _, _ = run_descriptors(allow_loopback)
    cases.check("a loopback host on the allow-list fails", code == 1 and "loopback" in out, out)

    def unsourced(providers, harnesses, schemas):
        edit(providers / "grok_api.json", lambda data: data["sources"].pop("api.reader"))
    code, out, _, _ = run_descriptors(unsourced)
    cases.check("a fact with no source fails and names it", code == 1 and "api.reader" in out, out)

    sha = "0123456789abcdef0123456789abcdef01234567"
    for source, why in (("mac/Sources/LeverageKit/ProviderCatalog.swift:12", "a bare path:line"),
                        ("mac/Sources/LeverageKit/ProviderCatalog.swift", "a bare path"),
                        (f"https://github.com/yuric/leverage/blob/{sha[:7]}/mac/Sources/LeverageKit/ProviderCatalog.swift#L12",
                         "a short commit"),
                        ("https://github.com/yuric/leverage/blob/main/mac/Sources/LeverageKit/ProviderCatalog.swift#L12",
                         "a branch"),
                        (f"https://github.com/yuric/leverage/blob/{sha}/mac/Sources/LeverageKit/ProviderCatalog.swift",
                         "no lines"),
                        (f"https://github.com/yuric/leverage/blob/{sha}/mac/Sources/LeverageKit/ProviderCatalog.swift#L9-L3",
                         "lines in reverse")):
        def unpinned(providers, harnesses, schemas, source=source):
            edit(harnesses / "codex.json", lambda data: data["sources"]["tool.name"].update(source=source))
        code, out, _, _ = run_descriptors(unpinned)
        cases.check(f"a source with {why} fails, names the fact and says how to pin it",
                    code == 1 and "codex.json tool.name" in out and "<40-character commit>" in out, out)
    for source, why in ((f"https://github.com/yuric/leverage/blob/{sha}/mac/Sources/LeverageKit/ProviderCatalog.swift#L12",
                         "a permalink to one line"),
                        (f"https://github.com/yuric/leverage/blob/{sha}/docs/PRD.md?plain=1#L12-L14",
                         "a permalink to Markdown lines"),
                        ("https://developers.openai.com/codex/cli", "an external page")):
        def pinned(providers, harnesses, schemas, source=source):
            edit(harnesses / "codex.json", lambda data: data["sources"]["tool.name"].update(source=source))
        code, out, _, _ = run_descriptors(pinned)
        cases.check(f"a source that is {why} passes", code == 0, out)

    cases.check("grok's harness has its extra search folder and the others have none",
                re.search(r'harness: \.grok,(?:\n.*?)*?extraSearchFolders: Evidenced\(\[".grok/bin"\]', swift)
                is not None
                and re.search(r"harness: \.codex,(?:\n.*?)*?extraSearchFolders: Evidenced\(\[\]", swift) is not None)
    for folder, why in (("/opt/grok/bin", "an absolute path"), ("../grok/bin", "a path above home"),
                        (".grok/../../bin", "a .. part"), ("./bin", "a . part"), ("", "an empty path")):
        def outside(providers, harnesses, schemas, folder=folder):
            edit(harnesses / "grok.json", lambda data: data["tool"].update(extra_search_folders=[folder]))
        code, out, _, _ = run_descriptors(outside)
        cases.check(f"an extra search folder with {why} fails",
                    code == 1 and "extra_search_folders" in out and "inside the home folder" in out, out)

    def other_evidence(providers, harnesses, schemas):
        edit(schemas / "harnesses.schema.json", lambda data: data["$defs"]["evidence"]["enum"].pop())
    code, out, _, _ = run_descriptors(other_evidence)
    cases.check("evidence levels other than the kit's Evidence fail", code == 1 and "evidence levels" in out, out)

    cases.check(
        "agy generates direct sign-in arguments with an ACP fallback",
        'acpAuthMethods: ["oauth-personal", "oauth-business"]' in swift
        and re.search(
            r'harness: \.agy,(?:\n.*?)*?signIn: Evidenced\(SignIn\(arguments: \["login", "--no-browser"\], '
            r'opensBrowserItself: \.no, readsFromTerminal: \.yes, urlHosts: \["accounts.google.com"\], '
            r'acpAuthMethods: \["oauth-personal", "oauth-business"\], acpFallbackArguments: \["acp"\]\), \.probe\)',
            swift,
        ) is not None,
    )

    def empty_acp_args(providers, harnesses, schemas):
        edit(harnesses / "agy.json", lambda d: d["tool"]["sign_in"].update(arguments=[]))
    code, out, _, _ = run_descriptors(empty_acp_args)
    cases.check("acp_auth_methods without non-empty arguments fails",
                code == 1 and "acp_auth_methods" in out and "arguments" in out, out)

    def missing_acp_fallback(providers, harnesses, schemas):
        edit(harnesses / "agy.json", lambda d: d["tool"]["sign_in"].pop("acp_fallback_arguments"))
    code, out, _, _ = run_descriptors(missing_acp_fallback)
    cases.check("direct sign-in with ACP methods requires fallback arguments",
                code == 1 and "invalid ACP fallback" in out, out)

    check_token_descriptors(cases, swift)


def made_up_token_harness(harnesses, name="made_up_cli", families=("openai_chat",), key="MADE_UP_KEY"):
    """A copy of grok.json as a command-line harness that runs tokens of
    `families` with `key` in its environment, and accepts no login. It takes
    opencode's place, so that it is the one harness a token could run on."""
    (harnesses / "opencode.json").unlink(missing_ok=True)

    def change(data):
        data["harness"] = name
        data["accepts"] = {"logins": [], "api_token_wire_families": list(families)}
        data["tool"]["key_variable"] = key
        data["key_hidden_from_commands"] = False
        unverified = {"source": "https://example.com/made-up", "evidence": "unverified"}
        data["sources"]["tool.key_variable"] = unverified
        data["sources"]["key_hidden_from_commands"] = unverified
    shutil.copy(harnesses / "grok.json", harnesses / f"{name}.json")
    edit(harnesses / f"{name}.json", change)


def check_token_descriptors(cases, swift):
    """A token provider's chat endpoint and HTTP outcome rules, and a harness
    that runs tokens (ADR 0024 items 5, 9, 10 to 13; FR-067, FR-069)."""
    cases.check("a token provider's wire families and chat base address are generated",
                'wireFamilies: Evidenced([.openaiChat], .documented)' in swift
                and 'chatBaseURL: Evidenced(URL(string: "https://openrouter.ai/api/v1")!, .documented)' in swift)
    cases.check("a token provider's HTTP outcome rules are generated with their reply files",
                'HTTPOutcomeRule(status: 402, errorCodes: ["402"], header: nil, outcome: .limit(.spend), '
                'replyFile: "opencode/openrouter/run-limit-spend.json", basis: .invented)' in swift
                and 'HTTPOutcomeRule(status: 401, errorCodes: [], header: nil, outcome: .signedOut, '
                'replyFile: "opencode/openrouter/run-signed-out.json", basis: .invented)' in swift)
    cases.check("only opencode, which runs tokens, records its key variable and whether its commands can read it",
                swift.count("keyHiddenFromCommands: Evidenced(") == 1
                and "keyHiddenFromCommands: Evidenced(false, .unverified)," in swift
                and 'keyVariable: Evidenced("LEVERAGE_OPENCODE_API_KEY", .unverified)' in swift)

    code, out, made, _ = run_descriptors(lambda providers, harnesses, schemas: made_up_token_harness(harnesses))
    cases.check("a made-up harness that runs openai_chat generates its key variable and its key fact",
                code == 0 and 'keyVariable: Evidenced("MADE_UP_KEY", .unverified)' in made
                and "keyHiddenFromCommands: Evidenced(false, .unverified)" in made
                and "acceptedTokenWireFamilies: [.openaiChat]" in made, out)

    def two(providers, harnesses, schemas):
        made_up_token_harness(harnesses)
        made_up_token_harness(harnesses, name="other_cli", key="OTHER_KEY")
    code, out, _, _ = run_descriptors(two)
    cases.check("a token provider that two harnesses would accept fails and names both",
                code == 1 and "made_up_cli" in out and "other_cli" in out and "would accept" in out, out)

    def keyless(providers, harnesses, schemas):
        made_up_token_harness(harnesses)
        def drop(data):
            del data["tool"]["key_variable"], data["key_hidden_from_commands"]
            del data["sources"]["tool.key_variable"], data["sources"]["key_hidden_from_commands"]
        edit(harnesses / "made_up_cli.json", drop)
    code, out, _, _ = run_descriptors(keyless)
    cases.check("a command-line harness that runs tokens with no key variable fails",
                code == 1 and "tool.key_variable" in out, out)

    def stray_key(providers, harnesses, schemas):
        made_up_token_harness(harnesses, families=())
    code, out, _, _ = run_descriptors(stray_key)
    cases.check("a key variable on a harness that runs no token fails",
                code == 1 and "key_variable" in out and "wire family" in out, out)

    def unhidden(providers, harnesses, schemas):
        made_up_token_harness(harnesses)
        def drop(data):
            del data["key_hidden_from_commands"], data["sources"]["key_hidden_from_commands"]
        edit(harnesses / "made_up_cli.json", drop)
    code, out, _, _ = run_descriptors(unhidden)
    cases.check("a harness that runs tokens without key_hidden_from_commands fails",
                code == 1 and "key_hidden_from_commands" in out, out)

    def no_chat(providers, harnesses, schemas):
        def drop(data):
            del data["api"]["chat_base_url"], data["sources"]["api.chat_base_url"]
        edit(providers / "openrouter.json", drop)
    code, out, _, _ = run_descriptors(no_chat)
    cases.check("wire families with no chat base address fail", code == 1 and "chat_base_url" in out, out)

    for address, why in (("https://example.com/v1", "a host off the allow-list"),
                         ("https://127.0.0.1/v1", "a loopback address")):
        def move(providers, harnesses, schemas, address=address):
            edit(providers / "openrouter.json", lambda data: data["api"].update(chat_base_url=address))
        code, out, _, _ = run_descriptors(move)
        cases.check(f"a chat base address with {why} fails", code == 1 and "chat_base_url" in out, out)

    def rule(change):
        def doctor(providers, harnesses, schemas):
            edit(providers / "openrouter.json", lambda data: change(data["api"]["http_outcomes"]))
        return run_descriptors(doctor)

    code, out, _, _ = rule(lambda rules: rules.append({"status": 403, "outcome": "signed_out",
                                                       "reply": "opencode/openrouter/run-forbidden.json",
                                                       "basis": "invented"}))
    cases.check("a 403 rule that names no error code fails (FR-067)", code == 1 and "403" in out, out)
    code, out, _, _ = rule(lambda rules: rules[1].pop("error_code"))
    cases.check("a limit rule that names no error code or header fails",
                code == 1 and "limit" in out and "error code or a header" in out, out)
    code, out, _, _ = rule(lambda rules: rules[1].pop("window"))
    cases.check("a limit rule with no window fails", code == 1 and "window" in out, out)
    code, out, _, _ = rule(lambda rules: rules[0].update(header="retry-after"))
    cases.check("a rule header the provider does not allow fails",
                code == 1 and "retry-after" in out and "response_headers" in out, out)
    code, out, _, _ = rule(lambda rules: rules[0].update(error_code=["x" * 65]))
    cases.check("an error code over 64 bytes fails", code == 1 and "64 bytes" in out, out)
    code, out, _, _ = rule(lambda rules: rules[0].update(reply="opencode/openrouter/run-missing.json"))
    cases.check("a rule whose reply file is missing fails and names it",
                code == 1 and "run-missing.json" in out, out)
    code, out, _, _ = rule(lambda rules: rules[0].update(outcome="rate_limited"))
    cases.check("a rule whose reply file shows another outcome fails",
                code == 1 and "run-signed-out.json" in out and "does not show" in out, out)
    code, out, _, _ = rule(lambda rules: rules[0].update(reply="opencode/openai_api/run-signed-out.json"))
    cases.check("a rule whose reply file is another provider's fails",
                code == 1 and "does not show" in out, out)


class Cases:
    def __init__(self):
        self.failures = []
        self.count = 0

    def check(self, name, condition, detail=""):
        self.count += 1
        if condition:
            if VERBOSE:
                print(f"ok   {name}")
        else:
            self.failures.append(name)
            print(f"FAIL {name}\n{detail}")


def main():
    cases = Cases()
    registry = load(REGISTRY)
    openapi = load(OPENAPI)

    # The committed file is a fresh run of the generator on the real files.
    result = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), "--check"],
        capture_output=True, text=True, check=False)
    cases.check("the committed Contract.swift equals a fresh run",
                result.returncode == 0, result.stdout + result.stderr)

    code, out, swift = run(registry, openapi)
    cases.check("generates from the real files", code == 0 and swift is not None, out)
    swift = swift or ""
    committed = OUTPUT.read_text(encoding="utf-8") if OUTPUT.exists() else ""
    cases.check("a run into another folder writes the committed text",
                swift == committed, "the outputs differ")

    check_agent_tools(cases, registry, openapi)
    check_role_facts(cases)
    check_model_catalog(cases)
    check_descriptors(cases)
    readers = load(READERS)
    check_readers(cases, swift, readers["readers"])

    doctored_readers = copy.deepcopy(readers)
    codex = next(reader for reader in doctored_readers["readers"] if reader["provider"] == "codex")
    codex["capture"]["usage"] = "recorded"
    codex["tested_tool_versions"] = ["9.8.7", "9.8.8"]
    codex["figures"][0]["label"] = '5-hour "window"'
    code, out, new_swift = run(registry, openapi, readers=doctored_readers)
    cases.check("generates from changed reader metadata", code == 0 and new_swift is not None, out)
    check_readers(cases, new_swift or "", doctored_readers["readers"])
    code, out, _ = run(registry, openapi, "--check", output_text=committed, readers=doctored_readers)
    cases.check("--check fails when reader metadata changed", code == 1 and "Contract.swift differs" in out, out)

    doctored_readers["readers"].pop()
    code, out, _ = run(registry, openapi, readers=doctored_readers)
    cases.check("a missing provider reader fails", code == 1 and "one reader per provider" in out, out)

    cases.check("important event types are exposed as a typed list in registry order",
                "importantEventTypes: [EventType] = [" + ", ".join(
                    "." + re.sub(r"[._](.)", lambda match: match[1].upper(), event)
                    for event in registry["lists"]["important_event_types"]) + "]" in swift)

    code2, _, swift2 = run(registry, openapi)
    cases.check("two runs write the same text", code2 == 0 and swift == swift2)

    cases.check("says it is generated and from what",
                "Generated by scripts/generate_swift_contract.py" in swift
                and "Do not edit" in swift, swift[:400])

    # Naming: snake case and dotted values become lower camel case, with the
    # value kept as the raw value where the two differ.
    for line in [
        "public enum TaskState: String, Codable, CaseIterable, Sendable {",
        "    case ideas\n",
        '    case inReview = "in_review"',
        '    case taskClaimed = "task.claimed"',
        '    case claimNextTask = "claim_next_task"',
        '    case notEligible = "not_eligible"',
        '    case claudeApi = "claude_api"',
        "public enum CommandName: String, Codable, CaseIterable, Sendable {",
        "public enum ContractOperation: String, CaseIterable, Sendable {",
        'case .claimNextTask: return (.post, "/v1/tasks/claim-next", .builder, .agent)',
        'case .issueLandingPrompt: return (.post, "/v1/owner/seats/{id}/landing-prompt", .owner, .owner)',
        'case .getJoin: return (.get, "/v1/join", .any, .agent)',
        '    case issueLandingPrompt = "issue_landing_prompt"',
        "public enum TransportErrorCode: String, Codable, CaseIterable, Sendable {",
        '    case keyReused = "key_reused"',
        "public enum HelperCheck: String, Codable, CaseIterable, Sendable {",
        '    case waitingForSignIn = "waiting_for_sign_in"',
    ]:
        cases.check(f"writes {line.strip()!r}", line in swift)

    cases.check("a provider knows its kind and group",
                "case .claudeApi: return (.apiToken, .anthropic)" in swift)
    cases.check("a release reason says whether a seat may choose it",
                "case .seatRemoved: return false" in swift
                and "case .stopping: return true" in swift)
    cases.check("a hold reason says whether it puts a task in Blocked",
                "public var isInBlocked: Bool" in swift
                and "case .roundsExceeded: return true" in swift
                and "case .seatPaused: return false" in swift)
    cases.check("the null of a nullable enum is not a case",
                "case null" not in swift and "case `null`" not in swift)

    # A value added to the registry changes the output, and --check fails.
    doctored = copy.deepcopy(registry)
    doctored["lists"]["task_states"].append("parked_for_later")
    code, out, new_swift = run(doctored, openapi)
    cases.check("a new list value is generated",
                code == 0 and '    case parkedForLater = "parked_for_later"' in (new_swift or ""), out)
    code, out, _ = run(doctored, openapi, "--check", output_text=committed)
    cases.check("--check fails when the registry gained a value",
                code == 1 and "Contract.swift" in out and "generate_swift_contract.py" in out, out)

    code, out, _ = run(registry, openapi, "--check")
    cases.check("--check fails when the file is missing", code == 1 and "missing" in out, out)

    code, out, _ = run(registry, openapi, "--check", output_text=committed + "// edited\n")
    cases.check("--check fails on a hand edit", code == 1, out)

    # A Swift keyword is escaped.
    doctored = copy.deepcopy(registry)
    doctored["lists"]["priorities"].append("default")
    code, out, new_swift = run(doctored, openapi)
    cases.check("a Swift keyword is escaped",
                code == 0 and "    case `default`\n" in (new_swift or ""), out)

    # Failures that must be loud.
    doctored = copy.deepcopy(registry)
    doctored["lists"]["parking_spots"] = ["a", "b"]
    code, out, _ = run(doctored, openapi)
    cases.check("a list with no Swift name fails and names it",
                code == 1 and "parking_spots" in out, out)

    doctored = copy.deepcopy(registry)
    doctored["mystery_table"] = []
    code, out, _ = run(doctored, openapi)
    cases.check("an unknown registry key fails and names it",
                code == 1 and "mystery_table" in out, out)

    doctored = copy.deepcopy(registry)
    doctored["lists"]["priorities"] += ["very_high", "very.high"]
    code, out, _ = run(doctored, openapi)
    cases.check("two values with one Swift name fail",
                code == 1 and "veryHigh" in out, out)

    doctored = copy.deepcopy(registry)
    doctored["operations"][0] = dict(doctored["operations"][0], method="DELETE")
    code, out, _ = run(doctored, openapi)
    cases.check("a method other than GET or POST fails",
                code == 1 and "DELETE" in out, out)

    doctored = copy.deepcopy(openapi)
    del doctored["components"]["schemas"]["HelperCheckProgress"]["properties"]["state"]
    code, out, _ = run(registry, doctored)
    cases.check("a missing interface enum fails and names it",
                code == 1 and "HelperCheckProgress" in out, out)

    doctored = copy.deepcopy(registry)
    doctored["lists"]["task_states"].append("Not Snake")
    code, out, _ = run(doctored, openapi)
    cases.check("a value that is not snake case fails", code == 1 and "Not Snake" in out, out)

    # The Rule checks milestone's additions (milestone 4 plan section 2.2):
    # the hooks and their moment names, a list that names providers, and the
    # closed values of the new shapes.
    for line in [
        "public enum RuleHook: String, Codable, CaseIterable, Sendable {",
        '    case taskBeforeReady = "task.before_ready"',
        '    case costReported = "cost.reported"',
        '        case .taskBeforeReady: return "when a task is ready to start"',
        '        case .taskBeforeDone: return "when the review has passed"',
        '        case .costReported: return "when spending is reported"',
        "    public var isCustomAllowed: Bool {",
        "        case .taskBeforeClaim: return true",
        "        case .reviewAssign: return false",
        "public enum ContractLists {",
        "    public static let orchestratorTestedProviders: [Provider] = [",
        "public enum CheckVerdict: String, Codable, CaseIterable, Sendable {",
        '    case notApplicable = "not_applicable"',
        "public enum DraftState: String, Codable, CaseIterable, Sendable {",
        '    case notWritten = "not_written"',
        "public enum JobKind: String, Codable, CaseIterable, Sendable {",
        '    case contractDraft = "contract_draft"',
        "public enum QuotedLabel: String, Codable, CaseIterable, Sendable {",
        '    case handoffNote = "handoff_note"',
        "public enum RuleEffect: String, Codable, CaseIterable, Sendable {",
        '    case passedToOwner = "passed_to_owner"',
        "public enum AnalyticsPeriod: String, Codable, CaseIterable, Sendable {",
        '    case last7Days = "last_7_days"',
        "public enum AnalyticsFigure: String, Codable, CaseIterable, Sendable {",
        '    case doneAtFirstReview = "done_at_first_review"',
        '    case installShippedRules = "install_shipped_rules"',
    ]:
        cases.check(f"writes {line.strip()!r}", line in swift, line)
    cases.check("a list of providers is no enum", "enum OrchestratorTestedProvider" not in swift)
    general_tested = "[" + ", ".join("." + name for name in registry["lists"]["general_tested_providers"]) + "]"
    cases.check("the providers tested as a General seat are written, as a list (GA-11)",
                f"generalTestedProviders: [Provider] = {general_tested}" in swift
                and "enum GeneralTestedProvider" not in swift)
    cases.check("the landing prompt is no longer a read", "getLandingPrompt" not in swift)

    doctored = copy.deepcopy(registry)
    doctored["lists"]["general_tested_providers"] = ["claude_api"]
    code, out, _ = run(doctored, openapi)
    cases.check("a General-tested provider that is not a login fails and names it",
                code == 1 and "claude_api" in out and "login" in out, out)

    # The list's committed values are the managing agent's eval results, so
    # what an empty list gives is asked of a doctored registry, not of the
    # committed one.
    doctored = copy.deepcopy(registry)
    doctored["lists"]["general_tested_providers"] = []
    code, out, new_swift = run(doctored, openapi)
    cases.check("an empty General-tested list is written as an empty list",
                code == 0 and "generalTestedProviders: [Provider] = []" in (new_swift or ""), out)

    doctored = copy.deepcopy(registry)
    doctored["lists"]["orchestrator_tested_providers"] = []
    code, out, new_swift = run(doctored, openapi)
    cases.check("a list that names no provider is written as an empty list",
                code == 0 and "orchestratorTestedProviders: [Provider] = []" in (new_swift or "")
                and "enum OrchestratorTestedProvider" not in (new_swift or ""), out)

    doctored = copy.deepcopy(registry)
    doctored["lists"]["orchestrator_tested_providers"] = ["claude", "gemini"]
    code, out, new_swift = run(doctored, openapi)
    cases.check("a list of providers is written as providers, in its order",
                code == 0 and "orchestratorTestedProviders: [Provider] = [.claude, .gemini]" in (new_swift or ""), out)

    doctored = copy.deepcopy(registry)
    doctored["lists"]["orchestrator_tested_providers"] = ["claude", "no_such_provider"]
    code, out, _ = run(doctored, openapi)
    cases.check("a provider the registry does not know fails and names it",
                code == 1 and "no_such_provider" in out, out)

    doctored = copy.deepcopy(registry)
    doctored["lists"]["orchestrator_tested_providers"] = ["claude_api"]
    code, out, _ = run(doctored, openapi)
    cases.check("a provider that is not a login fails and names it",
                code == 1 and "claude_api" in out and "login" in out, out)

    doctored = copy.deepcopy(registry)
    doctored["lists"]["orchestrator_tested_providers"] = ["claude", "claude"]
    code, out, _ = run(doctored, openapi)
    cases.check("a provider listed twice fails", code == 1 and "twice" in out, out)

    hooks = load(HOOKS)
    doctored_hooks = copy.deepcopy(hooks)
    doctored_hooks["hooks"][0]["moment_name"] = "when a task is about to start"
    code, out, new_swift = run(registry, openapi, hooks=doctored_hooks)
    cases.check("a changed moment name is written",
                code == 0 and 'case .taskBeforeReady: return "when a task is about to start"' in (new_swift or ""), out)
    code, out, _ = run(registry, openapi, "--check", output_text=committed, hooks=doctored_hooks)
    cases.check("--check fails when a moment name changed", code == 1, out)

    doctored_hooks = copy.deepcopy(hooks)
    del doctored_hooks["hooks"][1]["moment_name"]
    code, out, _ = run(registry, openapi, hooks=doctored_hooks)
    cases.check("a hook with no moment name fails and names it",
                code == 1 and "task.before_claim" in out and "moment_name" in out, out)

    doctored_hooks = copy.deepcopy(hooks)
    doctored_hooks["hooks"] = doctored_hooks["hooks"][1:]
    code, out, _ = run(registry, openapi, hooks=doctored_hooks)
    cases.check("a registry hook that hooks.json lacks fails and names it",
                code == 1 and "task.before_ready" in out, out)

    doctored_hooks = copy.deepcopy(hooks)
    doctored_hooks["hooks"].append(dict(doctored_hooks["hooks"][0], hook="task.after_done"))
    code, out, _ = run(registry, openapi, hooks=doctored_hooks)
    cases.check("a hook that only hooks.json names fails and names it",
                code == 1 and "task.after_done" in out, out)

    doctored_hooks = copy.deepcopy(hooks)
    doctored_hooks["hooks"][1]["moment_name"] = doctored_hooks["hooks"][0]["moment_name"]
    code, out, _ = run(registry, openapi, hooks=doctored_hooks)
    cases.check("two hooks with one moment name fail", code == 1 and "moment" in out, out)

    doctored = copy.deepcopy(registry)
    doctored["custom_rule_hooks"].append("review.assign")
    code, out, new_swift = run(doctored, openapi)
    cases.check("a hook the registry lets an owner's rule use is custom",
                code == 0 and "        case .reviewAssign: return true" in (new_swift or ""), out)

    doctored = copy.deepcopy(registry)
    doctored["custom_rule_hooks"].append("task.after_done")
    code, out, _ = run(doctored, openapi)
    cases.check("a custom hook that is no hook fails and names it",
                code == 1 and "task.after_done" in out, out)

    print(f"{cases.count - len(cases.failures)}/{cases.count} cases passed")
    return 1 if cases.failures else 0


if __name__ == "__main__":
    sys.exit(main())
