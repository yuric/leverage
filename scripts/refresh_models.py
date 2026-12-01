#!/usr/bin/env python3
"""Refresh one token provider's model snapshot in api/contract/models.json.

Maintainer-only: never run in CI and never by an automated job. It reads the
provider's model listing (the descriptor's api.base_url + /models) and
rewrites only that provider's snapshot:

  * a model the listing has keeps every field, prices included, except
    checked_on (today, or --today) and source (the listing address);
  * a model the listing lacks is removed ("removed: <id>");
  * a listed id the snapshot lacks is NOT added, because the catalog never
    guesses a price: it is printed as "unpriced: <id>" for the maintainer
    to add by hand with a price and a source.

Every other line of the file stays byte for byte; a listing of exactly the
current ids on the current dates leaves the file identical. Only the first
page of a listing is read (no pagination is followed).

Usage: LEVERAGE_REFRESH_MODELS=1 LEVERAGE_REFRESH_TOKEN=<token> \\
       python3 -I scripts/refresh_models.py <provider> [--models PATH]
       [--providers DIR] [--listing-file PATH] [--today YYYY-MM-DD]

--listing-file reads that JSON instead of fetching, and needs no token.
The token goes only in the request header, never in a URL, a message or the
file. Refuses (exit 2, nothing fetched or written) when CI or GITHUB_ACTIONS
is set, when LEVERAGE_REFRESH_MODELS is not 1, when the provider is not a
token entry of the catalog, when the listing address is not https on an
allowed host, or when there is no token and no listing file. Exit 1 on a
listing that cannot be read. Standard library only.
"""

import argparse
import datetime
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAX_BODY = 8 * 1024 * 1024
TIMEOUT = 30


class Refuse(Exception):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def listing_url(descriptor, schema):
    base = descriptor["api"]["base_url"]
    parts = urllib.parse.urlsplit(base)
    allowed = schema["$defs"]["allowed_host"]["enum"]
    if parts.scheme != "https" or parts.hostname not in allowed:
        raise Refuse(f"refused: {base} is not https on an allowed host")
    return base.rstrip("/") + "/models"


def fetch(url, api, token):
    headers = dict(api.get("request_headers") or {})
    auth = api["auth"]
    scheme = auth.get("scheme")
    headers[auth["header"]] = f"{scheme} {token}" if scheme else token
    request = urllib.request.Request(url, headers=headers, method="GET")
    opener = urllib.request.build_opener(NoRedirect)
    try:
        with opener.open(request, timeout=TIMEOUT) as response:
            body = response.read(MAX_BODY + 1)
    except urllib.error.HTTPError as error:
        raise Refuse(f"listing failed: HTTP {error.code}", 1)
    except (urllib.error.URLError, OSError) as error:
        raise Refuse(f"listing failed: {type(error).__name__}", 1)
    if len(body) > MAX_BODY:
        raise Refuse("listing failed: body over the size cap", 1)
    return body


def parse_ids(text):
    try:
        data = json.loads(text)
    except ValueError:
        raise Refuse("listing is not JSON", 1)
    ids = []
    if isinstance(data, dict) and isinstance(data.get("data"), list):
        ids = [m.get("id") for m in data["data"] if isinstance(m, dict)]
    elif isinstance(data, dict) and isinstance(data.get("models"), list):
        for m in data["models"]:
            name = m.get("name") if isinstance(m, dict) else None
            if isinstance(name, str):
                ids.append(name[len("models/"):] if name.startswith("models/") else name)
    ids = [i for i in ids if isinstance(i, str) and i]
    if not ids:
        raise Refuse("listing holds no model ids", 1)
    return ids


def rewrite(text, provider, ids, today, url):
    lines = text.split("\n")
    start = next((i for i, l in enumerate(lines)
                  if re.fullmatch(r'\s*"provider": "' + re.escape(provider) + '",?', l)), None)
    if start is None:
        raise Refuse(f"refused: {provider} has no block in the file")
    first = next(i for i in range(start, len(lines)) if lines[i].strip() == '"models": [')
    last = next(i for i in range(first + 1, len(lines)) if lines[i].strip() == "]")
    old = lines[first + 1:last]
    listed = set(ids)
    kept, report, seen = [], [], set()
    for line in old:
        model = json.loads(line.strip().rstrip(","))
        seen.add(model["id"])
        if model["id"] not in listed:
            report.append(f"removed: {model['id']}")
            continue
        if model.get("checked_on") != today or model.get("source") != url:
            model["checked_on"] = today
            model["source"] = url
            line = "        " + json.dumps(model, ensure_ascii=False)
        kept.append(line.rstrip().rstrip(","))
    for i in ids:
        if i not in seen:
            report.append(f"unpriced: {i}")
            seen.add(i)
    if not kept:
        raise Refuse("refused: no snapshot model is in the listing; nothing written", 1)
    body = [l + "," for l in kept[:-1]] + [kept[-1]]
    return "\n".join(lines[:first + 1] + body + lines[last:]), report


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("provider")
    parser.add_argument("--models", default=str(ROOT / "api/contract/models.json"))
    parser.add_argument("--providers", default=str(ROOT / "api/contract/providers"))
    parser.add_argument("--listing-file")
    parser.add_argument("--today", default=datetime.date.today().isoformat())
    args = parser.parse_args(argv)
    try:
        if os.environ.get("CI") or os.environ.get("GITHUB_ACTIONS"):
            raise Refuse("refused: this is maintainer-only and never runs in CI")
        if os.environ.get("LEVERAGE_REFRESH_MODELS") != "1":
            raise Refuse("refused: set LEVERAGE_REFRESH_MODELS=1 to run this by hand")
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", args.today):
            raise Refuse("refused: --today must be YYYY-MM-DD")
        models_path = Path(args.models)
        text = models_path.read_text(encoding="utf-8")
        entries = json.loads(text)["providers"]
        entry = next((e for e in entries if e.get("provider") == args.provider), None)
        if entry is None or "native_effort" in entry or "models" not in entry \
                or not all("price" in m for m in entry["models"]):
            raise Refuse(f"refused: {args.provider} is not a token entry of the catalog")
        descriptor = json.loads((Path(args.providers) / f"{args.provider}.json").read_text(encoding="utf-8"))
        schema = json.loads((ROOT / "api/contract/meta/providers.schema.json").read_text(encoding="utf-8"))
        url = listing_url(descriptor, schema)
        if args.listing_file:
            raw = Path(args.listing_file).read_text(encoding="utf-8")
        else:
            token = os.environ.get("LEVERAGE_REFRESH_TOKEN", "")
            if not token:
                raise Refuse("refused: set LEVERAGE_REFRESH_TOKEN, or give --listing-file")
            raw = fetch(url, descriptor["api"], token).decode("utf-8", "replace")
        ids = parse_ids(raw)
        new_text, report = rewrite(text, args.provider, ids, args.today, url)
        json.loads(new_text)
    except Refuse as refusal:
        code = refusal.args[1] if len(refusal.args) > 1 else 2
        print(refusal.args[0], file=sys.stderr)
        return code
    except (OSError, ValueError, KeyError, StopIteration) as error:
        print(f"refused: {type(error).__name__}", file=sys.stderr)
        return 1
    if new_text != text:
        temp = models_path.with_name(models_path.name + ".tmp")
        temp.write_text(new_text, encoding="utf-8")
        os.replace(temp, models_path)
    for line in report:
        print(line)
    print(f"{args.provider}: refreshed from {url}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
