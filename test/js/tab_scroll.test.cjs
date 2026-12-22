// The project page's scroll area (`PkpTabScroll`, phoenix_kit_projects.js):
// a patch must not send someone reading halfway down back to the top.
//
//   node --test test/js/tab_scroll.test.cjs
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

function hooks() {
  const stub = () => new Proxy(function () {}, { get: (t, k) => (k in t ? t[k] : stub()), apply: () => stub() });
  const document = stub();
  const window = { document, innerHeight: 844, scrollY: 0, addEventListener() {}, removeEventListener() {} };
  window.window = window;
  const ctx = vm.createContext({
    window, document, console, CSS: { escape: (s) => s }, setTimeout, clearTimeout,
    MutationObserver: function () { return stub(); }, getComputedStyle: () => stub(),
    navigator: stub(), location: stub(), history: stub()
  });
  const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");
  vm.runInContext(src, ctx);
  return window.PhoenixKitProjectsHooks;
}

// A 3000px list. Laid out without a height it cannot scroll, so a measure
// taken then puts it at the top, as a browser does.
function area() {
  const el = {
    dataset: { active: "list" },
    style: { height: "" },
    scrollTop: 0,
    offsetParent: {},
    hasAttribute: (name) => name === "data-pkp-fill",
    getBoundingClientRect() {
      if (!el.style.height) el.scrollTop = 0;
      return { top: 180 };
    }
  };
  return el;
}

function mounted() {
  const hook = Object.create(hooks().PkpTabScroll);
  hook.el = area();
  hook.mounted();
  return hook;
}

// A LiveView patch takes off what the server did not render.
function patch(hook, change = () => {}) {
  if (hook.beforeUpdate) hook.beforeUpdate();
  hook.el.style.height = "";
  change();
  hook.updated();
}

test("a patch keeps the scroll position", () => {
  const hook = mounted();
  hook.el.scrollTop = 1500;
  patch(hook);
  assert.equal(hook.el.scrollTop, 1500);
});

test("changing the view goes back to the top", () => {
  const hook = mounted();
  hook.el.scrollTop = 1500;
  patch(hook, () => { hook.el.dataset.active = "board"; });
  assert.equal(hook.el.scrollTop, 0);
});
