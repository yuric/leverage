#!/usr/bin/env python3
"""Write the contract's fixed lists and agent tools for the Mac side.

api/contract/registry.json is the authority for the fixed lists,
api/contract/hooks.json for the hooks' moment names,
api/contract/readers.json for the readers' tested versions and figure labels, and
api/contract/openapi.json for the few closed values that only the interface
schema has. The generated files live in mac/Sources/LeverageKit/Generated
and are changed by updating the contract and running this script again
(rule AR-002). CI runs it with --check and compares every file.

What is written:

  * every list under the registry's "lists", each under the Swift name
    LIST_NAMES gives it (a list without one fails, so a new list is named
    on purpose);
  * the registry's named lists in NAMED_LISTS (commands, event types, hold
    reasons, refusals, check results, release reasons, next kinds, step
    kinds, Needs you items, credential providers), with the extra facts the
    Mac side reads: a provider's kind and group, whether a seat may
    choose a release reason, and whether a hold reason puts its task in
    Blocked;
  * the tested tool versions and figure labels for each provider's reader;
  * the hooks, as RuleHook, with each one's moment name (hooks.json) and
    whether an owner's rule may use it (registry `custom_rule_hooks`);
  * the lists that name values of another list, as constants in
    ContractLists (a list of providers is a list of `Provider`, which may
    be empty, so it is no enum);
  * the operations, as ContractOperation with each one's method, path,
    caller and tag, so that no path is typed in Swift (IN-1);
  * the interface schema's own enums in OPENAPI_ENUMS (transport error
    codes, helper checks and their states and failures, and a few more);
  * the agent tools, as AgentTools, from the registry's agent operations,
    roles.json, and the OpenAPI summaries and input schemas, and each seat
    role's acts_as, role_file and job_rules from roles.json, as
    SeatRole.actsAs, SeatRole.hasRoleFile and SeatRole.jobRules; an agent
    operation the interface schema marks `x-leverage-gated` (a whole call
    behind a server setting that is off by default; the mark is on the
    operation, never on single fields) is left out of AgentTools and
    written to GatedAgentTools.swift, which the MCP server lists only when
    the join instructions name it in `gated_operations`;
  * the model catalog, api/contract/models.json, as ModelCatalog in
    ModelCatalog.swift: each login provider's models, the efforts each
    accepts, its minimum tool version, the default model and whether the
    driver passes an effort, each with its evidence as the kit's Evidence
    (contract decisions UX-4, UX-5); and, as ModelCatalog.tokenProviders,
    each token provider's priced snapshot (FR-070), refused for a provider
    whose descriptor names no wire family or a model with no price;
  * the provider and harness descriptors, api/contract/providers/<id>.json
    and harnesses/<id>.json (ADR 0022, PRD FR-059), as Provider.descriptor
    and Harness.descriptor with the closed Harness, HarnessRuntime,
    WireFamily and TokenReaderKind enums, and as the stand-ins' JSON copy,
    mac/Tests/StandIns/providers.json. It refuses a schema_version it does
    not read, a registry provider with no file or a file with no registry
    provider, a harness that accepts no registry login, a base address off
    the schema's host allow-list or on a loopback host, a loopback host in
    the allow-list (FR-078), a fact with no source, a source that is
    neither an external https page nor a repository permalink at a full
    commit (a bare `path:line` among them), and evidence levels that differ from the
    kit's hand-written Evidence enum (the contract's one vocabulary). For
    tokens (ADR 0024) it writes each provider's wire families, chat base
    address and HTTP outcome rules, and each harness's key variable and
    whether it hides the key; it refuses a chat base address off the
    allow-list, a 403 rule with no error code, a limit with no error code,
    header or window, a rule whose reply file (--replies) does not show it,
    a provider two harnesses would accept, and a key variable or key fact
    on a harness that runs no token, or missing on one that does.

The registry keys in SERVER_ONLY (guards, timers' due-time sources, policy
effects, job kinds) are the server's machinery and are not written; `hooks`
and `custom_rule_hooks` are read for RuleHook.
Any other registry key fails, so nothing is left out silently.

A value becomes a lower camel case case name (`in_review` -> `inReview`,
`task.claimed` -> `taskClaimed`), with the value as its raw value where the
two differ; a Swift keyword is escaped with backticks. A value that is not
lower snake case (dots allowed), or two values with one case name, fail.

Usage:
  python3 scripts/generate_swift_contract.py           # write the file
  python3 scripts/generate_swift_contract.py --check   # compare, write nothing
Options --registry, --openapi, --hooks, --readers, --roles, --models, --providers,
--harnesses, --schemas, --output and --stand-ins replace the paths for the
self-test. AgentTools.swift, GatedAgentTools.swift and ModelCatalog.swift are
written beside --output,
and so is providers.json when --output is given and --stand-ins is not.
Standard library only; exits 0 on success, 1 otherwise.
"""

import argparse
import ipaddress
import json
import re
import sys
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_REGISTRY = ROOT / "api" / "contract" / "registry.json"
DEFAULT_OPENAPI = ROOT / "api" / "contract" / "openapi.json"
DEFAULT_HOOKS = ROOT / "api" / "contract" / "hooks.json"
DEFAULT_READERS = ROOT / "api" / "contract" / "readers.json"
DEFAULT_ROLES = ROOT / "api" / "contract" / "roles.json"
DEFAULT_MODELS = ROOT / "api" / "contract" / "models.json"
DEFAULT_PROVIDERS = ROOT / "api" / "contract" / "providers"
DEFAULT_HARNESSES = ROOT / "api" / "contract" / "harnesses"
DEFAULT_SCHEMAS = ROOT / "api" / "contract" / "meta"
DEFAULT_OUTPUT = ROOT / "mac" / "Sources" / "LeverageKit" / "Generated" / "Contract.swift"
DEFAULT_STAND_INS = ROOT / "mac" / "Tests" / "StandIns" / "providers.json"
DEFAULT_REPLIES = ROOT / "mac" / "Tests" / "StandIns" / "replies"

VALUE = re.compile(r"^[a-z][a-z0-9]*(?:[._][a-z0-9]+)*$")

# The Swift name of each list under the registry's "lists".
LIST_NAMES = {
    "task_states": "TaskState",
    "criterion_states": "CriterionState",
    "criterion_kinds": "CriterionKind",
    "action_states": "ActionState",
    "action_kinds": "ActionKind",
    "review_verdicts": "ReviewVerdict",
    "question_outcomes": "QuestionOutcome",
    "question_bases": "QuestionBasis",
    "comment_author_kinds": "CommentAuthorKind",
    "pending_transition_states": "PendingTransitionState",
    "job_states": "JobState",
    "seat_roles": "SeatRole",
    "seat_run_states": "SeatRunState",
    "seat_permissions": "SeatPermission",
    "actor_kinds": "ActorKind",
    "caller_kinds": "CallerKind",
    "operation_callers": "OperationCaller",
    "operation_tags": "OperationTag",
    "event_subject_kinds": "EventSubjectKind",
    "check_subject_kinds": "CheckSubjectKind",
    "step_subject_kinds": "StepSubjectKind",
    "step_classes": "StepClass",
    "step_cause_kinds": "StepCauseKind",
    "wait_causes": "WaitCause",
    "priorities": "Priority",
    "credential_kinds": "CredentialKind",
    "credential_states": "CredentialState",
    "provider_groups": "ProviderGroup",
    "reading_states": "ReadingState",
    "figure_kinds": "FigureKind",
    "limit_windows": "LimitWindow",
    "reset_kinds": "ResetKind",
    "brief_entry_kinds": "BriefEntryKind",
    "evidence_kinds": "EvidenceKind",
    "rule_kinds": "RuleKind",
    "checkers": "RuleChecker",
    "on_fail": "RuleOnFail",
    "routes": "RuleRoute",
    "scope_kinds": "RuleScopeKind",
    "rule_origins": "RuleOrigin",
    "inbox_states": "InboxState",
    "inbox_about_kinds": "InboxAboutKind",
    "inbox_choices": "InboxChoice",
    "helper_request_kinds": "HelperRequestKind",
    "helper_request_states": "HelperRequestState",
    "app_renamers": "AppRenamer",
    "snapshot_failure_causes": "SnapshotFailureCause",
    "build_unavailable_causes": "BuildUnavailableCause",
    "deploy_stop_causes": "DeployStopCause",
    "deploy_failure_causes": "DeployFailureCause",
    "command_outcomes": "OutcomeKind",
    "label_colours": "LabelColour",
    "floor_states": "FloorState",
    "view_layouts": "ViewLayout",
    "view_groupings": "ViewGrouping",
    "view_sortings": "ViewSorting",
    "seat_capabilities": "SeatCapability",
    "delegate_clearing_reasons": "DelegateClearingReason",
    "tag_kinds": "TagKind",
    "tag_states": "TagState",
    "tag_resolution_sources": "TagResolutionSource",
    "mention_states": "MentionState",
    "mention_attempt_endings": "MentionAttemptEnding",
    "mention_target_kinds": "MentionTargetKind",
    "mention_entry_outcomes": "MentionEntryDisposition",
    "chat_author_kinds": "ChatAuthorKind",
    "mention_sources": "MentionSource",
}

# Lists under the registry's "lists" whose values name values of another list
# and that may be empty: (key, Swift constant, Swift type, the registry list
# that holds the values, what each value must be there). They are written as
# constants in ContractLists, not as enums.
LIST_REFERENCES = [
    ("orchestrator_tested_providers", "orchestratorTestedProviders", "Provider", "credential_providers",
     "provider", "login",
     "The login providers whose tool's default model passed the eval suite (RV-5). "
     "It refuses nothing: the app says \"Not tested for checking tasks.\" beside every other choice."),
    ("general_tested_providers", "generalTestedProviders", "Provider", "credential_providers",
     "provider", "login",
     "The login providers whose tool's default model passed both eval suites run as a General seat (GA-11). "
     "It refuses nothing: the app says \"Not tested for checking tasks.\" beside a General seat of every other provider."),
    ("important_event_types", "importantEventTypes", "EventType", "event_types",
     "type", None, "The event types shown by the Important filter in Activity."),
]

# Registry keys that are lists of names, or of objects with a name field:
# (key, the field that holds the value or None, Swift name).
NAMED_LISTS = [
    ("commands", None, "CommandName"),
    ("event_types", "type", "EventType"),
    ("hold_reasons", "reason", "HoldReason"),
    ("refusals", "code", "RefusalCode"),
    ("check_results", None, "CheckResult"),
    ("release_reasons", "reason", "ReleaseReason"),
    ("next_kinds", None, "NextKind"),
    ("step_kinds", None, "StepKind"),
    ("needs_you_items", None, "NeedsYouItem"),
    ("credential_providers", "provider", "Provider"),
]

SERVER_ONLY = {"guards", "due_time_sources", "policy_effects", "job_kinds"}
HOOK_KEYS = {"hooks", "custom_rule_hooks"}

# Closed values only the interface schema has: (Swift name, component, the
# property path inside it, a sentence for the comment).
OPENAPI_ENUMS = [
    ("AnswerKind", "NextItem", ["answer_kind"], "Which read supplies the answer offered by the server."),
    ("MentionAlias", "MentionAliasTarget", ["alias"], "An alias an agent may name in a mention reply."),
    ("TransportErrorCode", "TransportError", ["error", "code"], "A transport error's code (IF-3)."),
    ("HelperCheck", "HelperCheckProgress", ["check"], "A check the helper runs for a request."),
    ("HelperCheckState", "HelperCheckProgress", ["state"], "Where one check stands while a request runs."),
    ("HelperCheckFailure", "HelperCheckProgress", ["failure"], "Why a check failed."),
    ("HelperRequestOutcome", "HelperRequestResult", ["outcome"], "How a helper request ended."),
    ("RunStopReason", "RunStoppedReport", ["stop_reason"], "Why a seat's run stopped."),
    ("OrchestratorState", "SystemHealth", ["orchestrator"], "Whether the orchestrator is set up and online."),
    ("LogNameKind", "LogName", ["kind"], "What a name in a task's log belongs to."),
    ("CheckVerdict", "RuleCheckJobResult", ["result"], "What a checker may answer (RV-3)."),
    ("DraftState", "TaskPage", ["draft"], "Where a contract draft stands on the task page (RD-37)."),
    ("JobKind", "ClaimJobResult", ["kind"], "What a job asks of the seat that claims it."),
    ("QuotedLabel", "QuotedText", ["label"], "The label of a piece of task text a checker is given (RD-31)."),
    ("RuleEffect", "TaskRuleCheck", ["effect"], "What an applied rule did (RD-28)."),
    ("AnalyticsPeriod", "AnalyticsMeta", ["period"], "The period the Analytics figures are read over (FR-155)."),
    ("AnalyticsFigure", "AnalyticsTaskList", ["figure"], "A figure whose tasks the Analytics read lists (FR-169)."),
]

SWIFT_KEYWORDS = {
    "Any", "Protocol", "Self", "Type", "as", "associatedtype", "break", "case", "catch", "class",
    "continue", "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough",
    "false", "fileprivate", "for", "func", "guard", "if", "import", "in", "init", "inout",
    "internal", "is", "let", "nil", "open", "operator", "private", "protocol", "public",
    "repeat", "rethrows", "return", "self", "static", "struct", "subscript", "super", "switch",
    "throw", "throws", "true", "try", "typealias", "var", "where", "while",
}

HEADER = """\
// Generated by scripts/generate_swift_contract.py from
// api/contract/registry.json, openapi.json, hooks.json, readers.json,
// providers/ and harnesses/.
// Do not edit: change the contract and run
//   python3 -I scripts/generate_swift_contract.py
// CI fails when this file differs from a fresh run (rule AR-002).

import Foundation
"""


class Problem(Exception):
    pass


def camel(value):
    parts = re.split(r"[._]", value)
    return parts[0] + "".join(part[:1].upper() + part[1:] for part in parts[1:])


def case_name(value):
    name = camel(value)
    return f"`{name}`" if name in SWIFT_KEYWORDS else name


def check_values(swift_name, values, source):
    if not values:
        raise Problem(f"{source}: the list is empty")
    names = {}
    for value in values:
        if not isinstance(value, str) or not VALUE.match(value):
            raise Problem(f"{source}: {value!r} is not lower snake case")
        name = camel(value)
        if name in names:
            raise Problem(
                f"{source}: {names[name]!r} and {value!r} both become the Swift case {name}")
        names[name] = value
    if len(set(values)) != len(values):
        raise Problem(f"{source}: a value is listed twice")


def enum_block(swift_name, values, comment, conformances="String, Codable, CaseIterable, Sendable",
               extra="", raw_values=None):
    """One enum; `raw_values` replaces a value's raw value where given."""
    check_values(swift_name, values, comment)
    lines = [f"/// {comment}", f"public enum {swift_name}: {conformances} {{"]
    for value in values:
        name = case_name(value)
        raw = (raw_values or {}).get(value, value)
        lines.append(f"    case {name}" if camel(value) == raw else f'    case {name} = "{raw}"')
    if extra:
        lines.append("")
        lines.append(extra.rstrip("\n"))
    lines.append("}")
    return "\n".join(lines)


def switch_property(signature, doc, rows):
    """A computed property whose value is a switch over the enum's cases."""
    lines = [f"    /// {doc}", f"    public var {signature} {{", "        switch self {"]
    lines += [f"        case .{case_name(value)}: return {result}" for value, result in rows]
    lines += ["        }", "    }"]
    return "\n".join(lines)


def registry_enums(registry):
    blocks = []
    lists = registry.get("lists")
    if not isinstance(lists, dict):
        raise Problem("registry.json: lists is missing")
    known = {"lists", "operations"} | SERVER_ONLY | HOOK_KEYS | {key for key, _, _ in NAMED_LISTS}
    unknown = sorted(set(registry) - known)
    if unknown:
        raise Problem(
            "registry.json: no Swift reading of " + ", ".join(unknown)
            + "; add it to NAMED_LISTS or SERVER_ONLY in scripts/generate_swift_contract.py")
    # The registry retains the list used by task.created version 2.
    references = {entry[0] for entry in LIST_REFERENCES} | {"imaginarium_entries"}
    missing = sorted(set(lists) - set(LIST_NAMES) - references)
    if missing:
        raise Problem(
            "registry.json lists: no Swift name for " + ", ".join(missing)
            + "; add it to LIST_NAMES in scripts/generate_swift_contract.py")

    for key, field, swift_name in NAMED_LISTS:
        entries = registry.get(key)
        if not isinstance(entries, list):
            raise Problem(f"registry.json: {key} is missing")
        values = [entry[field] if field else entry for entry in entries]
        extra = ""
        if key == "release_reasons":
            extra = switch_property(
                "isChosenBySeat: Bool",
                "Whether a seat may send it with a release (`chosen_by: seat`).",
                [(entry["reason"], "true" if entry["chosen_by"] == "seat" else "false") for entry in entries])
        elif key == "hold_reasons":
            extra = switch_property(
                "isInBlocked: Bool",
                "Whether an open hold of this reason puts its task in Blocked (`in_blocked`).",
                [(entry["reason"], "true" if entry["in_blocked"] else "false") for entry in entries])
        elif key == "credential_providers":
            extra = switch_property(
                "facts: (kind: CredentialKind, group: ProviderGroup)",
                "The provider's credential kind and provider group.",
                [(entry["provider"], f"(.{case_name(entry['kind'])}, .{case_name(entry['provider_group'])})")
                 for entry in entries])
            extra += "\n\n    public var kind: CredentialKind { facts.kind }"
            extra += "\n    public var group: ProviderGroup { facts.group }"
        blocks.append(enum_block(swift_name, values, f"registry.json `{key}`.", extra=extra))

    for key in sorted(set(lists) - references):
        blocks.append(enum_block(LIST_NAMES[key], lists[key], f"registry.json `lists.{key}`."))
    return blocks


def list_references(registry):
    """ContractLists: the lists that name values of another list."""
    lists = registry["lists"]
    lines = ["/// registry.json `lists` that name values of another list.", "public enum ContractLists {"]
    for key, constant, swift_type, source, field, kind, comment in LIST_REFERENCES:
        if key not in lists:
            raise Problem(f"registry.json lists: {key} is missing")
        values = lists[key]
        if not isinstance(values, list):
            raise Problem(f"registry.json lists: {key} is not a list")
        known = {entry[field]: entry for entry in registry.get(source, [])}
        for value in values:
            if value not in known:
                raise Problem(f"registry.json lists.{key}: {value!r} is not in {source}")
            if kind is not None and known[value].get("kind") != kind:
                raise Problem(f"registry.json lists.{key}: {value!r} is not a {kind}")
        if len(set(values)) != len(values):
            raise Problem(f"registry.json lists.{key}: a value is listed twice")
        cases = ", ".join(f".{case_name(value)}" for value in values)
        lines += [f"    /// registry.json `lists.{key}`. {comment}",
                  f"    public static let {constant}: [{swift_type}] = [{cases}]"]
    lines.append("}")
    return "\n".join(lines)


def hook_enum(registry, hooks):
    """RuleHook: the nine hooks, with their moment names and who may use them."""
    names = registry.get("hooks")
    if not isinstance(names, list):
        raise Problem("registry.json: hooks is missing")
    entries = {}
    for entry in hooks.get("hooks", []):
        entries[entry.get("hook")] = entry
    for name in names:
        if name not in entries:
            raise Problem(f"hooks.json: no entry for the hook {name}")
        moment = entries[name].get("moment_name")
        if not isinstance(moment, str) or not moment.strip() or '"' in moment or "\\" in moment:
            raise Problem(f"hooks.json: the hook {name} has no usable moment_name")
    for name in entries:
        if name not in names:
            raise Problem(f"hooks.json: the hook {name} is not in registry.json hooks")
    moments = [entries[name]["moment_name"] for name in names]
    if len(set(moments)) != len(moments):
        raise Problem("hooks.json: two hooks have one moment_name")
    custom = registry.get("custom_rule_hooks", [])
    for name in custom:
        if name not in names:
            raise Problem(f"registry.json custom_rule_hooks: {name} is not in hooks")
    extra = switch_property(
        "momentName: String", "When the hook runs, in the owner's words (hooks.json `moment_name`).",
        [(name, f'"{entries[name]["moment_name"]}"') for name in names])
    extra += "\n\n" + switch_property(
        "isCustomAllowed: Bool", "Whether an owner's own rule may use the hook (registry `custom_rule_hooks`).",
        [(name, "true" if name in custom else "false") for name in names])
    return enum_block("RuleHook", names, "registry.json `hooks`.", extra=extra)


def operation_enum(registry):
    operations = registry.get("operations")
    if not isinstance(operations, list) or not operations:
        raise Problem("registry.json: operations is missing")
    methods = []
    rows = []
    for entry in operations:
        method = entry.get("method")
        if method not in ("GET", "POST"):
            raise Problem(f"registry.json operations: {entry.get('operation_id')} has method {method!r}; "
                          "the contract allows GET and POST")
        if method not in methods:
            methods.append(method)
        path = entry["path"]
        if not path.startswith("/") or '"' in path or "\\" in path:
            raise Problem(f"registry.json operations: {entry['operation_id']} has path {path!r}")
        rows.append((entry["operation_id"],
                     f'(.{method.lower()}, "{path}", .{case_name(entry["caller"])}, .{case_name(entry["tag"])})'))
    # The case is the method in lower case; its raw value is the method.
    method_block = enum_block(
        "HTTPMethod", sorted(m.lower() for m in methods), "The methods the contract allows.",
        conformances="String, CaseIterable, Sendable", raw_values={m.lower(): m for m in methods})
    info = switch_property(
        "info: (method: HTTPMethod, path: String, caller: OperationCaller, tag: OperationTag)",
        "The operation's method, path template, caller and tag.", rows)
    extra = info + """

    public var method: HTTPMethod { info.method }
    /// The path with its parameters in braces, as `{id}`.
    public var path: String { info.path }
    public var caller: OperationCaller { info.caller }
    public var tag: OperationTag { info.tag }"""
    block = enum_block(
        "ContractOperation", [entry["operation_id"] for entry in operations],
        "registry.json `operations`: every HTTP call of the contract.",
        conformances="String, CaseIterable, Sendable", extra=extra)
    return [method_block, block]


def openapi_enums(openapi):
    schemas = openapi.get("components", {}).get("schemas", {})
    blocks = []
    for swift_name, component, path, comment in OPENAPI_ENUMS:
        node = schemas.get(component)
        where = f"openapi.json {component}.{'.'.join(path)}"
        for key in path:
            node = (node or {}).get("properties", {}).get(key)
        if not node or "enum" not in node:
            raise Problem(f"{where}: no enum there")
        values = [value for value in node["enum"] if value is not None]
        blocks.append(enum_block(swift_name, values, f"{comment} ({where})"))
    return blocks


def reader_properties(registry, readers):
    entries = readers["readers"]
    providers = [entry["provider"] for entry in registry["credential_providers"]]
    if [reader["provider"] for reader in entries] != providers:
        raise Problem("readers.json: expected one reader per provider in registry order")

    versions = []
    labels = []
    for reader in entries:
        provider = reader["provider"]
        versions.append((provider, "[" + ", ".join(
            swift_string(version) for version in reader["tested_tool_versions"]) + "]"))
        labels.append((provider, "[" + ", ".join(
            swift_string(figure["label"]) for figure in reader["figures"]) + "]"))
    properties = "\n\n".join([
        switch_property("testedToolVersions: [String]", "Tool versions this reader was tested against.", versions),
        switch_property("figureLabels: [String]", "Figure labels this reader may report.", labels),
    ])
    return "/// Reader metadata from readers.json.\nextension Provider {\n" + properties + "\n}"


def generate(registry, openapi, hooks, readers, descriptors):
    blocks = (registry_enums(registry) + [hook_enum(registry, hooks), list_references(registry)]
              + operation_enum(registry) + openapi_enums(openapi) + [reader_properties(registry, readers)]
              + descriptor_blocks(descriptors))
    return HEADER + "\n" + "\n\n".join(blocks) + "\n"


# --- Provider and harness descriptors (ADR 0022, PRD FR-059, FR-078) --------

# The schema versions of providers/<id>.json and harnesses/<id>.json this
# script reads. A file with any other version fails.
DESCRIPTOR_SCHEMA_VERSIONS = {1}

# The kit's evidence levels (ProviderCatalog.swift `Evidence`), the one
# vocabulary of the contract: the descriptor schemas list exactly these, and
# models.json admits a subset.
EVIDENCE = {"probe": "probe", "probe (full environment)": "probeFullEnvironment", "help": "help",
            "documented": "documented", "unverified": "unverified", "schema": "schema", "PRD": "prd"}
EVIDENCE_SOURCE = ROOT / "mac" / "Sources" / "LeverageKit" / "ProviderCatalog.swift"

LOOPBACK_NAMES = re.compile(r"^(localhost|.*\.localhost)\.?$", re.IGNORECASE)
# A repository source: one of this repository's files at a full commit, with
# the lines it cites. `?plain=1` lets a Markdown file's lines be linked.
REPOSITORY = "https://github.com/yuric/leverage/"
PERMALINK = re.compile(r"^https://github\.com/yuric/leverage/blob/([0-9a-f]{40})/([^?#\s]+)(?:\?plain=1)?"
                       r"#L([1-9][0-9]*)(?:-L([1-9][0-9]*))?$")


def is_loopback(host):
    """Whether a host names this machine: a loopback name or address, or an unspecified one."""
    name = host.strip("[]")
    if LOOPBACK_NAMES.match(name):
        return True
    try:
        address = ipaddress.ip_address(name)
    except ValueError:
        return False
    return address.is_loopback or address.is_unspecified


HOME_FOLDER_PART = re.compile(r"^[A-Za-z0-9._-]+$")


def is_home_folder(folder):
    """Whether a harness's extra search folder stays inside the home folder:
    relative, names joined by /, none of them . or .. (harnesses.schema.json
    `home_folder`)."""
    parts = folder.split("/")
    return all(HOME_FOLDER_PART.match(part) and part not in (".", "..") for part in parts)


def kit_evidence_levels():
    """The raw values of the kit's hand-written Evidence enum."""
    text = EVIDENCE_SOURCE.read_text(encoding="utf-8")
    body = re.search(r"public enum Evidence: String[^{]*\{(.*?)\n\}", text, re.DOTALL)
    if not body:
        raise Problem(f"{EVIDENCE_SOURCE.name}: no Evidence enum")
    levels = []
    for name, raw in re.findall(r"^\s*case (\w+)(?: = \"([^\"]+)\")?\s*$", body[1], re.MULTILINE):
        levels.append(raw or name)
    return levels


def check_source(where, entry):
    """A fact's source: an external https page, or a permalink to lines of
    this repository at a full commit. A bare `path:line` is refused: once the
    code moves, it goes on naming lines that no longer hold the fact."""
    source = entry["source"]
    if entry["evidence"] not in EVIDENCE:
        raise Problem(f"{where}: evidence {entry['evidence']!r} is not one of the kit's Evidence levels")
    how = (f"pin it as {REPOSITORY}blob/<40-character commit>/<path>#L<n>[-L<m>], at a commit of main "
           "whose lines hold the fact, or cite an external https page (api/contract/providers/README.md)")
    if source.lower().startswith(REPOSITORY.lower()):
        match = PERMALINK.match(source)
        if not match or ".." in match[2].split("/") or (match[4] and int(match[4]) < int(match[3])):
            raise Problem(f"{where}: the source {source!r} is not a repository permalink at a full commit; {how}")
        return
    if not source.startswith("https://"):
        raise Problem(f"{where}: the source {source!r} is not pinned; {how}")


def fact_paths(descriptor, nested):
    paths = []
    for key, value in descriptor.items():
        if key in ("schema_version", "provider", "harness", "sources"):
            continue
        if key in nested and isinstance(value, dict):
            paths += [f"{key}.{inner}" for inner in value]
        else:
            paths.append(key)
    return paths


def read_descriptor_folder(folder, schema, id_key, nested):
    if schema.get("properties", {}).get("schema_version", {}).get("const") not in DESCRIPTOR_SCHEMA_VERSIONS:
        raise Problem(f"{folder.name} schema: its schema_version is not one this script reads")
    descriptors = {}
    for path in sorted(folder.glob("*.json")):
        where = f"{folder.name}/{path.name}"
        descriptor = json.loads(path.read_text(encoding="utf-8"))
        version = descriptor.get("schema_version")
        if version not in DESCRIPTOR_SCHEMA_VERSIONS:
            raise Problem(f"{where}: schema_version {version!r} is not one this script reads "
                          f"({', '.join(map(str, sorted(DESCRIPTOR_SCHEMA_VERSIONS)))})")
        if descriptor.get(id_key) != path.stem:
            raise Problem(f"{where}: the file must be named after its {id_key}")
        sources = descriptor.get("sources", {})
        facts = fact_paths(descriptor, nested)
        missing = sorted(set(facts) - set(sources))
        extra = sorted(set(sources) - set(facts))
        if missing or extra:
            raise Problem(f"{where}: sources must name each fact once (missing {missing}, unknown {extra})")
        for fact in facts:
            check_source(f"{where} {fact}", sources[fact])
        descriptors[path.stem] = descriptor
    if not descriptors:
        raise Problem(f"{folder}: no descriptor files")
    return descriptors


# A token provider's chat endpoint facts, stated all together or not at all.
CHAT_KEYS = ("wire_families", "chat_base_url", "http_outcomes")
# The most bytes of an error field an HTTPReplyRecord keeps (FR-067).
FIELD_BYTE_LIMIT = 64


def check_address(name, field, value, allowed):
    """A descriptor address: https on an allowed host, with no user, port,
    query, fragment or dot part, and never a loopback host (FR-078)."""
    address = urllib.parse.urlsplit(value)
    host = address.hostname or ""
    if is_loopback(host):
        raise Problem(f"providers/{name}.json: {field} names the loopback host {host!r}")
    if (address.scheme != "https" or host not in allowed or address.port is not None or address.username
            or address.password or address.query or address.fragment
            or any(part in (".", "..") for part in address.path.split("/"))):
        raise Problem(f"providers/{name}.json: {field} {value!r} is not https on an allowed host "
                      f"({', '.join(allowed)})")


def check_outcome_rule(where, name, api, rule, windows, replies_folder):
    """One api.http_outcomes rule (FR-067, ADR 0024 items 10 to 13): a 403
    names an error code, a limit names an error code or a header and its
    window, each code fits the record's bound, a header is one the provider
    allows, and the reply file it names shows it."""
    status, codes, header = rule["status"], rule.get("error_code", []), rule.get("header")
    outcome, window = rule["outcome"], rule.get("window")
    if not isinstance(status, int) or not 400 <= status <= 599:
        raise Problem(f"{where}: status {status!r} is not an HTTP error status")
    if status == 403 and not codes:
        raise Problem(f"{where}: a 403 rule names the error code that says the key is invalid, so that a "
                      "refusal for one model or region never signs a credential out (FR-067)")
    if outcome == "limit" and not codes and header is None:
        raise Problem(f"{where}: a limit rule names an error code or a header that names its window (FR-067)")
    if (outcome == "limit") != (window is not None):
        raise Problem(f"{where}: a limit rule names its window, and no other rule does")
    if window is not None and window not in windows:
        raise Problem(f"{where}: window {window!r} is not one of the registry's limit_windows")
    for code in codes:
        if len(code.encode("utf-8")) > FIELD_BYTE_LIMIT:
            raise Problem(f"{where}: error code {code[:16]!r}... is over {FIELD_BYTE_LIMIT} bytes, more than a "
                          "reply record keeps (FR-067)")
    if header is not None and header not in api["response_headers"]:
        raise Problem(f"{where}: header {header!r} is not one of the provider's api.response_headers")
    reply = rule["reply"]
    parts = reply.split("/")
    path = replies_folder.joinpath(*parts)
    if len(parts) != 3 or any(part in ("", ".", "..") for part in parts) or not path.is_file():
        raise Problem(f"{where}: its reply file {reply} is not a file under mac/Tests/StandIns/replies/")
    meta = json.loads(path.read_text(encoding="utf-8")).get("meta", {})
    if (parts[1] != name or meta.get("provider") != name or meta.get("expect") != outcome
            or meta.get("basis") != rule["basis"] or (window is not None and meta.get("expect_window") != window)):
        raise Problem(f"{where}: the reply file {reply} does not show this rule: its meta must name provider "
                      f"{name}, expect {outcome}{', window ' + window if window else ''} and basis {rule['basis']}")


def check_key_facts(name, harness):
    """A command-line harness that runs tokens names the variable its tool
    reads the key from, and records whether it hides the key from the
    commands it runs; no other harness does either (FR-069, ADR 0024 item 9)."""
    families = harness["accepts"]["api_token_wire_families"]
    key = harness.get("tool", {}).get("key_variable")
    if families and harness["runtime"] == "cli_tool" and key is None:
        raise Problem(f"harnesses/{name}.json: a command-line harness that runs a token wire family names "
                      "tool.key_variable, the one variable that holds the key (FR-069)")
    if key is not None and not families:
        raise Problem(f"harnesses/{name}.json: tool.key_variable names a key, but the harness accepts no "
                      "token wire family")
    if (key is not None) != ("key_hidden_from_commands" in harness):
        raise Problem(f"harnesses/{name}.json: key_hidden_from_commands is recorded, with its evidence, exactly "
                      "when tool.key_variable is named (FR-069)")


def check_subagent_facts(name, harness):
    """A harness's two subagent facts (FR-221, ADR 0046 item 3): a usage
    reading said to include subagents, and a way to turn them off, each name
    the tool version they were checked or read on."""
    usage, off = harness["subagent_usage_read"], harness["subagent_off"]
    if usage["value"] == "true" and usage["tool_version"] is None:
        raise Problem(f"harnesses/{name}.json: subagent_usage_read true names the tool version it was "
                      "checked on (FR-221)")
    if off["way"] != "none" and off["tool_version"] is None:
        raise Problem(f"harnesses/{name}.json: subagent_off names a way, and the tool version it was read or "
                      "checked on (FR-221)")


def load_descriptors(registry, providers_folder, harnesses_folder, schemas_folder, replies_folder=None):
    """The provider and harness descriptors, checked against the registry
    and the schemas' closed values (FR-059, FR-078)."""
    replies_folder = replies_folder or DEFAULT_REPLIES
    provider_schema = json.loads((schemas_folder / "providers.schema.json").read_text(encoding="utf-8"))
    harness_schema = json.loads((schemas_folder / "harnesses.schema.json").read_text(encoding="utf-8"))
    kit = kit_evidence_levels()
    for name, schema in (("providers", provider_schema), ("harnesses", harness_schema)):
        if schema["$defs"]["evidence"]["enum"] != kit or kit != list(EVIDENCE):
            raise Problem(f"{name} schema: the evidence levels differ from the kit's Evidence ({', '.join(kit)})")
    defs = provider_schema["$defs"]
    allowed = defs["allowed_host"]["enum"]
    for host in allowed:
        if is_loopback(host):
            raise Problem(f"providers schema: the allow-list names the loopback host {host!r}")

    providers = read_descriptor_folder(providers_folder, provider_schema, "provider", {"api"})
    harnesses = read_descriptor_folder(harnesses_folder, harness_schema, "harness", {"accepts", "tool"})
    kinds = {entry["provider"]: entry["kind"] for entry in registry["credential_providers"]}
    if sorted(providers) != sorted(kinds):
        raise Problem("providers/: expected one file per registry provider; missing "
                      f"{sorted(set(kinds) - set(providers))}, unknown {sorted(set(providers) - set(kinds))}")
    windows = registry["lists"]["limit_windows"]
    for name, descriptor in providers.items():
        api = descriptor.get("api")
        if (api is not None) != (kinds[name] == "api_token"):
            raise Problem(f"providers/{name}.json: a token provider has api, a login has none")
        if api is None:
            continue
        check_address(name, "base_url", api["base_url"], allowed)
        if api["reader"] not in defs["reader"]["enum"]:
            raise Problem(f"providers/{name}.json: reader {api['reader']!r} is not a known reader kind")
        chat = [key in api for key in CHAT_KEYS]
        if any(chat) and not all(chat):
            raise Problem(f"providers/{name}.json: api.{', api.'.join(CHAT_KEYS)} are stated together "
                          "(ADR 0024 item 5)")
        if not all(chat):
            continue
        for family in api["wire_families"]:
            if family not in defs["wire_family"]["enum"]:
                raise Problem(f"providers/{name}.json: wire family {family!r} is not one of the schema's")
        check_address(name, "chat_base_url", api["chat_base_url"], allowed)
        for index, rule in enumerate(api["http_outcomes"]):
            check_outcome_rule(f"providers/{name}.json api.http_outcomes[{index}]", name, api, rule, windows,
                               replies_folder)
    families = harness_schema["properties"]["accepts"]["properties"]["api_token_wire_families"]["items"]["enum"]
    if families != defs["wire_family"]["enum"]:
        raise Problem("harnesses schema: its wire families differ from the providers schema's")
    for name, harness in harnesses.items():
        for login in harness["accepts"]["logins"]:
            if kinds.get(login) != "login":
                raise Problem(f"harnesses/{name}.json: accepts {login!r}, not a registry login provider")
        if (harness["runtime"] == "cli_tool") != ("tool" in harness):
            raise Problem(f"harnesses/{name}.json: a cli_tool harness names its tool, and no other does")
        for folder in harness.get("tool", {}).get("extra_search_folders", []):
            if not is_home_folder(folder):
                raise Problem(f"harnesses/{name}.json: tool.extra_search_folders {folder!r} is not a folder "
                              "inside the home folder (relative, no . or .. part)")
        sign_in = harness.get("tool", {}).get("sign_in", {})
        if "acp_auth_methods" in sign_in:
            methods = sign_in["acp_auth_methods"]
            args = sign_in.get("arguments")
            if not (isinstance(args, list) and len(args) > 0):
                raise Problem(f"harnesses/{name}.json: tool.sign_in.acp_auth_methods requires non-empty arguments")
            if not (isinstance(methods, list) and len(methods) > 0):
                raise Problem(f"harnesses/{name}.json: tool.sign_in.acp_auth_methods must be a non-empty list")
        if "acp_fallback_arguments" in sign_in or ("acp_auth_methods" in sign_in and sign_in.get("reads_from_terminal") == "yes"):
            fallback = sign_in.get("acp_fallback_arguments")
            if not (isinstance(fallback, list) and fallback and sign_in.get("acp_auth_methods")
                    and sign_in.get("url_hosts") and sign_in.get("reads_from_terminal") == "yes"
                    and sign_in.get("opens_browser_itself") == "no" and sign_in["arguments"][-1].startswith("--")):
                raise Problem(f"harnesses/{name}.json: invalid ACP fallback for direct sign-in")
        check_key_facts(name, harness)
        check_subagent_facts(name, harness)
    for name, descriptor in providers.items():
        spoken = set((descriptor.get("api") or {}).get("wire_families") or [])
        takers = sorted(harness for harness, entry in harnesses.items()
                        if spoken & set(entry["accepts"]["api_token_wire_families"]))
        if len(takers) > 1:
            raise Problem(f"providers/{name}.json: harnesses {', '.join(takers)} would accept it; a token's harness "
                          "follows from its provider, so only one may accept its wire families (ADR 0024 item 5)")
    return {"providers": providers, "harnesses": harnesses, "registry_order": list(kinds),
            "runtimes": harness_schema["properties"]["runtime"]["enum"],
            "wire_families": defs["wire_family"]["enum"], "readers": defs["reader"]["enum"]}


DESCRIPTOR_TYPES = """\
/// A token provider's API (api/contract/providers/<id>.json `api`).
public struct ProviderAPI: Equatable, Sendable {
    public let baseURL: Evidenced<URL>
    public let authentication: Evidenced<TokenAuthentication>
    public let validityMethod: Evidenced<String>
    public let validityPath: Evidenced<String>
    /// Fixed headers, without a secret, the validity request sends.
    public let requestHeaders: Evidenced<[String: String]>
    /// Only these response headers may reach the token's reader.
    public let responseHeaders: Evidenced<[String]>
    public let reader: TokenReaderKind
    /// The formats the chat endpoint speaks; nil where it is not recorded (ADR 0024 item 5).
    public let wireFamilies: Evidenced<[WireFamily]>?
    /// The chat endpoint's base address, on the host allow-list (FR-078); nil with `wireFamilies`.
    public let chatBaseURL: Evidenced<URL>?
    /// The rules that judge a failed chat request, first match wins (FR-067); nil with `wireFamilies`.
    public let httpOutcomes: Evidenced<[HTTPOutcomeRule]>?

    public init(
        baseURL: Evidenced<URL>, authentication: Evidenced<TokenAuthentication>, validityMethod: Evidenced<String>,
        validityPath: Evidenced<String>, requestHeaders: Evidenced<[String: String]>,
        responseHeaders: Evidenced<[String]>, reader: TokenReaderKind, wireFamilies: Evidenced<[WireFamily]>? = nil,
        chatBaseURL: Evidenced<URL>? = nil, httpOutcomes: Evidenced<[HTTPOutcomeRule]>? = nil
    ) {
        self.baseURL = baseURL
        self.authentication = authentication
        self.validityMethod = validityMethod
        self.validityPath = validityPath
        self.requestHeaders = requestHeaders
        self.responseHeaders = responseHeaders
        self.reader = reader
        self.wireFamilies = wireFamilies
        self.chatBaseURL = chatBaseURL
        self.httpOutcomes = httpOutcomes
    }

    /// The validity request's address: the base address, then the path.
    public var validityURL: URL { URL(string: baseURL.value.absoluteString + validityPath.value)! }
}

/// A provider descriptor (api/contract/providers/<id>.json, ADR 0022): who
/// issues and bills a credential. Its kind and group are `Provider.facts`.
public struct ProviderDescriptor: Equatable, Sendable {
    public let provider: Provider
    public let displayName: String
    /// Whether a credential of this provider carries out work (FR-071).
    public let runsWork: Bool
    /// Whether a workspace holds at most one login of this provider (FR-064).
    public let singleLogin: Bool
    /// Nil for a login provider.
    public let api: ProviderAPI?
}

/// A command-line harness's tool (api/contract/harnesses/<id>.json `tool`).
public struct HarnessTool: Equatable, Sendable {
    /// The tool's program.
    public let name: String
    /// Nil for a tool with one sign-in for the Mac.
    public let accountFolderVariable: Evidenced<String?>
    public let version: Evidenced<[String]>
    public let status: Evidenced<StatusCheck>
    public let signIn: Evidenced<SignIn>
    public let installer: Evidenced<Installer?>
    /// The variables the tool gets besides the base environment and its account folder variable.
    public let environment: Evidenced<[String]>
    /// Folders relative to the home folder where only this tool is looked
    /// for and which only its `PATH` holds, after the shared ones.
    public let extraSearchFolders: Evidenced<[String]>
    /// The one variable of the tool's environment that holds a provider
    /// token (FR-069); nil for a tool that runs no token.
    public let keyVariable: Evidenced<String>?
    /// Variables every run of the tool is given with these values, such as
    /// one that turns the tool's own updater off; nil for none.
    public let setEnvironment: Evidenced<[String: String]>?
    /// Variables added only when an isolated account folder is set (omitted on
    /// `--version` and dev-login runs); nil for none.
    public let accountSetEnvironment: Evidenced<[String: String]>?
    /// Variable that relocates a per-account Unix domain socket under `TMPDIR`
    /// when an isolated account folder is set; nil for none.
    public let accountSocketVariable: Evidenced<String>?
    /// Host-HOME-relative config/cache paths passed through when the account
    /// folder overrides `HOME`; nil for none.
    public let accountHomePassthrough: Evidenced<[String: String]>?

    public init(
        name: String, accountFolderVariable: Evidenced<String?>, version: Evidenced<[String]>,
        status: Evidenced<StatusCheck>, signIn: Evidenced<SignIn>, installer: Evidenced<Installer?>,
        environment: Evidenced<[String]>, extraSearchFolders: Evidenced<[String]>, keyVariable: Evidenced<String>? = nil,
        setEnvironment: Evidenced<[String: String]>? = nil,
        accountSetEnvironment: Evidenced<[String: String]>? = nil,
        accountSocketVariable: Evidenced<String>? = nil,
        accountHomePassthrough: Evidenced<[String: String]>? = nil
    ) {
        self.name = name
        self.accountFolderVariable = accountFolderVariable
        self.version = version
        self.status = status
        self.signIn = signIn
        self.installer = installer
        self.environment = environment
        self.extraSearchFolders = extraSearchFolders
        self.keyVariable = keyVariable
        self.setEnvironment = setEnvironment
        self.accountSetEnvironment = accountSetEnvironment
        self.accountSocketVariable = accountSocketVariable
        self.accountHomePassthrough = accountHomePassthrough
    }
}

/// A harness descriptor (api/contract/harnesses/<id>.json, ADR 0022): what
/// carries out the work on a credential.
public struct HarnessDescriptor: Equatable, Sendable {
    public let harness: Harness
    public let displayName: String
    public let runtime: HarnessRuntime
    /// The login providers whose credentials it runs.
    public let acceptedLogins: [Provider]
    /// The wire families of the token providers it runs.
    public let acceptedTokenWireFamilies: [WireFamily]
    /// Whether its read-only mode answers a review (FR-063).
    public let canReview: Bool
    /// Whether it can carry out an approved outward action (FR-072).
    public let canAct: Bool
    /// Whether it can run commands, as a build that runs checks needs (FR-072).
    public let canRunCommands: Bool
    /// Whether the harness can start a mention with file and shell tools disabled (FR-131).
    public let canDisableFileAndShellTools: Bool
    /// Whether the owner accepts best-effort isolation on it: what its tool
    /// offers, not verified (FR-131, owner's decisions of 2026-12-03). True
    /// for every shipping harness.
    public let allowsBestEffortIsolation: Bool
    /// Whether an agent the app runs on it has an image tool, so the runner
    /// declares `image_tool` (FR-038).
    public let hasImageTool: Bool
    /// Nil for a harness that is not a command-line tool.
    public let tool: HarnessTool?
    /// For a harness that runs tokens: whether the commands it runs are kept
    /// from reading the key (FR-069, ADR 0024 item 9); nil for one that runs none.
    public let keyHiddenFromCommands: Evidenced<Bool>?
    /// What the runner knows of the tool's subagents (FR-221, ADR 0046 item 3).
    public let subagents: SubagentFacts

    public init(
        harness: Harness, displayName: String, runtime: HarnessRuntime, acceptedLogins: [Provider],
        acceptedTokenWireFamilies: [WireFamily], canReview: Bool, canAct: Bool, canRunCommands: Bool,
        canDisableFileAndShellTools: Bool = false, allowsBestEffortIsolation: Bool = false, hasImageTool: Bool = false, tool: HarnessTool?,
        keyHiddenFromCommands: Evidenced<Bool>? = nil, subagents: SubagentFacts = .unknown
    ) {
        self.harness = harness
        self.displayName = displayName
        self.runtime = runtime
        self.acceptedLogins = acceptedLogins
        self.acceptedTokenWireFamilies = acceptedTokenWireFamilies
        self.canReview = canReview
        self.canAct = canAct
        self.canRunCommands = canRunCommands
        self.canDisableFileAndShellTools = canDisableFileAndShellTools
        self.allowsBestEffortIsolation = allowsBestEffortIsolation
        self.hasImageTool = hasImageTool
        self.tool = tool
        self.keyHiddenFromCommands = keyHiddenFromCommands
        self.subagents = subagents
    }

    /// How the reference runner isolates a mention reply or a recommendation
    /// on it (FR-131): verified, best-effort, or not at all.
    public var replyIsolation: ReplyIsolation {
        if canDisableFileAndShellTools { return .verified }
        return allowsBestEffortIsolation ? .bestEffort : .none
    }
}

/// Whether the runner's usage reading includes every subagent's usage
/// (`subagent_usage_read`, FR-221).
public enum SubagentUsageRead: String, Equatable, Sendable {
    case yes = "true"
    case no = "false"
    case unknown
}

/// The way the runner turns a tool's subagents off (`subagent_off`, FR-221).
public enum SubagentOffWay: String, Equatable, Sendable {
    /// No way is known.
    case noneKnown = "none"
    /// A deny rule for the `subagent` action in the build agent's inline
    /// configuration (opencode).
    case buildAgentDenyRule = "build_agent_deny_rule"
}

/// A harness's two subagent facts (FR-221, ADR 0046 item 3), each with its
/// evidence and the tool version it was checked or read on, nil when it was
/// never checked.
public struct SubagentFacts: Equatable, Sendable {
    public let usageRead: Evidenced<SubagentUsageRead>
    public let usageReadVersion: String?
    public let off: Evidenced<SubagentOffWay>
    public let offVersion: String?

    public init(
        usageRead: Evidenced<SubagentUsageRead>, usageReadVersion: String?, off: Evidenced<SubagentOffWay>,
        offVersion: String?
    ) {
        self.usageRead = usageRead
        self.usageReadVersion = usageReadVersion
        self.off = off
        self.offVersion = offVersion
    }

    /// Nothing known: no reading of subagents' usage and no way to turn them off.
    public static let unknown = SubagentFacts(
        usageRead: Evidenced(.unknown, .unverified), usageReadVersion: nil, off: Evidenced(.noneKnown, .unverified),
        offVersion: nil)
}

/// How a mention reply or a recommendation run is isolated (FR-131).
public enum ReplyIsolation: Equatable, Sendable {
    /// File, shell and MCP tools, hooks and plugins are off, with recorded evidence.
    case verified
    /// What the tool itself offers, which the owner accepted on 2026-12-03
    /// for every shipping harness: read-only flags on Claude Code, Codex,
    /// opencode and Grok (plan mode, which answered one maintainer run), none on
    /// Antigravity, which runs with full tools. Not verified.
    case bestEffort
    /// The runner takes no mention or recommendation on it.
    case none
}"""


def swift_strings(values):
    return "[" + ", ".join(swift_string(value) for value in values) + "]"


def swift_optional_strings(values):
    return "nil" if values is None else swift_strings(values)


def swift_evidenced(value, descriptor, fact):
    """`Evidenced(value, .level)`, with the level the fact's source gives."""
    level = EVIDENCE[descriptor["sources"][fact]["evidence"]]
    return "Evidenced(" + value + ", ." + level + ")"


def swift_url(address):
    return "URL(string: " + swift_string(address) + ")!"


def swift_bool(value):
    return "true" if value else "false"


def swift_cases(values):
    return "[" + ", ".join("." + case_name(value) for value in values) + "]"


def swift_call(name, fields):
    """`name(label: value, ...)` over one line per field, indented under a property."""
    inner = ",\n".join(f"                {label}: {value}" for label, value in fields)
    return f"{name}(\n{inner})"


def provider_swift(descriptor):
    api = descriptor.get("api")
    fields = [("provider", "." + case_name(descriptor["provider"])),
              ("displayName", swift_string(descriptor["display_name"])),
              ("runsWork", swift_bool(descriptor["runs_work"])),
              ("singleLogin", swift_bool(descriptor["single_login"]))]
    if api is None:
        return swift_call("ProviderDescriptor", fields + [("api", "nil")])
    auth = api["auth"]
    scheme = "nil" if auth["scheme"] is None else swift_string(auth["scheme"])
    authentication = "TokenAuthentication(header: " + swift_string(auth["header"]) + ", scheme: " + scheme + ")"
    headers = "[" + (", ".join(swift_string(name) + ": " + swift_string(value)
                               for name, value in api["request_headers"].items()) or ":") + "]"
    api_fields = [
        ("baseURL", swift_evidenced(swift_url(api["base_url"]), descriptor, "api.base_url")),
        ("authentication", swift_evidenced(authentication, descriptor, "api.auth")),
        ("validityMethod", swift_evidenced(swift_string(api["validity_method"]), descriptor, "api.validity_method")),
        ("validityPath", swift_evidenced(swift_string(api["validity_path"]), descriptor, "api.validity_path")),
        ("requestHeaders", swift_evidenced(headers, descriptor, "api.request_headers")),
        ("responseHeaders", swift_evidenced(swift_strings(api["response_headers"]), descriptor, "api.response_headers")),
        ("reader", "." + case_name(api["reader"])),
    ]
    if "wire_families" in api:
        rules = ",\n".join("                    " + outcome_rule_swift(rule) for rule in api["http_outcomes"])
        api_fields += [
            ("wireFamilies", swift_evidenced(swift_cases(api["wire_families"]), descriptor, "api.wire_families")),
            ("chatBaseURL", swift_evidenced(swift_url(api["chat_base_url"]), descriptor, "api.chat_base_url")),
            ("httpOutcomes", swift_evidenced("[\n" + rules + ",\n                ]" if rules else "[]",
                                             descriptor, "api.http_outcomes")),
        ]
    else:
        api_fields += [("wireFamilies", "nil"), ("chatBaseURL", "nil"), ("httpOutcomes", "nil")]
    api_text = "ProviderAPI(" + ", ".join(f"{label}: {value}" for label, value in api_fields) + ")"
    return swift_call("ProviderDescriptor", fields + [("api", api_text)])


def outcome_rule_swift(rule):
    """One api.http_outcomes rule as an HTTPOutcomeRule."""
    if rule["outcome"] == "limit":
        outcome = ".limit(." + case_name(rule["window"]) + ")"
    else:
        outcome = "." + case_name(rule["outcome"])
    header = "nil" if rule.get("header") is None else swift_string(rule["header"])
    return (f"HTTPOutcomeRule(status: {rule['status']}, errorCodes: {swift_strings(rule.get('error_code', []))}, "
            f"header: {header}, outcome: {outcome}, replyFile: {swift_string(rule['reply'])}, "
            f"basis: .{case_name(rule['basis'])})")


def harness_swift(descriptor):
    accepts = descriptor["accepts"]
    fields = [("harness", "." + case_name(descriptor["harness"])),
              ("displayName", swift_string(descriptor["display_name"])),
              ("runtime", "." + case_name(descriptor["runtime"])),
              ("acceptedLogins", swift_cases(accepts["logins"])),
              ("acceptedTokenWireFamilies", swift_cases(accepts["api_token_wire_families"])),
              ("canReview", swift_bool(descriptor["can_review"])),
              ("canAct", swift_bool(descriptor["can_act"])),
              ("canRunCommands", swift_bool(descriptor["can_run_commands"])),
              ("canDisableFileAndShellTools", swift_bool(descriptor["can_disable_file_and_shell_tools"])),
              ("allowsBestEffortIsolation", swift_bool(descriptor["best_effort_isolation"])),
              ("hasImageTool", swift_bool(descriptor["has_image_tool"]))]
    tool = descriptor.get("tool")
    if tool is None:
        return swift_call("HarnessDescriptor", fields + [("tool", "nil"), key_hidden_swift(descriptor),
                                                         subagents_swift(descriptor)])
    status = tool["status"]
    if status["reading"] == "json_field":
        reading = ".jsonField(" + swift_string(status["field"]) + ")"
    elif status["reading"] == "signed_out_text":
        reading = ".signedOutText(" + swift_string(status["text"]) + ")"
    else:
        reading = ".testPrompt"
    status_text = "StatusCheck(arguments: " + swift_optional_strings(status["arguments"]) + ", reading: " + reading + ")"
    sign_in = tool["sign_in"]
    sign_in_fields = [
        ("arguments", swift_optional_strings(sign_in["arguments"])),
        ("opensBrowserItself", "." + sign_in["opens_browser_itself"]),
        ("readsFromTerminal", "." + sign_in["reads_from_terminal"]),
    ]
    if "set_environment" in sign_in:
        sign_in_fields.append((
            "setEnvironment",
            "[" + ", ".join(f"{swift_string(name)}: {swift_string(value)}"
                            for name, value in sorted(sign_in["set_environment"].items())) + "]",
        ))
    if "url_hosts" in sign_in:
        sign_in_fields.append(("urlHosts", swift_strings(sign_in["url_hosts"])))
    if "acp_auth_methods" in sign_in:
        sign_in_fields.append(("acpAuthMethods", swift_strings(sign_in["acp_auth_methods"])))
    if "acp_fallback_arguments" in sign_in:
        sign_in_fields.append(("acpFallbackArguments", swift_strings(sign_in["acp_fallback_arguments"])))
    sign_in_text = "SignIn(" + ", ".join(f"{label}: {value}" for label, value in sign_in_fields) + ")"
    installer = tool["installer"]
    if installer is None:
        installer_text = "nil"
    else:
        if installer["kind"] == "script":
            kind = ".script(shell: " + swift_string(installer["shell"]) + ")"
        elif installer["kind"] == "binary":
            kind = (".binary(binaryURL: " + swift_string(installer["binary_url"])
                    + ", installFolder: " + swift_string(installer["install_folder"])
                    + ", signingTeam: " + swift_string(installer["signing_team"])
                    + ", manualScript: " + swift_url(installer["manual_script"]) + ")")
        else:
            kind = ".archive(program: " + swift_string(installer["program"]) + ")"
        installer_text = ("Installer(kind: " + kind + ", url: " + swift_url(installer["url"])
                          + ", allowedHosts: " + swift_strings(installer["allowed_hosts"]) + ")")
    variable = tool["account_folder_variable"]
    tool_fields = [
        ("name", swift_string(tool["name"])),
        ("accountFolderVariable", swift_evidenced("nil" if variable is None else swift_string(variable),
                                                  descriptor, "tool.account_folder_variable")),
        ("version", swift_evidenced(swift_strings(tool["version_arguments"]), descriptor, "tool.version_arguments")),
        ("status", swift_evidenced(status_text, descriptor, "tool.status")),
        ("signIn", swift_evidenced(sign_in_text, descriptor, "tool.sign_in")),
        ("installer", swift_evidenced(installer_text, descriptor, "tool.installer")),
        ("environment", swift_evidenced(swift_strings(tool["environment"]), descriptor, "tool.environment")),
        ("extraSearchFolders", swift_evidenced(swift_strings(tool["extra_search_folders"]), descriptor,
                                               "tool.extra_search_folders")),
        ("keyVariable", "nil" if "key_variable" not in tool
         else swift_evidenced(swift_string(tool["key_variable"]), descriptor, "tool.key_variable")),
        ("setEnvironment", "nil" if "set_environment" not in tool
         else swift_evidenced("[" + ", ".join(f"{swift_string(name)}: {swift_string(value)}"
                                              for name, value in sorted(tool["set_environment"].items())) + "]",
                              descriptor, "tool.set_environment")),
        ("accountSetEnvironment", "nil" if "account_set_environment" not in tool
         else swift_evidenced("[" + ", ".join(f"{swift_string(name)}: {swift_string(value)}"
                                              for name, value in sorted(tool["account_set_environment"].items())) + "]",
                              descriptor, "tool.account_set_environment")),
        ("accountSocketVariable", "nil" if "account_socket_variable" not in tool
         else swift_evidenced(swift_string(tool["account_socket_variable"]), descriptor,
                              "tool.account_socket_variable")),
        ("accountHomePassthrough", "nil" if "account_home_passthrough" not in tool
         else swift_evidenced("[" + ", ".join(f"{swift_string(name)}: {swift_string(value)}"
                                              for name, value in sorted(tool["account_home_passthrough"].items())) + "]",
                              descriptor, "tool.account_home_passthrough")),
    ]
    tool_text = "HarnessTool(" + ", ".join(f"{label}: {value}" for label, value in tool_fields) + ")"
    return swift_call("HarnessDescriptor", fields + [("tool", tool_text), key_hidden_swift(descriptor),
                                                     subagents_swift(descriptor)])


SUBAGENT_USAGE_CASES = {"true": "yes", "false": "no", "unknown": "unknown"}
SUBAGENT_OFF_CASES = {"none": "noneKnown", "build_agent_deny_rule": "buildAgentDenyRule"}


def subagents_swift(descriptor):
    """The two subagent facts (FR-221) as SubagentFacts."""
    usage, off = descriptor["subagent_usage_read"], descriptor["subagent_off"]

    def version(value):
        return "nil" if value is None else swift_string(value)
    text = ("SubagentFacts(usageRead: "
            + swift_evidenced("." + SUBAGENT_USAGE_CASES[usage["value"]], descriptor, "subagent_usage_read")
            + ", usageReadVersion: " + version(usage["tool_version"])
            + ", off: " + swift_evidenced("." + SUBAGENT_OFF_CASES[off["way"]], descriptor, "subagent_off")
            + ", offVersion: " + version(off["tool_version"]) + ")")
    return ("subagents", text)


def key_hidden_swift(descriptor):
    if "key_hidden_from_commands" not in descriptor:
        return ("keyHiddenFromCommands", "nil")
    return ("keyHiddenFromCommands", swift_evidenced(swift_bool(descriptor["key_hidden_from_commands"]), descriptor,
                                                     "key_hidden_from_commands"))


def build_commands_swift(harnesses):
    """One command grammar on both sides of the wire (FR-216, FR-217)."""
    rules = json.loads((ROOT / "api/contract/build_commands.json").read_text(encoding="utf-8"))
    subs = ", ".join(f"{swift_string(key)}: {swift_strings(values)}"
                     for key, values in rules["allowed_subcommands"].items())
    versions = []
    for key, descriptor in harnesses.items():
        policy = descriptor["build_commands"]
        version = policy["tool_version"]
        rendering = {"claude_code": "claude_bash", "codex": "workspace_write"}.get(key)
        if policy["rendering"] == "none":
            continue
        if (policy["rendering"] != rendering or not version or not policy["network_blocked"]
                or descriptor["sources"]["build_commands"]["evidence"] != "probe"):
            raise Problem(f"{key}: build commands require a matching sandbox probe and tool version")
        # Match the whole --version line, including the CLI's identity.
        line = {"claude_bash": f"{version} (Claude Code)", "workspace_write": f"codex-cli {version}"}[rendering]
        versions.append(f".{case_name(key)}: {swift_string(line)}")
    return f"""/// api/contract/build_commands.json and the verified harness versions (FR-216, FR-217).
public enum ProjectCommandRules {{
    public static let maximumEntries = {rules['max_entries']}
    public static let maximumLength = {rules['max_length']}
    public static let entryPattern = {swift_string(rules['entry_pattern'])}
    public static let versionSuffixPattern = {swift_string(rules['version_suffix_pattern'])}
    public static let refusedPrograms: Set<String> = {swift_strings(rules['refused_programs'])}
    public static let allowedSubcommands: [String: [String]] = [{subs}]
    public static let verifiedVersions: [Harness: String] = [{", ".join(versions) or ":"}]
}}"""


def descriptor_blocks(descriptors):
    """The descriptors as Swift: the closed Harness, HarnessRuntime, WireFamily
    and TokenReaderKind enums, and `descriptor` on Provider and Harness."""
    providers, harnesses = descriptors["providers"], descriptors["harnesses"]
    harness_names = list(harnesses)
    provider_rows = [(name, provider_swift(providers[name])) for name in descriptors["registry_order"]]
    harness_rows = [(name, harness_swift(harnesses[name])) for name in harness_names]
    return [
        build_commands_swift(harnesses),
        enum_block("Harness", harness_names,
                   "api/contract/harnesses/: what carries out the work on a credential (ADR 0022).",
                   extra=switch_property("descriptor: HarnessDescriptor",
                                         "The harness's descriptor (harnesses/<id>.json).", harness_rows)),
        enum_block("HarnessRuntime", descriptors["runtimes"],
                   "How a harness carries out a run: the provider's command-line tool, or Leverage's own loop "
                   "(harnesses.schema.json `runtime`)."),
        enum_block("WireFamily", descriptors["wire_families"],
                   "A provider API's request and reply format (providers.schema.json `wire_family`)."),
        enum_block("TokenReaderKind", descriptors["readers"],
                   "Which typed reader reads a token's validity reply (providers.schema.json `reader`)."),
        DESCRIPTOR_TYPES,
        "/// Provider descriptors from api/contract/providers/.\nextension Provider {\n"
        + switch_property("descriptor: ProviderDescriptor", "The provider's descriptor (providers/<id>.json).",
                          provider_rows) + "\n}",
    ]


def stand_in_providers(descriptors):
    """The JSON copy the stand-ins read: each provider's kind and validity
    request, and each tool's harness, login provider and account variable,
    and for a harness that runs only tokens its key variable."""
    providers = {}
    for name in descriptors["registry_order"]:
        descriptor = descriptors["providers"][name]
        api = descriptor.get("api")
        if api is None:
            providers[name] = {"kind": "login"}
            continue
        providers[name] = {
            "kind": "api_token",
            "endpoint": urllib.parse.urlsplit(api["base_url"]).path + api["validity_path"],
            "auth_header": api["auth"]["header"].lower(),
            "auth_scheme": api["auth"]["scheme"],
            "request_headers": api["request_headers"],
            "response_headers": api["response_headers"],
        }
    tools = {}
    for name, harness in descriptors["harnesses"].items():
        tool = harness.get("tool")
        if tool is None:
            continue
        for login in harness["accepts"]["logins"]:
            entry = {"harness": name, "provider": login,
                     "account_variable": tool["account_folder_variable"]}
            if tool.get("account_set_environment"):
                entry["account_set_environment"] = dict(sorted(tool["account_set_environment"].items()))
            tools[tool["name"]] = entry
        # A harness that runs tokens has no login provider; its stand-in
        # checks the key variable the runner sets (FR-069).
        if tool.get("key_variable") and not harness["accepts"]["logins"]:
            tools[tool["name"]] = {"harness": name, "provider": None,
                                   "account_variable": tool["account_folder_variable"],
                                   "key_variable": tool["key_variable"]}
    document = {
        "generated": "By scripts/generate_swift_contract.py from api/contract/providers/ and "
                     "api/contract/harnesses/. Do not edit: change the contract and run the script.",
        "providers": providers,
        "tools": dict(sorted(tools.items())),
    }
    return json.dumps(document, indent=2, ensure_ascii=False) + "\n"


def resolve_references(node, document, chain=()):
    """Expand local OpenAPI references, including nested schema alternatives."""
    if isinstance(node, list):
        return [resolve_references(item, document, chain) for item in node]
    if not isinstance(node, dict):
        return node
    fields = {key: resolve_references(value, document, chain)
              for key, value in node.items() if key != "$ref"}
    if "$ref" not in node:
        return fields
    reference = node["$ref"]
    if not reference.startswith("#/") or reference in chain:
        raise Problem(f"openapi.json: cannot resolve {reference!r} inline")
    target = document
    for part in reference[2:].split("/"):
        target = target[part.replace("~1", "/").replace("~0", "~")]
    resolved = resolve_references(target, document, (*chain, reference))
    if resolved.keys() & fields.keys():
        # JSON Schema applies both keywords when a reference has siblings.
        return {"allOf": [resolved, fields]}
    return resolved | fields


SWITCH = "x-leverage-switch"
SWITCH_DESCRIPTION = "x-leverage-switch-description"
SWITCH_REQUESTS = "x-leverage-switch-requests"


def switched(node, on):
    """The schema as an agent sees it with the API's agent actions switch
    off or on (FR-210): while off, a property marked x-leverage-switch is
    left out, so the schema is what it was before the switch existed; while
    on, x-leverage-switch-description replaces the description. No
    x-leverage-switch marker is kept; x-leverage-switch-requests, which
    tells the API's own request check to keep a property while off, does
    not change what an agent sees."""
    if isinstance(node, list):
        return [switched(item, on) for item in node]
    if not isinstance(node, dict):
        return node
    replaced = on and SWITCH_DESCRIPTION in node
    fields = {}
    for key, value in node.items():
        if key == SWITCH or key == SWITCH_REQUESTS or (key == "description" and replaced):
            continue
        if key == SWITCH_DESCRIPTION:
            if on:
                fields["description"] = value
            continue
        if key == "properties" and not on and isinstance(value, dict):
            value = {name: schema for name, schema in value.items()
                     if not (isinstance(schema, dict) and schema.get(SWITCH))}
        fields[key] = switched(value, on)
    if not on and isinstance(fields.get("properties"), dict) and "required" in fields:
        fields["required"] = [name for name in fields["required"] if name in fields["properties"]]
    return fields


def tool_input_schema(openapi, path, operation, on=False):
    path_item = openapi["paths"][path]
    parameters = {}
    required = []
    for entry in path_item.get("parameters", []) + operation.get("parameters", []):
        parameter = resolve_references(entry, openapi)
        if parameter["in"] in ("path", "query"):
            name = parameter["name"]
            parameters[name] = parameter["schema"]
            if parameter.get("required", False):
                required.append(name)

    body = operation.get("requestBody", {})
    if body.get(SWITCH) and not on:
        body = {}
    body = switched(resolve_references(body, openapi), on)
    schema = body["content"]["application/json"]["schema"] if body else {
        "type": "object", "additionalProperties": False}
    if schema.get("type") != "object":
        raise Problem(f"openapi.json: {operation['operationId']} has a non-object request body")
    body_properties = schema.pop("properties", {})
    if parameters.keys() & body_properties.keys():
        raise Problem(f"openapi.json: {operation['operationId']} shares a parameter and body field")
    # Body examples alone do not represent complete tool arguments.
    if parameters:
        schema.pop("examples", None)
    schema["properties"] = parameters | body_properties
    schema["required"] = [*required, *schema.get("required", [])]
    return schema


def swift_string(value):
    # JSON's short escapes for these control characters differ from Swift's.
    encoded = json.dumps(value, ensure_ascii=False)
    return re.sub(r'\\(?:\\|u([0-9a-f]{4})|([bf]))',
                  lambda match: (match[0] if match[0] == r"\\"
                                 else r"\u{" + (match[1] or {"b": "8", "f": "c"}[match[2]]) + "}"),
                  encoded)


def tool_rows(registry, openapi, roles, gated):
    """The tool declarations of the agent operations, in registry order:
    the gated ones (marked `x-leverage-gated` in the interface schema) when
    `gated`, and the others otherwise."""
    lines = []
    for entry in registry["operations"]:
        if entry["tag"] != "agent":
            continue
        tool_id, method, path = entry["operation_id"], entry["method"].lower(), entry["path"]
        operation = openapi["paths"][path][method]
        if operation["operationId"] != tool_id:
            raise Problem(f"openapi.json: {method.upper()} {path} does not name {tool_id}")
        mark = operation.get("x-leverage-gated")
        if mark is not None and not (isinstance(mark, str) and re.fullmatch(r"LEVERAGE_[A-Z_]+", mark)):
            raise Problem(f"openapi.json: {tool_id}'s x-leverage-gated names no LEVERAGE_ setting")
        if (mark is not None) != gated:
            continue
        tool_roles = ", ".join(f".{case_name(role['role'])}" for role in roles["roles"]
                               if tool_id in role["operations"])
        if not tool_roles:
            raise Problem(f"roles.json: no role lists {tool_id}")
        schema, switched_on = (json.dumps(tool_input_schema(openapi, path, operation, on), separators=(",", ":"),
                                          ensure_ascii=False) for on in (False, True))
        extra = f", agentActionsInputSchema: {swift_string(switched_on)}" if switched_on != schema else ""
        lines.append(f"        .init(id: {swift_string(tool_id)}, method: .{method}, "
                     f"path: {swift_string(path)}, summary: {swift_string(operation['summary'])}, "
                     f"inputSchema: {swift_string(schema)}, roles: [{tool_roles}]{extra}),")
    return lines


def generate_tools(registry, openapi, roles):
    lines = ["""\
// Generated by scripts/generate_swift_contract.py from
// api/contract/registry.json, api/contract/openapi.json and api/contract/roles.json.
// Do not edit: change the contract and run
//   python3 -I scripts/generate_swift_contract.py
// CI fails when this file differs from a fresh run (rule AR-002).

public struct AgentTool: Sendable {
    public let id: String
    public let method: HTTPMethod
    public let path: String
    public let summary: String
    public let inputSchema: String
    public let roles: [SeatRole]
    /// The input schema while the API's agent actions switch is on, when
    /// it differs (FR-210); `inputSchema` is the schema while it is off.
    public var agentActionsInputSchema: String? = nil
}

public enum AgentTools {
    public static let all: [AgentTool] = ["""]
    lines += tool_rows(registry, openapi, roles, gated=False)
    lines += ["    ]", "}", ""]
    lines += role_facts(roles)
    return "\n".join(lines)


def generate_gated_tools(registry, openapi, roles):
    lines = ["""\
// Generated by scripts/generate_swift_contract.py from
// api/contract/registry.json, api/contract/openapi.json and api/contract/roles.json.
// Do not edit: change the contract and run
//   python3 -I scripts/generate_swift_contract.py
// CI fails when this file differs from a fresh run (rule AR-002).

/// The agent operations the interface schema marks `x-leverage-gated`:
/// calls behind a server setting that is off by default. The MCP server
/// lists one only while the join instructions name it in
/// `gated_operations`, so its catalog is unchanged while the setting is off.
public enum GatedAgentTools {
    public static let all: [AgentTool] = ["""]
    lines += tool_rows(registry, openapi, roles, gated=True)
    lines += ["    ]", "}", ""]
    return "\n".join(lines)


DECIMAL = re.compile(r"^(0|[1-9][0-9]*)(\.[0-9]{1,6})?$")


def token_models_swift(entry, descriptor, where_provider):
    """One token provider's snapshot as TokenProviderModels (FR-070, ADR 0024
    item 14). Refuses a provider whose descriptor names no wire family, and a
    model without its vendor, tools, context window or price."""
    name = entry["provider"]
    if not (descriptor.get("api") or {}).get("wire_families"):
        raise Problem(f"models.json: {name} is a token provider whose descriptor names no wire families, so no "
                      "model of it runs (ADR 0024 item 5)")

    def decimal(value, where):
        if value is None:
            return "nil"
        if not isinstance(value, str) or not DECIMAL.match(value):
            raise Problem(f"models.json: {where}: {value!r} is not a price in US dollars per million tokens")
        return f"Decimal(string: {swift_string(value)})!"

    def rates(prices, where):
        return (f"input: {decimal(prices['input'], where)}, output: {decimal(prices['output'], where)}, "
                f"cacheRead: {decimal(prices['cache_read'], where)}, "
                f"cacheWrite: {decimal(prices['cache_write'], where)}")

    lines = ["        TokenProviderModels(", f"            provider: .{case_name(name)},"]
    if not entry["models"]:
        return lines + ["            models: []),"]
    lines.append("            models: [")
    for model in entry["models"]:
        where = f"{name} {model.get('id')}"
        for key in ("vendor", "supports_tools", "context_window", "price"):
            if key not in model:
                raise Problem(f"models.json: {where}: a token model states {key} (FR-070)")
        if not isinstance(model["supports_tools"], bool):
            raise Problem(f"models.json: {where}: supports_tools is true or false")
        if not isinstance(model["context_window"], int) or model["context_window"] < 1:
            raise Problem(f"models.json: {where}: context_window is a whole number of tokens")
        price = model["price"]
        long_prompt = price["long_prompt"]
        if long_prompt is None:
            long_text = "nil"
        else:
            long_text = (f"CatalogLongPromptPrice(fromPromptTokens: {int(long_prompt['from_prompt_tokens'])}, "
                         f"{rates(long_prompt, where + ' long_prompt')})")
        lines += [
            "                CatalogTokenModel(",
            f"                    id: {swift_string(model['id'])}, {where_provider(model, where)},",
            f"                    vendor: {swift_string(model['vendor'])}, "
            f"supportsTools: {swift_bool(model['supports_tools'])}, contextWindow: {model['context_window']},",
            f"                    price: CatalogPrice(",
            f"                        {rates(price, where + ' price')},",
            f"                        longPrompt: {long_text},",
            f"                        {where_provider(price, where + ' price')})),",
        ]
    return lines + ["            ]),"]


def generate_models(models, registry, descriptors=None):
    """ModelCatalog.swift: the model catalog for the Mac (UX-4): the login
    providers' models, and the token providers' priced snapshots (FR-070)."""
    logins = {entry["provider"] for entry in registry["credential_providers"] if entry["kind"] == "login"}
    tokens = {entry["provider"] for entry in registry["credential_providers"] if entry["kind"] == "api_token"}
    provider_files = (descriptors or {}).get("providers", {})

    def evidence(fact, where):
        level = fact["evidence"]
        if level not in EVIDENCE or level not in models["evidence_levels"]:
            raise Problem(f"models.json: {where}: evidence {level!r} is not a catalog evidence level")
        return f".{EVIDENCE[level]}"

    def fact_fields(fact, where):
        return (f"evidence: {evidence(fact, where)}, source: {swift_string(fact['source'])}, "
                f"checkedOn: {swift_string(fact['checked_on'])}")

    def strings(values):
        return "[" + ", ".join(swift_string(value) for value in values) + "]"

    lines = ["""\
// Generated by scripts/generate_swift_contract.py from
// api/contract/models.json, registry.json and providers/.
// Do not edit: change the contract and run
//   python3 -I scripts/generate_swift_contract.py
// CI fails when this file differs from a fresh run (rule AR-002).

import Foundation

/// A fact of the model catalog, with how it is known (contract decision UX-4).
public struct CatalogFact<Value: Equatable & Sendable>: Equatable, Sendable {
    public let value: Value
    public let evidence: Evidence
    /// A vendor page's address, or a file in the repository for a probe or a help reading.
    public let source: String
    public let checkedOn: String
}

/// The efforts a model accepts, as its vendor's documentation names them.
public struct CatalogEfforts: Equatable, Sendable {
    /// Empty when the documentation says the model takes no effort.
    public let values: [String]
    public let evidence: Evidence
    public let source: String
    public let checkedOn: String
}

/// One model of a provider's tool (UX-4, UX-6b).
public struct CatalogModel: Equatable, Sendable {
    /// The exact name the tool accepts.
    public let id: String
    public let evidence: Evidence
    public let source: String
    public let checkedOn: String
    /// The oldest tool version that accepts the model; nil where no source states one.
    public let minToolVersion: String?
    /// Nil when not known: the effort is then only the tool's default.
    public let efforts: CatalogEfforts?
}

/// One login provider's models.
public struct ProviderModels: Equatable, Sendable {
    public let provider: Provider
    /// Whether the reference runner's driver passes an effort to the tool (UX-15).
    public let nativeEffort: CatalogFact<Bool>
    /// The model the tool names as its default; nil where nothing evidences one.
    public let defaultModel: CatalogFact<String>?
    /// In drop-down order, after "The tool's default".
    public let models: [CatalogModel]

    public func model(_ id: String) -> CatalogModel? { models.first { $0.id == id } }

    /// The efforts `model` accepts; none for the tool's default (`""`, UX-6) or an unlisted model.
    public func efforts(for model: String) -> [String] {
        model.isEmpty ? [] : (self.model(model)?.efforts?.values ?? [])
    }
}

/// The prices of one kind of request, in US dollars per million tokens.
public struct CatalogRates: Equatable, Sendable {
    /// Input not read from a cache.
    public let input: Decimal
    /// Output, reasoning included.
    public let output: Decimal
    /// Input read from the prompt cache.
    public let cacheRead: Decimal
    /// Input written to the prompt cache; nil where the vendor states no
    /// price for a write, and written tokens then count at `input`.
    public let cacheWrite: Decimal?
}

/// The prices of a request whose prompt (input, cache reads and cache
/// writes) has at least `fromPromptTokens` tokens; they apply to the whole request.
public struct CatalogLongPromptPrice: Equatable, Sendable {
    public let fromPromptTokens: Int
    public let rates: CatalogRates

    public init(fromPromptTokens: Int, input: Decimal, output: Decimal, cacheRead: Decimal, cacheWrite: Decimal?) {
        self.fromPromptTokens = fromPromptTokens
        self.rates = CatalogRates(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
    }
}

/// A token model's price from its vendor's pricing page (FR-070, FR-077).
public struct CatalogPrice: Equatable, Sendable {
    public let rates: CatalogRates
    /// Nil where the page names no long-prompt tier.
    public let longPrompt: CatalogLongPromptPrice?
    public let evidence: Evidence
    public let source: String
    public let checkedOn: String

    public init(
        input: Decimal, output: Decimal, cacheRead: Decimal, cacheWrite: Decimal?, longPrompt: CatalogLongPromptPrice?,
        evidence: Evidence, source: String, checkedOn: String
    ) {
        self.rates = CatalogRates(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
        self.longPrompt = longPrompt
        self.evidence = evidence
        self.source = source
        self.checkedOn = checkedOn
    }

    /// The rates of one request whose prompt has `promptTokens` tokens.
    public func rates(promptTokens: Int) -> CatalogRates {
        guard let longPrompt, promptTokens >= longPrompt.fromPromptTokens else { return rates }
        return longPrompt.rates
    }
}

/// One model a token provider's chat endpoint serves (FR-070).
public struct CatalogTokenModel: Equatable, Sendable {
    /// The exact name the chat endpoint accepts.
    public let id: String
    public let evidence: Evidence
    public let source: String
    public let checkedOn: String
    /// Who makes the model; an aggregator's models have other vendors (FR-075).
    public let vendor: String
    /// A model that does not support tools is never a seat's model.
    public let supportsTools: Bool
    public let contextWindow: Int
    public let price: CatalogPrice
}

/// One token provider's dated model snapshot.
public struct TokenProviderModels: Equatable, Sendable {
    public let provider: Provider
    /// In drop-down order.
    public let models: [CatalogTokenModel]

    public func model(_ id: String) -> CatalogTokenModel? { models.first { $0.id == id } }
}

/// The contract's model catalog (api/contract/models.json): the one list the
/// app offers and the server accepts (UX-4, UX-7, FR-070).
public enum ModelCatalog {
    /// A login provider's models; nil for a token provider.
    public static func entry(for provider: Provider) -> ProviderModels? {
        providers.first { $0.provider == provider }
    }

    /// A token provider's snapshot; nil for a login provider or a token
    /// provider with none.
    public static func tokenEntry(for provider: Provider) -> TokenProviderModels? {
        tokenProviders.first { $0.provider == provider }
    }

    /// The login providers' models.
    public static let providers: [ProviderModels] = ["""]
    seen = set()
    token_lines = []
    for entry in models["providers"]:
        name = entry["provider"]
        if name in seen:
            raise Problem(f"models.json: {name} is listed twice")
        seen.add(name)
        if name in tokens and name in provider_files:
            token_lines += token_models_swift(entry, provider_files[name], fact_fields)
            continue
        if name not in logins:
            raise Problem(f"models.json: {name} is not a login provider, nor a token provider with a descriptor")
        native = entry["native_effort"]
        lines.append("        ProviderModels(")
        lines.append(f"            provider: .{case_name(name)},")
        lines.append(f"            nativeEffort: CatalogFact(value: {'true' if native['value'] else 'false'}, "
                     f"{fact_fields(native, name + ' native_effort')}),")
        default = entry["default_model"]
        if default is None:
            lines.append("            defaultModel: nil,")
        else:
            lines.append(f"            defaultModel: CatalogFact(value: {swift_string(default['value'])}, "
                         f"{fact_fields(default, name + ' default_model')}),")
        if not entry["models"]:
            lines.append("            models: []),")
            continue
        lines.append("            models: [")
        for model in entry["models"]:
            where = f"{name} {model['id']}"
            minimum = "nil" if model["min_tool_version"] is None else swift_string(model["min_tool_version"])
            efforts = model["efforts"]
            if efforts is None:
                efforts_text = "nil"
            else:
                efforts_text = (f"CatalogEfforts(values: {strings(efforts['values'])}, "
                                f"{fact_fields(efforts, where + ' efforts')})")
            lines.append("                CatalogModel(")
            lines.append(f"                    id: {swift_string(model['id'])}, {fact_fields(model, where)},")
            lines.append(f"                    minToolVersion: {minimum},")
            lines.append(f"                    efforts: {efforts_text}),")
        lines.append("            ]),")
    lines += ["    ]", "", "    /// The token providers' priced snapshots (FR-070).",
              "    public static let tokenProviders: [TokenProviderModels] = ["]
    lines += token_lines
    lines += ["    ]", "}", ""]
    return "\n".join(lines)


def role_facts(roles):
    """The roles each seat role acts as, whether it gets a role file and
    the rules its job material carries instead, from roles.json (contract
    decisions GA-1, GA-2, GA-7)."""
    seat_roles = [role["role"] for role in roles["roles"]]
    for role in roles["roles"]:
        unknown = [name for name in role["acts_as"] if name not in seat_roles]
        if unknown:
            raise Problem(f"roles.json: {role['role']} acts as {', '.join(unknown)}, not a role")
        if not isinstance(role["role_file"], bool):
            raise Problem(f"roles.json: {role['role']}'s role_file is not true or false")
    acts_as = [(role["role"], "[" + ", ".join(f".{case_name(name)}" for name in role["acts_as"]) + "]")
               for role in roles["roles"]]
    role_file = [(role["role"], "true" if role["role_file"] else "false") for role in roles["roles"]]
    for role in roles["roles"]:
        rules = role.get("job_rules")
        if not isinstance(rules, list) or not all(isinstance(rule, str) and rule for rule in rules):
            raise Problem(f"roles.json: {role['role']}'s job_rules is not a list of sentences")
        if bool(rules) == role["role_file"]:
            raise Problem(f"roles.json: {role['role']} needs job_rules exactly when it has no role file")
    job_rules = [(role["role"], "[" + ", ".join(swift_string(rule) for rule in role["job_rules"]) + "]")
                 for role in roles["roles"]]
    return [
        "extension SeatRole {",
        switch_property("actsAs: [SeatRole]",
                        "The roles whose work a seat of this role does (roles.json `acts_as`).", acts_as),
        "",
        switch_property("hasRoleFile: Bool",
                        "Whether a seat of this role gets a role file (roles.json `role_file`).", role_file),
        "",
        switch_property("jobRules: [String]",
                        "The rules a job material gives a seat of this role in place of a role file "
                        "(roles.json `job_rules`, GA-7).", job_rules),
        "",
        "    /// Whether a seat of this role does the work of `role`.",
        "    public func actsAs(_ role: SeatRole) -> Bool { actsAs.contains(role) }",
        "}",
        "",
    ]


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="compare with the file and write nothing")
    parser.add_argument("--registry", type=Path, default=DEFAULT_REGISTRY)
    parser.add_argument("--openapi", type=Path, default=DEFAULT_OPENAPI)
    parser.add_argument("--hooks", type=Path, default=DEFAULT_HOOKS)
    parser.add_argument("--readers", type=Path, default=DEFAULT_READERS)
    parser.add_argument("--roles", type=Path, default=DEFAULT_ROLES)
    parser.add_argument("--models", type=Path, default=DEFAULT_MODELS)
    parser.add_argument("--providers", type=Path, default=DEFAULT_PROVIDERS)
    parser.add_argument("--harnesses", type=Path, default=DEFAULT_HARNESSES)
    parser.add_argument("--schemas", type=Path, default=DEFAULT_SCHEMAS)
    parser.add_argument("--replies", type=Path, default=DEFAULT_REPLIES,
                        help="the stand-ins' reply files, which each HTTP outcome rule names")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--stand-ins", type=Path, default=None,
                        help="the stand-ins' JSON copy; default: mac/Tests/StandIns/providers.json, "
                             "or providers.json beside --output when --output is given")
    arguments = parser.parse_args(argv)
    stand_ins = arguments.stand_ins or (
        DEFAULT_STAND_INS if arguments.output == DEFAULT_OUTPUT else arguments.output.with_name("providers.json"))
    try:
        registry = json.loads(arguments.registry.read_text(encoding="utf-8"))
        openapi = json.loads(arguments.openapi.read_text(encoding="utf-8"))
        hooks = json.loads(arguments.hooks.read_text(encoding="utf-8"))
        readers = json.loads(arguments.readers.read_text(encoding="utf-8"))
        roles = json.loads(arguments.roles.read_text(encoding="utf-8"))
        models = json.loads(arguments.models.read_text(encoding="utf-8"))
        descriptors = load_descriptors(registry, arguments.providers, arguments.harnesses, arguments.schemas,
                                       arguments.replies)
        outputs = {
            arguments.output: generate(registry, openapi, hooks, readers, descriptors),
            arguments.output.with_name("AgentTools.swift"): generate_tools(registry, openapi, roles),
            arguments.output.with_name("GatedAgentTools.swift"): generate_gated_tools(registry, openapi, roles),
            arguments.output.with_name("ModelCatalog.swift"): generate_models(models, registry, descriptors),
            stand_ins: stand_in_providers(descriptors),
        }
        for output, text in outputs.items():
            if arguments.check:
                if not output.exists():
                    raise Problem(f"{output.name} is missing: run python3 -I scripts/generate_swift_contract.py")
                if output.read_text(encoding="utf-8") != text:
                    raise Problem(f"{output.name} differs from the contract: "
                                  "run python3 -I scripts/generate_swift_contract.py and commit the result")
                print(f"{output.name} matches the contract")
            else:
                output.parent.mkdir(parents=True, exist_ok=True)
                output.write_text(text, encoding="utf-8")
                print(f"wrote {output}")
    except (OSError, ValueError, KeyError, TypeError, Problem) as error:
        print(f"generate_swift_contract: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
