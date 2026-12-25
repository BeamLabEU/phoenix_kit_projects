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
  const heard = [];
  const document = new Proxy({ addEventListener: (type, f) => { if (type === "input" || type === "change") heard.push([type, f]); } }, {
    get: (t, k) => (k in t ? t[k] : stub())
  });
  // An input (or change) event as the document hears it.
  b.fire = (target, as = "input") => heard.forEach(([type, f]) => type === as && f({ type, target }));
  const location = { get href() { return b.href; } };
  const window = { document, location, addEventListener() {}, removeEventListener() {} };
  window.window = window;
  const ctx = vm.createContext({
    window, document, console, location, CSS: { escape: (s) => s },
    Date: { now: () => b.now },
    setTimeout: (f) => b.timers.push(f), clearTimeout: (n) => { b.timers[n - 1] = null; },
    MutationObserver: function () { return stub(); },
    Event: function (type) { this.type = type; },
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
  // A value is typed by the person unless it is given as `{ value }`, with
  // the record's `version` where the form has one.
  const dialogOf = (typedOr) => {
    const untouched = typeof typedOr === "object";
    const { value, version } = untouched ? typedOr : { value: typedOr, version: typedOr === "versioned" ? "v1" : null };
    const field = { name: "title", type: "text", value, getAttribute: () => null };
    const words = { name: "words", type: "text", value: version || "", getAttribute: () => null };
    const attrs = { "data-pkp-version": version, "phx-auto-recover": value === "writes" ? "ignore" : undefined };
    const form = {
      elements: [field, words], attrs, getAttribute: (k) => attrs[k], setAttribute: (k, v) => { attrs[k] = v; },
      querySelectorAll: (s) => form.elements.filter((el) => s === `[name="${el.name}"]`)
    };
    form.elements.forEach((el) => { el.form = form; el.fired = 0; el.dispatchEvent = () => { el.fired += 1; b.fire(el); }; });
    const button = {};
    const note = { hidden: true, querySelector: () => button };
    if (!untouched && value !== "writes") b.fire(field);
    return {
      field, words, note, button,
      closest: () => view,
      querySelector: (s) => {
        if (s === "[data-pkp-kept-note]") return note;
        if (s === "form[phx-change]") return form;
        return s.endsWith(TYPED_FORM) && attrs["phx-auto-recover"] !== "ignore" ? form : null;
      },
      querySelectorAll: () => []
    };
  };
  const dialogs = typed.map(dialogOf);
  view.querySelectorAll = () => dialogs;
  const hook = Object.create(b.hook);
  hook.sent = [];
  // `answer(frames)`: the server's answer, with the windows the page shows by
  // then (none given: the host did not take ours).
  hook.pushEvent = (name, payload, answered) => {
    hook.sent.push([name, JSON.parse(JSON.stringify(payload))]);
    hook.answer = (frames) => { hook.now(frames); if (answered) answered(null, 1); };
  };
  hook.now = (frames, values) => {
    if (frames) hook.el.dataset.frames = JSON.stringify(frames);
    if (values) dialogs.splice(0, dialogs.length, ...values.map(dialogOf));
    hook.updated();
  };
  hook.replayed = [];
  hook.replay = (kept) => hook.replayed.push(kept.values[0] && kept.values[0][0] && kept.values[0][0].value);
  hook.el = { id, isConnected: true, dataset: { frames: JSON.stringify(frames) }, closest: () => view };
  hook.dialogs_ = dialogs;
  hook.forms = dialogs.map((d) => d.querySelector("form[phx-change]"));
  hook.mounted();
  return hook;
}

const given = (...frames) => [["pkp_restore_stack", { frames, typed: true }]];
const givenUntyped = (...frames) => [["pkp_restore_stack", { frames, typed: false }]];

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
  assert.deepEqual(next.sent, givenUntyped("project"));
  assert.deepEqual(next.replayed, [undefined]);
});

// A task's window comes back by the address, before ours: the host refuses the
// copy, and the page is what counts from then on.
function refused(b, root) {
  host(b, root, "k", ["view"], ["old"]).destroyed();
  const hook = host(b, root, "k", []);
  hook.now(["view again"], ["old"]);
  b.tick();
  assert.deepEqual(hook.sent, given("view"));
  hook.answer();
  return hook;
}

const next = (b, root) => {
  const hook = host(b, root, "k", []);
  b.tick();
  return hook;
};

test("after a refused copy, a window closed before the next drop stays closed", () => {
  const b = browser();
  const root = page();
  const hook = refused(b, root);
  hook.now([], []);
  hook.destroyed();
  assert.deepEqual(next(b, root).sent, []);
});

test("after a refused copy, a form opened before the next drop comes back with its text", () => {
  const b = browser();
  const root = page();
  const hook = refused(b, root);
  hook.now(["view again", "form"], ["old", "typed since"]);
  hook.destroyed();
  const last = next(b, root);
  assert.deepEqual(last.sent, given("view again", "form"));
  assert.equal(last.giving.values[1][0].value, "typed since");
});

test("before the answer: what the page reopened by itself does not replace the copy", () => {
  const b = browser();
  const root = page();
  host(b, root, "k", ["view", "form"], ["old", "typed"]).destroyed();
  const hook = host(b, root, "k", []);
  hook.now(["view again"], ["old"]);
  b.tick();
  hook.destroyed();
  const last = next(b, root);
  assert.deepEqual(last.sent, given("view", "form"));
  assert.equal(last.giving.values[1][0].value, "typed");
});

test("before the answer: a window closed meanwhile stays closed, another one opened is kept", () => {
  for (const [frames, values] of [[[], []], [["other"], ["new"]]]) {
    const b = browser();
    const root = page();
    host(b, root, "k", ["view", "form"], ["old", "typed"]).destroyed();
    const hook = host(b, root, "k", []);
    hook.now(["view again"], ["old"]);
    b.tick();
    hook.now(frames, values);
    hook.destroyed();
    assert.deepEqual(next(b, root).sent, frames.length ? given(...frames) : []);
  }
});

test("the windows are back, one not filled in yet: its copy goes on, the other's is the page's", () => {
  const b = browser();
  const root = page();
  host(b, root, "k", ["t1", "t2"], ["one", "two"]).destroyed();
  const hook = next(b, root);
  hook.answer(["t1", "t2"]);
  hook.now(null, ["one, typed on", "server"]);
  hook.given = [true];
  hook.destroyed();
  const last = next(b, root);
  assert.deepEqual(last.sent, given("t1", "t2"));
  assert.deepEqual(last.giving.values.map((v) => v[0].value).join("|"), "one, typed on|two");
});

// The task in the address is open again before the copy goes back: the host
// replaces that window only for the sake of what was typed in it.
test("the host is told whether anything was typed", () => {
  for (const [value, sent] of [[{ value: "server" }, givenUntyped("view")], ["typed", given("view")]]) {
    const b = browser();
    const root = page();
    host(b, root, "k", ["view"], [value]).destroyed();
    const hook = host(b, root, "k", []);
    hook.now(["view again"], [value]);
    b.tick();
    assert.deepEqual(hook.sent, sent);
  }
});

// One window dropped and back, its form then as the server has it (`after`).
function cycle(b, root, hook, after) {
  hook.destroyed();
  const back = host(b, root, "k", []);
  delete back.replay;
  b.tick();
  back.answer(back.sent[0][1].frames);
  back.now(null, [after]);
  b.tick();
  return Object.assign(back, { dialog: back.dialogs_[0] });
}

const saved = (value, version) => ({ value, version });

test("a form nobody touched comes back as the server has it, without the note", () => {
  const b = browser();
  const root = page();
  const { dialog } = cycle(b, root, host(b, root, "k", ["t"], [saved("old", "v1")]), saved("by another", "v2"));
  assert.equal(dialog.field.value, "by another");
  assert.equal(dialog.field.fired + dialog.words.fired, 0);
  assert.equal(dialog.note.hidden, true);
});

test("the same for a form without a version", () => {
  const b = browser();
  const root = page();
  const { dialog } = cycle(b, root, host(b, root, "k", ["t"], [saved("old", null)]), saved("by another", null));
  assert.equal(dialog.field.value, "by another");
  assert.equal(dialog.field.fired + dialog.words.fired, 0);
});

test("a touched one: the note, and its button puts back only what the person typed", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("old", "v1")]);
  hook.dialogs_[0].field.value = "mine";
  b.fire(hook.dialogs_[0].field);
  const { dialog } = cycle(b, root, hook, saved("by another", "v2"));
  assert.equal(dialog.field.value, "by another");
  assert.equal(dialog.note.hidden, false);
  dialog.button.onclick();
  assert.equal(dialog.field.value, "mine");
  assert.equal(dialog.words.value, "v2");
});

test("a touched one, nobody else saved: the text is back, and counts at the next drop too", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("old", "v1")]);
  hook.dialogs_[0].field.value = "mine";
  b.fire(hook.dialogs_[0].field);
  const first = cycle(b, root, hook, saved("old", "v1"));
  assert.equal(first.dialog.field.value, "mine");
  assert.equal(first.dialog.note.hidden, true);
  const second = cycle(b, root, first, saved("by another", "v2"));
  assert.equal(second.dialog.note.hidden, false);
  second.dialog.button.onclick();
  assert.equal(second.dialog.field.value, "mine");
  assert.equal(second.dialog.words.value, "v2");
});

// Closed before the script has looked at the page again (it looks every 200 ms).
test("a window that came back, closed at once, another opened: the next drop keeps the other", () => {
  for (const reopened of [null, ["a again"]]) {
    const b = browser();
    const root = page();
    host(b, root, "k", ["a"], ["old"]).destroyed();
    const hook = host(b, root, "k", []);
    delete hook.replay;
    if (reopened) hook.now(reopened, [{ value: "old" }]);
    b.tick();
    hook.answer(["a"]);
    hook.now([], []);
    hook.now(["b"], ["new"]);
    hook.destroyed();
    assert.deepEqual(next(b, root).sent, given("b"));
  }
});

test("after a refused copy, text typed in the reopened window wins at the next drop", () => {
  const b = browser();
  const root = page();
  const hook = refused(b, root);
  hook.dialogs_[0].field.value = "typed since";
  b.fire(hook.dialogs_[0].field);
  hook.destroyed();
  const last = next(b, root);
  assert.deepEqual(last.sent, given("view again"));
  assert.equal(last.giving.values[0][0].value, "typed since");
});

test("a choice changed without typing counts as the person's", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("old", "v1")]);
  hook.dialogs_[0].field.value = "chosen";
  b.fire(hook.dialogs_[0].field, "change");
  const { dialog } = cycle(b, root, hook, saved("old", "v1"));
  assert.equal(dialog.field.value, "chosen");
});

test("text put back with the note's button counts at the next drop", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("old", "v1")]);
  hook.dialogs_[0].field.value = "mine";
  b.fire(hook.dialogs_[0].field);
  const first = cycle(b, root, hook, saved("by another", "v2"));
  first.dialog.button.onclick();
  const { dialog } = cycle(b, root, first, saved("by a third", "v3"));
  assert.equal(dialog.field.value, "by a third");
  assert.equal(dialog.note.hidden, false);
  dialog.button.onclick();
  assert.equal(dialog.field.value, "mine");
  assert.equal(dialog.words.value, "v3");
});
