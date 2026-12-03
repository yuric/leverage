// The Delete confirmation's typed-email guard (AD-13, "Done when" 5): the
// button stays disabled until the exact email is typed. Loads the shipped
// public/admin.js against a minimal DOM stub; no dependency.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const source = fs.readFileSync(new URL("../../public/admin.js", import.meta.url), "utf8");

function load(email) {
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
  const document = {
    querySelectorAll: (selector) => (selector === "form[data-confirm-email]" ? [form] : []),
  };
  vm.runInNewContext(source, { document, window: { addEventListener() {} }, navigator: {} });
  const type = (value) => { field.value = value; listeners.input(); };
  return { field, button, error, type };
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
