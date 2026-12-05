// A small, dependency-free stand-in for the browser's DOM, built from a real
// page the accounts service renders (test/javascript/pages/), so that the
// shipped public/admin.js can run against that page under `node --test`.
//
// It models only what admin.js touches: elements with attributes, dataset,
// the reflected `hidden` and `disabled` attributes, an input's value, a
// form's `elements`, events that bubble, <dialog> showModal and close, and
// querySelector with the simple selectors admin.js uses. Anything the parser
// or the selector matcher does not understand throws, so that a page or a
// script it cannot model fails the test instead of passing it quietly.
import vm from "node:vm";

const VOID = new Set(["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"]);
const RAW_TEXT = new Set(["script", "style", "textarea", "title"]);
const LISTED = new Set(["button", "fieldset", "input", "object", "output", "select", "textarea"]);

function decode(text) {
  return text.replace(/&(#x[0-9a-f]+|#[0-9]+|amp|lt|gt|quot|apos|nbsp);/gi, (_, entity) => {
    const lower = entity.toLowerCase();
    if (lower.startsWith("#x")) return String.fromCodePoint(parseInt(lower.slice(2), 16));
    if (lower.startsWith("#")) return String.fromCodePoint(parseInt(lower.slice(1), 10));
    return { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " " }[lower];
  });
}

const camel = (name) => name.replace(/-([a-z])/g, (_, letter) => letter.toUpperCase());
const kebab = (name) => name.replace(/[A-Z]/g, (letter) => `-${letter.toLowerCase()}`);

class Node {
  constructor() {
    this.parentElement = null;
    this.children = [];
    this.listeners = new Map();
  }

  addEventListener(type, handler) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(handler);
  }

  // Dispatches an event that bubbles from this node to the document, as a
  // browser does for "input" and "click".
  dispatch(type, init = {}) {
    const event = {
      type,
      target: this,
      button: 0,
      defaultPrevented: false,
      preventDefault() { this.defaultPrevented = true; },
      ...init,
    };
    for (let node = this; node; node = node.parentElement ?? node.ownerDocument) {
      event.currentTarget = node;
      for (const handler of node.listeners.get(type) ?? []) handler(event);
      if (node instanceof Document) break;
    }
    return event;
  }

  *descendants() {
    for (const child of this.children) {
      if (child instanceof Element) {
        yield child;
        yield* child.descendants();
      }
    }
  }

  querySelectorAll(selector) {
    const parsed = parseSelector(selector);
    return [...this.descendants()].filter((element) => matches(element, parsed));
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] ?? null;
  }

  get textContent() {
    return this.children.map((child) => (typeof child === "string" ? child : child.textContent)).join("");
  }

  set textContent(text) {
    this.children = [String(text)];
  }
}

class Element extends Node {
  constructor(tag, attributes, ownerDocument) {
    super();
    this.localName = tag;
    this.tagName = tag.toUpperCase();
    this.attributes = attributes;
    this.ownerDocument = ownerDocument;
    this.focused = false;
    const element = this;
    this.dataset = new Proxy({}, {
      get: (_, key) => (typeof key === "string" ? element.getAttribute(`data-${kebab(key)}`) ?? undefined : undefined),
      set: (_, key, value) => { element.setAttribute(`data-${kebab(key)}`, value); return true; },
      has: (_, key) => element.hasAttribute(`data-${kebab(key)}`),
    });
  }

  getAttribute(name) { return this.attributes.has(name) ? this.attributes.get(name) : null; }
  hasAttribute(name) { return this.attributes.has(name); }
  setAttribute(name, value) { this.attributes.set(name.toLowerCase(), String(value)); }
  removeAttribute(name) { this.attributes.delete(name); }
  toggleAttribute(name, force) {
    const on = force === undefined ? !this.hasAttribute(name) : Boolean(force);
    if (on) this.setAttribute(name, ""); else this.removeAttribute(name);
    return on;
  }

  get id() { return this.getAttribute("id") ?? ""; }

  get hidden() { return this.hasAttribute("hidden"); }
  set hidden(value) { this.toggleAttribute("hidden", value); }

  get disabled() { return this.hasAttribute("disabled"); }
  set disabled(value) { this.toggleAttribute("disabled", value); }

  // An input's value starts as its value attribute; typing or a script sets
  // the property without changing the attribute, as in a browser.
  get value() {
    if (this.localName !== "input") throw new Error(`value of <${this.localName}> is not modelled`);
    return this.dirtyValue ?? this.getAttribute("value") ?? "";
  }

  set value(text) {
    if (this.localName !== "input") throw new Error(`value of <${this.localName}> is not modelled`);
    this.dirtyValue = String(text);
  }

  get elements() {
    if (this.localName !== "form") throw new Error("elements is only modelled on <form>");
    const named = {};
    for (const control of this.descendants()) {
      if (!LISTED.has(control.localName)) continue;
      for (const key of new Set([control.getAttribute("name"), control.getAttribute("id")])) {
        if (!key) continue;
        if (key in named) throw new Error(`form.elements.${key} names several controls; a RadioNodeList is not modelled`);
        named[key] = control;
      }
    }
    return named;
  }

  matches(selector) { return matches(this, parseSelector(selector)); }

  closest(selector) {
    const parsed = parseSelector(selector);
    for (let element = this; element; element = element.parentElement) {
      if (matches(element, parsed)) return element;
    }
    return null;
  }

  focus() { this.ownerDocument.activeElement = this; this.focused = true; }
  select() {}

  showModal() {
    if (this.localName !== "dialog") throw new TypeError("showModal is only on <dialog>");
    this.setAttribute("open", "");
  }

  close() {
    if (this.localName !== "dialog") throw new TypeError("close is only on <dialog>");
    this.removeAttribute("open");
    for (const handler of this.listeners.get("close") ?? []) handler({ type: "close", target: this, currentTarget: this });
  }
}

class Document extends Node {
  constructor() {
    super();
    this.activeElement = null;
  }

  getElementById(id) {
    return [...this.descendants()].find((element) => element.id === id) ?? null;
  }
}

// One compound selector: an optional tag, then .class, #id and [attribute]
// tests. A selector is compound selectors joined by the descendant
// combinator (whitespace). Nothing else is accepted.
function parseSelector(selector) {
  return selector.trim().split(/\s+/).map((compound) => {
    const pattern = /^([a-z][a-z0-9-]*)?((?:\.[\w-]+|#[\w-]+|\[[\w-]+(?:=(?:"[^"]*"|'[^']*'|[\w-]+))?\])*)$/i;
    const found = compound.match(pattern);
    if (!found) throw new Error(`unsupported selector ${JSON.stringify(selector)}`);
    const tests = [];
    if (found[1]) tests.push((element) => element.localName === found[1].toLowerCase());
    for (const part of found[2].match(/\.[\w-]+|#[\w-]+|\[[^\]]+\]/g) ?? []) {
      if (part[0] === ".") {
        tests.push((element) => (element.getAttribute("class") ?? "").split(/\s+/).includes(part.slice(1)));
      } else if (part[0] === "#") {
        tests.push((element) => element.id === part.slice(1));
      } else {
        const [, name, value] = part.match(/^\[([\w-]+)(?:=(.*))?\]$/);
        const wanted = value?.replace(/^(["'])(.*)\1$/, "$2");
        tests.push((element) => element.hasAttribute(name) && (wanted === undefined || element.getAttribute(name) === wanted));
      }
    }
    return (element) => tests.every((test) => test(element));
  });
}

function matches(element, compounds) {
  const last = compounds.length - 1;
  if (!compounds[last](element)) return false;
  let index = last - 1;
  for (let ancestor = element.parentElement; ancestor && index >= 0; ancestor = ancestor.parentElement) {
    if (compounds[index](ancestor)) index -= 1;
  }
  return index < 0;
}

function parseAttributes(source, where) {
  const attributes = new Map();
  const pattern = /\s*([^\s"'>/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/gy;
  let index = 0;
  while (index < source.length) {
    if (/^\s*$/.test(source.slice(index))) break;
    pattern.lastIndex = index;
    const found = pattern.exec(source);
    if (!found) throw new Error(`cannot read the attributes of ${where}: ${JSON.stringify(source.slice(index, index + 40))}`);
    const name = found[1].toLowerCase();
    if (attributes.has(name)) throw new Error(`duplicate attribute ${name} on ${where}`);
    attributes.set(name, decode(found[2] ?? found[3] ?? found[4] ?? ""));
    index = pattern.lastIndex;
  }
  return attributes;
}

// Parses well-formed HTML as the accounts service renders it: every
// non-void element is closed explicitly. An end tag that does not close
// the innermost open element throws instead of being repaired.
export function parseHTML(html) {
  const document = new Document();
  const open = [document];
  let index = 0;
  const append = (node) => {
    const parent = open.at(-1);
    parent.children.push(node);
    if (node instanceof Element) node.parentElement = parent instanceof Element ? parent : null;
  };

  while (index < html.length) {
    if (html.startsWith("<!--", index)) {
      const end = html.indexOf("-->", index + 4);
      if (end < 0) throw new Error("unclosed comment");
      index = end + 3;
    } else if (html.startsWith("<!", index)) {
      const end = html.indexOf(">", index);
      if (end < 0) throw new Error(`unclosed <! at ${index}`);
      index = end + 1;
    } else if (html.startsWith("</", index)) {
      const found = /^<\/([a-z][a-z0-9-]*)\s*>/i.exec(html.slice(index));
      if (!found) throw new Error(`cannot read the end tag at ${index}`);
      const tag = found[1].toLowerCase();
      const current = open.at(-1);
      if (!(current instanceof Element) || current.localName !== tag) {
        throw new Error(`</${tag}> at ${index} does not close <${current.localName ?? "#document"}>`);
      }
      open.pop();
      index += found[0].length;
    } else if (/^<[a-z]/i.test(html.slice(index, index + 2))) {
      // Find the tag's end, skipping ">" inside quoted attribute values.
      const found = /^<([a-z][a-z0-9-]*)((?:[^>"']|"[^"]*"|'[^']*')*)>/i.exec(html.slice(index));
      if (!found) throw new Error(`cannot read the start tag at ${index}`);
      const tag = found[1].toLowerCase();
      const selfClosing = found[2].endsWith("/");
      const attributes = parseAttributes(selfClosing ? found[2].slice(0, -1) : found[2], `<${tag}> at ${index}`);
      const element = new Element(tag, attributes, document);
      append(element);
      index += found[0].length;
      if (RAW_TEXT.has(tag)) {
        const end = html.toLowerCase().indexOf(`</${tag}`, index);
        if (end < 0) throw new Error(`unclosed <${tag}>`);
        const text = html.slice(index, end);
        if (text) element.children.push(tag === "script" || tag === "style" ? text : decode(text));
        open.push(element); // its end tag comes next and closes it
        index = end;
      } else if (!VOID.has(tag) && !selfClosing) {
        open.push(element);
      }
    } else {
      const end = html.indexOf("<", index);
      const text = html.slice(index, end < 0 ? html.length : end);
      if (open.length > 1 && text) open.at(-1).children.push(decode(text));
      index = end < 0 ? html.length : end;
    }
  }
  if (open.length > 1) throw new Error(`unclosed <${open.at(-1).localName}>`);
  return document;
}

// Builds the page from its HTML and runs a script against it, as a deferred
// script runs once the document is parsed. Returns the document and a way
// to fire `pageshow`, as when the browser restores the page from history.
export function loadPage(html, script) {
  const document = parseHTML(html);
  const pageshow = [];
  const window = {
    addEventListener(type, handler) {
      if (type === "pageshow") pageshow.push(handler);
      else throw new Error(`window ${type} listener is not modelled`);
    },
  };
  vm.runInNewContext(script, { document, window, navigator: {} });
  return { document, showPage: () => pageshow.forEach((handler) => handler({ type: "pageshow", persisted: true })) };
}

// Types a value as a person does: the field's value changes, then an
// "input" event bubbles from it.
export function type(field, value) {
  field.value = value;
  field.dispatch("input");
}
