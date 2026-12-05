// The Delete confirmation's typed-email guard (AD-13, "Done when" 5): the
// button stays disabled until the exact email is typed. Runs the shipped
// public/admin.js against the real pages the accounts service renders,
// copied into pages/ and kept equal to the service's output by
// test/integration/admin_delete_real_page_test.rb. The page is built by
// support/html_page.mjs; no dependency.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { loadPage, parseHTML, type } from "./support/html_page.mjs";

const script = fs.readFileSync(new URL("../../public/admin.js", import.meta.url), "utf8");
const page = (name) => fs.readFileSync(new URL(`./pages/${name}`, import.meta.url), "utf8");

const USERS = page("admin_users.html");
const CONFIRM = page("admin_confirm_delete.html");
const MISMATCH = page("admin_confirm_delete_mismatch.html");

// The made-up accounts the Rails test renders; the operator's own row has
// no Delete dialog.
const ADA = "ada@example.test";
const GRACE = "grace+hopper@example.test";

function guard(form) {
  return {
    form,
    email: form.dataset.confirmEmail,
    field: form.elements.typed_email,
    button: form.querySelector("[data-confirm-submit]"),
    error: form.querySelector("[data-email-error]"),
  };
}

function load(html) {
  const { document, showPage } = loadPage(html, script);
  const guards = document.querySelectorAll("form[data-confirm-email]").map(guard);
  return { document, showPage, guards, byEmail: (email) => guards.find((g) => g.email === email) };
}

function assertState({ button, error, field }, { disabled, shown }, label) {
  assert.equal(button.disabled, disabled, `${label}: button disabled`);
  assert.equal(error.hidden, !shown, `${label}: error shown`);
  assert.equal(field.getAttribute("aria-invalid"), String(shown), `${label}: aria-invalid`);
}

const nearMisses = (email) => [
  email.toUpperCase(),
  email[0].toUpperCase() + email.slice(1),
  ` ${email}`,
  `${email} `,
  `${email}\n`,
  email.slice(0, -1),
  email.slice(1),
  `${email}.`,
];

test("the users page renders a Delete dialog for each other account, its button disabled", () => {
  const rendered = parseHTML(USERS);
  const forms = rendered.querySelectorAll("dialog form[data-confirm-email]");
  assert.deepEqual(forms.map((f) => f.dataset.confirmEmail).sort(), [ADA, GRACE]);
  for (const form of forms) {
    assert.equal(form.querySelector("[data-confirm-submit]").disabled, true);
    assert.equal(form.querySelector("[data-email-error]").hidden, true);
  }
});

test("Delete is disabled before anything is typed", () => {
  const { guards } = load(USERS);
  assert.equal(guards.length, 2);
  for (const g of guards) {
    assert.equal(g.field.value, "", g.email);
    assertState(g, { disabled: true, shown: false }, g.email);
  }
});

test("a partial, differently cased or padded email keeps Delete disabled and shows the error", () => {
  const { guards } = load(USERS);
  for (const g of guards) {
    for (const wrong of nearMisses(g.email)) {
      type(g.field, wrong);
      assertState(g, { disabled: true, shown: true }, `${g.email} typed as ${JSON.stringify(wrong)}`);
    }
  }
});

test("the exact email enables Delete, and changing it disables it again", () => {
  const { guards } = load(USERS);
  for (const g of guards) {
    type(g.field, g.email);
    assertState(g, { disabled: false, shown: false }, `${g.email} exact`);
    for (const changed of [`${g.email}.`, g.email.slice(0, -1), g.email.toUpperCase()]) {
      type(g.field, changed);
      assertState(g, { disabled: true, shown: true }, `${g.email} changed to ${JSON.stringify(changed)}`);
      type(g.field, g.email);
      assertState(g, { disabled: false, shown: false }, `${g.email} retyped`);
    }
  }
});

test("clearing the field disables Delete without an error", () => {
  const { byEmail } = load(USERS);
  const g = byEmail(ADA);
  type(g.field, ADA);
  type(g.field, "");
  assertState(g, { disabled: true, shown: false }, "cleared after the exact email");
  type(g.field, ADA.slice(0, -1));
  type(g.field, "");
  assertState(g, { disabled: true, shown: false }, "cleared after a near miss");
});

test("every row's form is bound: typing one account's email enables only its button", () => {
  const { byEmail } = load(USERS);
  const ada = byEmail(ADA);
  const grace = byEmail(GRACE);
  type(grace.field, GRACE);
  assert.equal(grace.button.disabled, false);
  assert.equal(ada.button.disabled, true);
  type(ada.field, GRACE);
  assertState(ada, { disabled: true, shown: true }, "another account's email does not confirm this one");
  type(ada.field, ADA);
  assert.equal(ada.button.disabled, false);
});

test("the script leaves the Lock confirmations alone and binds the dialog links", () => {
  const { document } = load(USERS);
  const lockForms = document.querySelectorAll("dialog form").filter((f) => f.getAttribute("action").endsWith("/lock"));
  assert.equal(lockForms.length, 2);
  for (const form of lockForms) {
    assert.equal(form.querySelector("[data-confirm-submit]").disabled, false);
  }
  // The dialog block runs before the guard; it completed on the real page.
  const links = document.querySelectorAll("a[data-dialog]");
  assert.equal(links.length, 4);
  for (const link of links) assert.equal(link.getAttribute("aria-haspopup"), "dialog");
});

test("restoring the page from history recalculates without an input event", () => {
  const { byEmail, showPage } = load(USERS);
  const g = byEmail(ADA);
  g.field.value = ADA; // the browser restores the field silently
  showPage();
  assertState(g, { disabled: false, shown: false }, "restored exact");
  g.field.value = ADA.slice(0, -1);
  showPage();
  assertState(g, { disabled: true, shown: true }, "restored near miss");
});

test("the Delete page renders an enabled button, which the script disables until the exact email", () => {
  const rendered = parseHTML(CONFIRM).querySelector("form[data-confirm-email]");
  assert.equal(rendered.querySelector("[data-confirm-submit]").disabled, false, "enabled without JavaScript");

  const { guards } = load(CONFIRM);
  assert.equal(guards.length, 1);
  const [g] = guards;
  assert.equal(g.email, ADA);
  assertState(g, { disabled: true, shown: false }, "after the script loads");
  for (const wrong of nearMisses(ADA)) {
    type(g.field, wrong);
    assertState(g, { disabled: true, shown: true }, JSON.stringify(wrong));
  }
  type(g.field, ADA);
  assertState(g, { disabled: false, shown: false }, "exact");
  type(g.field, `${ADA} `);
  assertState(g, { disabled: true, shown: true }, "changed");
});

test("after a refused submission the page keeps Delete disabled and the error shown until the exact email", () => {
  const rendered = parseHTML(MISMATCH).querySelector("form[data-confirm-email]");
  assert.equal(rendered.elements.typed_email.value, ADA.toUpperCase());

  const [g] = load(MISMATCH).guards;
  assertState(g, { disabled: true, shown: true }, "the refused value");
  type(g.field, ADA);
  assertState(g, { disabled: false, shown: false }, "exact");
});
