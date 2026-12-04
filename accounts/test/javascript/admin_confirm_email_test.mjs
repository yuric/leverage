// The Delete confirmation's typed-email guard (AD-13, "Done when" 5): the
// button stays disabled until the exact email is typed. Loads the shipped
// public/admin.js against a minimal DOM stub; no dependency.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const source = fs.readFileSync(new URL("../../public/admin.js", import.meta.url), "utf8");

function makeForm(email) {
  const listeners = {};
  const field = {
    value: "",
    attrs: {},
    addEventListener(type, handler) { listeners[type] = handler; },
    setAttribute(name, value) { this.attrs[name] = value; },
  };
  const button = { disabled: false };
  const error = { hidden: true };
  const form = {
    dataset: { confirmEmail: email },
    elements: { typed_email: field },
    querySelector(selector) {
      return { "[data-confirm-submit]": button, "[data-email-error]": error }[selector];
    },
  };
  const type = (value) => { field.value = value; listeners.input(); };
  return { form, field, button, error, type };
}

// The users page renders one Delete dialog per eligible row, so load several.
function loadAll(...emails) {
  const forms = emails.map(makeForm);
  const pageshow = [];
  const document = {
    // The user list has no Settings form or invalid plan field.
    querySelector() { return null; },
    querySelectorAll: (selector) =>
      (selector === "form[data-confirm-email]" ? forms.map((f) => f.form) : []),
  };
  const window = {
    addEventListener(type, handler) { if (type === "pageshow") pageshow.push(handler); },
  };
  vm.runInNewContext(source, { document, window, navigator: {} });
  return { forms, showPage: () => pageshow.forEach((handler) => handler()) };
}

function load(email) {
  const { forms, showPage } = loadAll(email);
  return { ...forms[0], showPage };
}

test("Delete is disabled before anything is typed", () => {
  const { button, error } = load("ada@example.com");
  assert.equal(button.disabled, true);
  assert.equal(error.hidden, true);
});

test("a partial, differently cased or padded email keeps Delete disabled and shows the error", () => {
  const { button, error, field, type } = load("ada@example.com");
  for (const wrong of ["ada@example.co", "Ada@example.com", "ada@example.com ", "ADA@EXAMPLE.COM"]) {
    type(wrong);
    assert.equal(button.disabled, true, wrong);
    assert.equal(error.hidden, false, wrong);
    assert.equal(field.attrs["aria-invalid"], "true", wrong);
  }
});

test("the exact email enables Delete, and changing it disables it again", () => {
  const { button, error, field, type } = load("ada@example.com");
  type("ada@example.com");
  assert.equal(button.disabled, false);
  assert.equal(error.hidden, true);
  assert.equal(field.attrs["aria-invalid"], "false");
  type("ada@example.com.");
  assert.equal(button.disabled, true);
});

test("clearing the field disables Delete without an error", () => {
  const { button, error, type } = load("ada@example.com");
  type("ada@example.com");
  type("");
  assert.equal(button.disabled, true);
  assert.equal(error.hidden, true);
});

test("clearing a mismatched value hides the error and clears aria-invalid", () => {
  const { button, error, field, type } = load("ada@example.com");
  type("ada@example.co");
  assert.equal(error.hidden, false);
  assert.equal(field.attrs["aria-invalid"], "true");
  type("");
  assert.equal(button.disabled, true);
  assert.equal(error.hidden, true);
  assert.equal(field.attrs["aria-invalid"], "false");
});

test("every row's form is bound: typing one account's email enables only its button", () => {
  const { forms: [first, second] } = loadAll("ada@example.com", "grace@example.com");
  second.type("grace@example.com");
  assert.equal(second.button.disabled, false);
  assert.equal(first.button.disabled, true);
  first.type("grace@example.com");
  assert.equal(first.button.disabled, true, "another account's email does not confirm this one");
  assert.equal(first.error.hidden, false);
  first.type("ada@example.com");
  assert.equal(first.button.disabled, false);
});

test("restoring the page from history recalculates without an input event", () => {
  const { button, error, field, showPage } = load("ada@example.com");
  field.value = "ada@example.com"; // the browser restores the field silently
  showPage();
  assert.equal(button.disabled, false);
  field.value = "ada@example.co";
  showPage();
  assert.equal(button.disabled, true);
  assert.equal(error.hidden, false);
  assert.equal(field.attrs["aria-invalid"], "true");
});
