// `PkpPop`: a status list closes once a status is pressed, not on one that is
// off. Run with `node --test test/js/*.cjs`.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");

function pop() {
  const style = { setAttribute() {}, style: {} };
  const document = {
    addEventListener() {}, removeEventListener() {}, createElement: () => style,
    getElementById: () => null, querySelector: () => null, querySelectorAll: () => [],
    head: { appendChild() {} }, documentElement: { style: {} }, body: {}
  };
  const window = { document, addEventListener() {}, removeEventListener() {}, CSS: { escape: (s) => s } };
  window.window = window;
  vm.runInContext(src, vm.createContext({
    window, document, console, setTimeout: (f) => f(), clearTimeout,
    MutationObserver: function () { return { observe() {}, disconnect() {} }; },
    navigator: {}, location: {}, history: {}
  }));
  const on = {};
  const state = { closed: 0 };
  const panel = { showPopover() {}, hidePopover() { state.closed += 1; }, addEventListener(n, f) { on[n] = f; } };
  const hook = Object.create(window.PhoenixKitProjectsHooks.PkpPop);
  hook.el = { querySelector: (s) => (s.includes("panel") ? panel : {}) };
  hook.mounted();
  state.press = (attrs) => {
    const item = { tagName: "BUTTON", disabled: false, getAttribute: (n) => attrs[n] ?? null };
    on.click({ target: { closest: () => item } });
  };
  return state;
}

test("a status pressed closes the list", () => {
  const list = pop();
  list.press({});
  assert.equal(list.closed, 1);
});

test("one that is off leaves it open", () => {
  const list = pop();
  list.press({ "aria-disabled": "true" });
  assert.equal(list.closed, 0);
});
