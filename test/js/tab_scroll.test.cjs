// The project page's scroll area (`PkpTabScroll`, phoenix_kit_projects.js):
// a patch must not send someone reading halfway down back to the top.
//
//   node --test test/js/tab_scroll.test.cjs
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

function hooks(view = {}) {
  const stub = () => new Proxy(function () {}, { get: (t, k) => (k in t ? t[k] : stub()), apply: () => stub() });
  const document = stub();
  const heard = [];
  const window = {
    document, innerHeight: 844, innerWidth: view.width || 1280, scrollY: 0,
    addEventListener(type, fn) { heard.push({ type, fn }); },
    removeEventListener(type, fn) {
      const at = heard.findIndex((l) => l.type === type && l.fn === fn);
      if (at >= 0) heard.splice(at, 1);
    }
  };
  window.window = window;
  const ctx = vm.createContext({
    window, document, console, CSS: { escape: (s) => s }, setTimeout, clearTimeout,
    MutationObserver: function () { return stub(); }, getComputedStyle: () => stub(),
    navigator: stub(), location: stub(), history: stub()
  });
  const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");
  vm.runInContext(src, ctx);
  return Object.assign(Object.create(window.PhoenixKitProjectsHooks), {
    window,
    // The window becomes this wide.
    resize(width) {
      window.innerWidth = width;
      heard.filter((l) => l.type === "resize").forEach((l) => l.fn());
    },
    resizers: () => heard.filter((l) => l.type === "resize").length
  });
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

// ── A phone (below 640 px): the page scrolls, not a window inside it ──

function phone(view = { width: 390 }) {
  const loaded = hooks(view);
  const hook = Object.create(loaded.PkpTabScroll);
  hook.el = area();
  hook.mounted();
  return { hook, window: loaded.window };
}

test("on a phone the area keeps its own height", () => {
  const { hook } = phone();
  assert.equal(hook.el.style.height, "");
});

test("from 640 px it fills the window, as before", () => {
  const { hook } = phone({ width: 640 });
  assert.equal(hook.el.style.height, "648px");
});

test("a window narrowed to a phone's width lets go of the height", () => {
  const { hook, window } = phone({ width: 900 });
  assert.equal(hook.el.style.height, "648px");
  window.innerWidth = 390;
  hook.onResize();
  assert.equal(hook.el.style.height, "");
});

// The page's root, scrolled so that its top stands at -100. The next tab is
// short, so the browser pulls the page down and the strip drops with it.
function page(view) {
  const loaded = hooks(view);
  const hook = Object.create(loaded.PkpTabStay);
  const box = { top: -100, height: 3000 };
  hook.el = {
    dataset: { tab: "list" },
    style: { minHeight: "" },
    getBoundingClientRect: () => ({ ...box })
  };
  loaded.window.scrollBy = (_x, y) => { box.top -= y; };
  hook.mounted();
  const change = (fn) => {
    hook.beforeUpdate();
    hook.el.style.minHeight = "";
    fn();
    hook.updated();
  };
  return { hook, box, change, resize: loaded.resize, resizers: loaded.resizers };
}

test("on a phone a shorter tab does not move the strip", () => {
  const { hook, box, change } = page({ width: 390 });
  change(() => { hook.el.dataset.tab = "board"; box.top = 250; box.height = 500; });
  assert.equal(hook.el.style.minHeight, "850px");
  assert.equal(box.top, -100);

  // A patch takes the height off; it is put back while the tab is the same.
  change(() => { box.top = 0; });
  assert.equal(hook.el.style.minHeight, "850px");
  assert.equal(box.top, -100);

  // The next tab is long enough by itself.
  change(() => { hook.el.dataset.tab = "list"; box.height = 3000; });
  assert.equal(hook.el.style.minHeight, "");
});

test("the same tab getting shorter is left to the browser", () => {
  const { hook, box, change } = page({ width: 390 });
  change(() => { box.top = 50; box.height = 600; });
  assert.equal(hook.el.style.minHeight, "");
  assert.equal(box.top, 50);
});

test("on a wide screen the page is left alone", () => {
  const { hook, box, change } = page({ width: 1280 });
  change(() => { hook.el.dataset.tab = "board"; box.top = 250; box.height = 500; });
  assert.equal(hook.el.style.minHeight, "");
});

test("a window widened past a phone's width lets go of the height", () => {
  const { hook, box, change, resize, resizers } = page({ width: 390 });
  change(() => { hook.el.dataset.tab = "board"; box.top = 250; box.height = 500; });

  // Turned or narrowed, still a phone.
  resize(600);
  assert.equal(hook.el.style.minHeight, "850px");

  resize(640);
  assert.equal(hook.el.style.minHeight, "");

  // Narrow again: nothing is held for a tab opened before.
  resize(390);
  change(() => {});
  assert.equal(hook.el.style.minHeight, "");

  const before = resizers();
  hook.destroyed();
  assert.equal(resizers(), before - 1);
});
