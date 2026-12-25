// PkpKeepStack over a dropped connection (phoenix_kit_projects.js). The popup
// host is a nested LiveView: on the drop LiveView destroys it, so its hook
// gets `destroyed`, never `disconnected`, and after the rejoin another hook is
// mounted on a new element with the same id. The windows go from the one to
// the other: on the same page, at the same address, within a minute.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

function stub() {
  const f = function () { return stub(); };
  return new Proxy(f, {
    get: (t, k) => (k === Symbol.toPrimitive ? () => "" : k === "then" ? undefined : stub()),
    apply: () => stub()
  });
}

function browser() {
  const b = { now: 1000, href: "http://site/orders/1", timers: [] };
  const document = stub();
  const location = { get href() { return b.href; } };
  const window = { document, location, addEventListener() {}, removeEventListener() {} };
  window.window = window;
  const ctx = vm.createContext({
    window, document, console, location, CSS: { escape: (s) => s },
    Date: { now: () => b.now },
    setTimeout: (f) => b.timers.push(f), clearTimeout: (n) => { b.timers[n - 1] = null; },
    MutationObserver: function () { return stub(); },
    getComputedStyle: () => stub(), navigator: stub(), history: stub()
  });
  vm.runInContext(fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8"), ctx);
  b.tick = () => b.timers.splice(0).forEach((f) => f && f());
  b.hook = window.PhoenixKitProjectsHooks.PkpKeepStack;
  return b;
}

const TYPED_FORM = 'form[phx-change]:not([phx-auto-recover="ignore"])';

const page = () => ({ parentElement: null });

// A popup host in `root`: `frames` are its open windows, `typed` the title in
// each one's form.
function host(b, root, id, frames, typed = []) {
  const view = { parentElement: { closest: () => root } };
  const dialogs = typed.map((value) => {
    const field = { name: "title", type: "text", value, getAttribute: () => null };
    const attrs = { "data-pkp-version": value === "versioned" ? "v1" : null, "phx-auto-recover": value === "writes" ? "ignore" : undefined };
    const form = { elements: [field], attrs, getAttribute: (k) => attrs[k], setAttribute: (k, v) => { attrs[k] = v; } };
    return { closest: () => view, querySelector: (s) => (s === "form[phx-change]" || (s === TYPED_FORM && attrs["phx-auto-recover"] !== "ignore") ? form : null), querySelectorAll: () => [] };
  });
  view.querySelectorAll = () => dialogs;
  const hook = Object.create(b.hook);
  hook.sent = [];
  hook.pushEvent = (name, payload) => hook.sent.push([name, JSON.parse(JSON.stringify(payload))]);
  hook.replayed = [];
  hook.replay = (kept) => hook.replayed.push(kept.values[0] && kept.values[0][0] && kept.values[0][0].value);
  hook.el = { id, isConnected: true, dataset: { frames: JSON.stringify(frames) }, closest: () => view };
  hook.forms = dialogs.map((d) => d.querySelector("form[phx-change]"));
  hook.mounted();
  return hook;
}

const given = (...frames) => [["pkp_restore_stack", { frames }]];

test("the windows open at the drop are handed to the hook mounted after it, with what was typed", () => {
  const b = browser();
  const root = page();
  host(b, root, "k", ["t1", "t2"], ["mine", "second"]).destroyed();
  b.now += 5000;
  const next = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(next.sent, given("t1", "t2"));
  assert.deepEqual(next.replayed, ["mine"]);
});

test("once: a third hook gets nothing", () => {
  const b = browser();
  const root = page();
  host(b, root, "k", ["t1"], ["mine"]).destroyed();
  const next = host(b, root, "k", []);
  b.tick();
  assert.equal(next.sent.length, 1);
  // Closed by its owner before the page let this host go.
  next.giving = null;
  next.destroyed();
  const third = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(third.sent, []);
});

test("a window closed before the drop does not come back", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t1"], ["mine"]);
  hook.el.dataset.frames = "[]";
  hook.updated();
  hook.destroyed();
  const next = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(next.sent, []);
});

test("over a minute later nothing is handed back", () => {
  const b = browser();
  const root = page();
  host(b, root, "k", ["t1"], ["mine"]).destroyed();
  b.now += 61000;
  const next = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(next.sent, []);
});

test("another page's host of the same id gets nothing", () => {
  const b = browser();
  host(b, page(), "k", ["t1"], ["mine"]).destroyed();
  const next = host(b, page(), "k", []);
  b.tick();
  assert.deepEqual(next.sent, []);
});

test("nor does one of the same page at another address", () => {
  const b = browser();
  const root = page();
  host(b, root, "k", ["t1"], ["mine"]).destroyed();
  b.href = "http://site/orders/2";
  const next = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(next.sent, []);
});

test("a host the page itself took away leaves nothing behind", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t1"], ["mine"]);
  hook.el.isConnected = false;
  hook.destroyed();
  const next = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(next.sent, []);
});

test("two hosts on one page get their own windows", () => {
  const b = browser();
  const root = page();
  host(b, root, "k1", ["a"], ["one"]).destroyed();
  host(b, root, "k2", ["b"], ["two"]).destroyed();
  const second = host(b, root, "k2", []);
  const first = host(b, root, "k1", []);
  b.tick();
  assert.deepEqual(first.sent, given("a"));
  assert.deepEqual(first.replayed, ["one"]);
  assert.deepEqual(second.sent, given("b"));
  assert.deepEqual(second.replayed, ["two"]);
});

test("a second drop before the windows are back loses nothing", () => {
  const b = browser();
  const root = page();
  host(b, root, "k", ["t1"], ["mine"]).destroyed();
  // Dropped again before its timer, and again after it asked.
  host(b, root, "k", []).destroyed();
  const third = host(b, root, "k", []);
  b.tick();
  third.destroyed();
  const next = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(next.sent, given("t1"));
  assert.deepEqual(next.replayed, ["mine"]);
});

test("a window that came back and was closed is not handed on by the next drop", () => {
  const b = browser();
  const root = page();
  host(b, root, "k", ["t1"], ["mine"]).destroyed();
  const next = host(b, root, "k", []);
  delete next.replay;
  // The form never gets ready, so the page still waits for it.
  next.el.dataset.frames = "[]";
  b.tick();
  next.el.dataset.frames = JSON.stringify(["t1"]);
  next.updated();
  b.tick();
  next.el.dataset.frames = "[]";
  next.updated();
  next.destroyed();
  const last = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(last.sent, []);
});

// LiveView recovers a form of the same id by itself, whatever the record is
// by then; one with a version is put back by this hook, against that version.
test("a form with its record's version is left out of LiveView's own recovery", () => {
  const b = browser();
  const hook = host(b, page(), "k", ["t1", "t2"], ["versioned", "plain"]);
  hook.destroyed();
  assert.equal(hook.forms[0].attrs["phx-auto-recover"], "ignore");
  assert.equal(hook.forms[1].attrs["phx-auto-recover"], undefined);
});

// The project page in a window: its first form is the status picker, which
// writes on a change. Sent back, it puts an old status over a newer one.
test("a form that writes at once is not kept, its window still comes back", () => {
  const b = browser();
  const root = page();
  const first = host(b, root, "k", ["project"], ["writes"]);
  first.destroyed();
  assert.equal(first.kept.values[0].length, 0);
  const next = host(b, root, "k", []);
  b.tick();
  assert.deepEqual(next.sent, given("project"));
  assert.deepEqual(next.replayed, [undefined]);
});
