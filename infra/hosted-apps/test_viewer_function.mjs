// Runs the viewer function's code from service.yaml (ViewerHost) with a
// stand-in for CloudFront's `cloudfront` module, so what goes to the sites
// bucket and what stays on the router is checked here (gate 1):
//   node --test infra/hosted-apps/test_viewer_function.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const DOMAIN = "apps.example";

// The block under `FunctionCode: !Sub |`, with ${AppsDomain} filled in.
function functionCode() {
  const lines = readFileSync(new URL("./service.yaml", import.meta.url), "utf8").split("\n");
  const start = lines.findIndex((line) => line.trim() === "FunctionCode: !Sub |");
  assert.ok(start >= 0, "service.yaml has the viewer function");
  const indent = lines[start + 1].match(/^ */)[0].length;
  const body = [];
  for (const line of lines.slice(start + 1)) {
    if (line.trim() !== "" && line.match(/^ */)[0].length < indent) break;
    body.push(line.slice(indent));
  }
  return body.join("\n").replaceAll("${AppsDomain}", DOMAIN);
}

function load(store) {
  const selected = [];
  const cf = {
    kvs: () => ({
      get: async (key) => {
        if (!(key in store)) throw new Error("not found");
        return store[key];
      },
    }),
    selectRequestOriginById: (id) => selected.push(id),
  };
  const code = functionCode().replace(/^import cf from 'cloudfront';$/m, "");
  const handler = new Function("cf", `${code}\nreturn handler;`)(cf);
  return { handler, selected };
}

function request(host, uri, method = "GET") {
  return {
    request: {
      method,
      uri,
      headers: { host: { value: host } },
      querystring: { a: { value: "1" } },
      cookies: { "__Host-leverage-gate": { value: "x" } },
    },
  };
}

const PREFIX = "sites/k7q2m4xpa3bd/deploy_aaaaaaaaaaaaaaaaaaaaaaaaaa/";
const STORE = { "pocket-to-do-7k2q": PREFIX };

test("a shared static site goes to the bucket under its prefix, with no cookie or query", async () => {
  const { handler, selected } = load(STORE);
  const out = await handler(request("Pocket-To-Do-7k2q.apps.example", "/css/a.css"));
  assert.equal(out.uri, `/${PREFIX}css/a.css`);
  assert.deepEqual(selected, ["sites"]);
  assert.deepEqual(out.querystring, {});
  assert.deepEqual(out.cookies, {});
  assert.equal(out.headers["x-leverage-nonce"].value, "sites", "one cache key per file");
  assert.equal(out.headers["x-leverage-host"].value, "pocket-to-do-7k2q.apps.example");
  const index = await handler(request("pocket-to-do-7k2q.apps.example", "/"));
  assert.equal(index.uri, `/${PREFIX}index.html`);
  const head = await handler(request("pocket-to-do-7k2q.apps.example", "/docs/", "HEAD"));
  assert.equal(head.uri, `/${PREFIX}docs/index.html`);
});

test("anything else stays on the router with a cache key of its own", async () => {
  const { handler, selected } = load(STORE);
  const cases = [
    request("pocket-to-do-7k2q.apps.example", "/api/items", "POST"),
    request("private-app-0000.apps.example", "/"),
    request("a.pocket-to-do-7k2q.apps.example", "/"),
    request("pocket-to-do-7k2q.other.example", "/"),
    request("apps.example", "/"),
    request("pocket-to-do-7k2q.apps.example", "/.env"),
    request("pocket-to-do-7k2q.apps.example", "/a//b"),
    request("pocket-to-do-7k2q.apps.example", "/.leverage/gate"),
  ];
  const nonces = new Set();
  for (const event of cases) {
    const uri = event.request.uri;
    const out = await handler(event);
    assert.equal(out.uri, uri, `${event.request.headers.host.value}${uri} is not rewritten`);
    assert.deepEqual(out.querystring, { a: { value: "1" } });
    assert.ok(out.cookies["__Host-leverage-gate"], "the router gets the gate cookie");
    assert.notEqual(out.headers["x-leverage-nonce"].value, "sites");
    nonces.add(out.headers["x-leverage-nonce"].value);
  }
  assert.deepEqual(selected, [], "the bucket is never chosen");
  assert.equal(nonces.size, cases.length, "no two router requests share a cache key");
});

test("a path holding an escaped dot, slash or backslash stays on the router", async () => {
  const { handler, selected } = load(STORE);
  for (const uri of ["/%2e%2e/x", "/%2E%2E/x", "/%2e./x", "/x/%2e%2e/y", "/a%2f..%2fb", "/a%5cb"]) {
    const out = await handler(request("pocket-to-do-7k2q.apps.example", uri));
    assert.equal(out.uri, uri, `${uri} is not rewritten`);
    assert.notEqual(out.headers["x-leverage-nonce"].value, "sites");
  }
  assert.deepEqual(selected, [], "the bucket is never chosen");
});

test("ordinary paths, including other escapes, still go to the bucket", async () => {
  const { handler, selected } = load(STORE);
  const uris = ["/", "/a/b.css", "/a%20b.html", "/caf%C3%A9.html", "/_next/static/chunks/%5Bid%5D.js"];
  for (const uri of uris) {
    const out = await handler(request("pocket-to-do-7k2q.apps.example", uri));
    assert.ok(out.uri.startsWith(`/${PREFIX}`), `${uri} goes to the bucket`);
  }
  assert.equal(selected.length, uris.length);
});
