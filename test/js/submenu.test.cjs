// The status list beside a ⋮ menu's "Change status": open while the keyboard is
// on its entry or in it, so that the arrow keys can go in, through and out. Run
// with `node --test test/js/*.cjs`.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");

function page() {
  const on = {};
  const attrs = (own) => ({
    own,
    hasAttribute(n) { return n in own; },
    setAttribute(n, v) { own[n] = v; },
    removeAttribute(n) { delete own[n]; },
    toggleAttribute(n, yes) { if (yes) own[n] = ""; else delete own[n]; }
  });
  const toggle = attrs({ "aria-expanded": "false" });
  const list = { ...attrs({}), querySelector: () => toggle };
  const style = { setAttribute() {}, style: {} };
  const document = {
    addEventListener(n, f) { (on[n] = on[n] || []).push(f); },
    removeEventListener() {}, createElement: () => style, getElementById: () => null,
    querySelector: () => null,
    querySelectorAll: (s) => (s === "[data-pkp-submenu][data-open]" && list.hasAttribute("data-open") ? [list] : []),
    head: { appendChild() {} }, documentElement: { style: {} }, body: {}
  };
  const window = { document, addEventListener() {}, removeEventListener() {}, CSS: { escape: (s) => s } };
  window.window = window;
  vm.runInContext(src, vm.createContext({
    window, document, console, setTimeout, clearTimeout,
    MutationObserver: function () { return { observe() {}, disconnect() {} }; },
    navigator: {}, location: {}, history: {}
  }));
  const focus = (inside, keyboard) => {
    const target = {
      matches: (s) => s === ":focus-visible" && keyboard,
      closest: (s) => (s === "[data-pkp-submenu]" && inside ? list : null)
    };
    (on.focusin || []).forEach((f) => f({ target }));
  };
  let entered = 0;
  list.querySelector = (s) => (s.includes("-list]") ? { focus: () => { entered += 1; } } : toggle);
  toggle.closest = (s) => ({ "[data-pkp-submenu]": list, "[data-pkp-submenu-toggle]": toggle })[s] || null;
  const press = (detail) =>
    on.click.forEach((f) => f({ target: toggle, detail, stopPropagation() {}, preventDefault() {} }));
  return { focus, press, entered: () => entered, open: () => [list.hasAttribute("data-open"), toggle.own["aria-expanded"]] };
}

test("the keyboard opens the list, keeps it inside and closes it on the way out", () => {
  const p = page();
  p.focus(true, true);
  assert.deepEqual(p.open(), [true, "true"]);
  p.focus(true, true);
  assert.deepEqual(p.open(), [true, "true"]);
  p.focus(false, true);
  assert.deepEqual(p.open(), [false, "false"]);
});

test("Enter on the entry goes into the list; a second press of the finger closes it", () => {
  const p = page();
  p.focus(true, true);
  p.press(0);
  assert.deepEqual([p.open()[0], p.entered()], [true, 1]);
  p.press(1);
  assert.deepEqual(p.open(), [false, "false"]);
  p.press(1);
  assert.deepEqual([p.open()[0], p.entered()], [true, 2]);
});

test("a focus that is not the keyboard's does not open it", () => {
  const p = page();
  p.focus(true, false);
  assert.deepEqual(p.open(), [false, "false"]);
});
