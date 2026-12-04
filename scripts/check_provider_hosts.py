#!/usr/bin/env python3
"""Check that no tracked source file names a provider host outside the places
that may (PRD acceptance criterion "The network scan in continuous
integration finds no provider host", ADR 0022 and ADR 0024).

A provider's API host is a fact of its descriptor under api/contract/providers/
(`api.base_url` and `api.chat_base_url`, on the schema's host allow-list,
FR-078). Code reads it from there, through the generated contract, so a host
written into server, app, hosting or workflow code is a second source that
the descriptor no longer controls. The host list is derived from the
descriptors, never typed here, so a provider added by data alone is covered
at once.

It reads every file git tracks, as text (a file that is not UTF-8 text is
skipped), and reports each line that holds a provider host as a whole host
name (`api.openai.com`, not `api.openai.com.example.test`). Paths that may
name one are ALLOWED, each with its reason; tests, stand-ins and fixtures
name hosts on purpose to prove the routing and the guards of FR-074 and
FR-078, and documents cite them.

"Network scan" here is a scan of the tracked tree for host names. It does not
watch the network, and it does not see a host built from pieces at run time.

Tests may name a host, so a second pass guards the way they could reach one
(FR-074: no automated test reaches a real provider). The Mac's one provider
transport, `ProviderHTTP()` with no arguments, sends to the real host. In
mac/Tests it is allowed only in the files of TRANSPORT_ALLOWED, each with the
reason it sends nothing, and any other Swift test that both names a provider
host and builds a transport or a session must route each to a stand-in: every
`ProviderHTTP(...)` construction must itself receive a `standIn:` argument or
the `providerAPIBase` (LEVERAGE_PROVIDER_API_BASE) loopback override among its
own arguments, and a file that builds a `URLSession` must install
`protocolClasses` or `StubURLProtocol`. A name elsewhere in the file that only
contains `standIn` routes nothing. This is a source rule. At run time the transport enforces the same
on the Mac (ProviderHTTPTestGuard): in a test process it sends only over the
loopback override, which refuses any address but 127.0.0.1 and needs the test
token marker, or answers in memory from a `ProviderHTTP.StandIn`, and stops the
process before any other request. NOT PROVEN by this script: a request a test
sends by other means than the transport. The API server makes no provider
request (its one outbound HTTP is hosted_account.rb).

Usage: python3 -I scripts/check_provider_hosts.py [--root DIR]
Standard library and git only; exits 0 when no file outside ALLOWED names a
provider host, 1 otherwise, printing each file and line, and 2 when no host
could be read from the descriptors.
"""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlsplit

DESCRIPTORS = "api/contract/providers"
URL_FIELDS = ("base_url", "chat_base_url")

# A tracked path prefix (a folder ends in /, a file is its whole name, and
# scripts/test_ covers the scripts' self-tests) that may name a provider
# host, with the reason.
ALLOWED = {
    "api/contract/":
        "the descriptors, their schema's host allow-list, the golden traces and the recorded replies: "
        "the one home of the facts (FR-078)",
    "mac/Sources/LeverageKit/Generated/":
        "generated from the contract by scripts/generate_swift_contract.py and from the model snapshots",
    "api/test/": "Ruby tests and fixtures name hosts to prove the guards (FR-074, FR-078)",
    "mac/Tests/": "Swift tests and stand-ins name hosts to prove the routing and the guards (FR-074, FR-079)",
    "docs/": "documents cite the providers' pages and the allow-list (Markdown only; see allowed)",
    "scripts/test_": "self-tests of the scripts name hosts as test values",
    "scripts/made_up_provider_check.py":
        "adds a made-up provider to a copy of the contract and needs a host on the schema's allow-list "
        "(FR-076); the value is never read by code that ships",
    "scripts/check_provider_hosts.py": "this check",
}


# A test file that may build the production transport with no override, and
# why that sends nothing.
TRANSPORT_ALLOWED = {
    "mac/Tests/LeverageHelperTests/UsageReadTests.swift":
        "each such read has an empty MemoryTokenVault or a login reader, so no token and no request",
    "mac/Tests/LeverageHelperTests/LoginReaderTests.swift":
        "a login reader reads a tool's output; the transport is passed but never used",
    "mac/Tests/LeverageKitTests/ProviderHTTPTestGuardTests.swift":
        "proves the run-time guard refuses the transport with no stand-in; every such call runs under the "
        "guard's sendTrap, so a regression of the guard still sends nothing",
}
PRODUCTION_TRANSPORT = re.compile(r"\bProviderHTTP\(\)")
CONSTRUCTION = re.compile(r"\bProviderHTTP\(")
# What routes one ProviderHTTP construction, read in that call's own arguments.
ROUTES_TRANSPORT = re.compile(r"\bstandIn:|\bproviderAPIBase\b|\bLEVERAGE_PROVIDER_API_BASE\b")
SESSION = re.compile(r"\bURLSession\b|\buncachedSession\b")
ROUTES_SESSION = re.compile(r"\bprotocolClasses\b|\bStubURLProtocol\b")


def tracked(root):
    listing = subprocess.run(["git", "-C", str(root), "ls-files", "-z"],
                             capture_output=True, check=True).stdout
    return [name for name in listing.decode("utf-8").split("\0") if name]


def hosts_of(root):
    """The hosts the provider descriptors name, from their base addresses."""
    found = set()
    for path in sorted((root / DESCRIPTORS).glob("*.json")):
        try:
            api = json.loads(path.read_text(encoding="utf-8")).get("api") or {}
        except (OSError, ValueError, AttributeError):
            continue
        for field in URL_FIELDS:
            value = api.get(field)
            host = urlsplit(value).hostname if isinstance(value, str) else None
            if host:
                found.add(host.lower())
    return sorted(found)


def allowed(name):
    if name.startswith("docs/"):
        return name.endswith(".md")
    return name.startswith(tuple(ALLOWED))


def pattern(hosts):
    names = "|".join(re.escape(host) for host in sorted(hosts, key=len, reverse=True))
    return re.compile(rf"(?<![A-Za-z0-9.-])({names})(?![A-Za-z0-9-]|\.[A-Za-z0-9])", re.IGNORECASE)


def problems(root, hosts):
    found = []
    shape = pattern(hosts)
    for name in tracked(root):
        if allowed(name):
            continue
        path = root / name
        if not path.is_file() or path.is_symlink():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        for number, line in enumerate(text.splitlines(), start=1):
            match = shape.search(line)
            if match:
                found.append(f"{name}:{number}: the provider host {match.group(1).lower()} outside the "
                             "descriptors; read it from the contract (FR-078)")
    return found


def arguments_of(text, start):
    """The text of the call whose opening parenthesis is at `start`, up to its
    balanced close (or the end of the file)."""
    depth = 0
    for at in range(start, len(text)):
        if text[at] == "(":
            depth += 1
        elif text[at] == ")":
            depth -= 1
            if depth == 0:
                return text[start + 1:at]
    return text[start + 1:]


def in_comment(text, at):
    """Whether position `at` follows `//` on its own line."""
    return "//" in text[text.rfind("\n", 0, at) + 1:at]


def unrouted(text):
    """The line numbers of the transports and sessions a file builds that are
    routed to no stand-in; a comment builds nothing."""
    lines = []
    for match in CONSTRUCTION.finditer(text):
        if in_comment(text, match.start()):
            continue
        if not ROUTES_TRANSPORT.search(arguments_of(text, match.end() - 1)):
            lines.append(text.count("\n", 0, match.start()) + 1)
    if not ROUTES_SESSION.search(text):
        lines += [text.count("\n", 0, match.start()) + 1 for match in SESSION.finditer(text)
                  if not in_comment(text, match.start())]
    return sorted(set(lines))


def transport_problems(root, hosts):
    found = []
    shape = pattern(hosts)
    for name in tracked(root):
        if not (name.startswith("mac/Tests/") and name.endswith(".swift")):
            continue
        path = root / name
        if not path.is_file() or path.is_symlink():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        for number, line in enumerate(text.splitlines(), start=1):
            if PRODUCTION_TRANSPORT.search(line) and name not in TRANSPORT_ALLOWED:
                found.append(f"{name}:{number}: the production provider transport with no stand-in in a test "
                             "(FR-074); route it to a stand-in or add the file to TRANSPORT_ALLOWED with a reason")
        # A file of TRANSPORT_ALLOWED builds unrouted transports for the
        # reason given there.
        if shape.search(text) and name not in TRANSPORT_ALLOWED:
            for number in unrouted(text):
                found.append(f"{name}:{number}: names a provider host and builds a transport or session here "
                             "that is routed to no stand-in (FR-074)")
    return found


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    arguments = parser.parse_args(argv)
    root = Path(arguments.root)
    hosts = hosts_of(root)
    if not hosts:
        print(f"check_provider_hosts: no host in {DESCRIPTORS}", file=sys.stderr)
        return 2
    found = problems(root, hosts) + transport_problems(root, hosts)
    for problem in found:
        print(problem)
    if found:
        print(f"{len(found)} line(s) name a provider host outside the allowed paths")
        return 1
    print(f"OK: no tracked file outside the allowed paths names one of the {len(hosts)} provider hosts "
          "the descriptors declare.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
