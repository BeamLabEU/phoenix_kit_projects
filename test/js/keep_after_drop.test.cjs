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

// `copies`: how many times the page has loaded the script.
function browser(copies = 1) {
  const b = { now: 1000, href: "http://site/orders/1", timers: [] };
  const heard = [];
  const watching = [];
  // What the page's observers see: an element that came in, an attribute that
  // LiveView gave another value.
  b.added = (node) => watching.forEach(([answer, on]) => on.childList && answer([{ type: "childList", target: node, addedNodes: [node] }]));
  b.changed = (target, name) => watching.forEach(([answer, on]) => (on.attributeFilter || []).includes(name) && answer([{ type: "attributes", target, attributeName: name, addedNodes: [] }]));
  const document = new Proxy({ addEventListener: (type, f) => { if (["input", "change", "click", "submit"].includes(type)) heard.push([type, f]); } }, {
    get: (t, k) => (k in t ? t[k] : stub())
  });
  // An input (or change) event as the document hears it.
  // `e`: what else the event has.
  b.fire = (target, as = "input", e = {}) => heard.forEach(([type, f]) => type === as && f(Object.assign({ type, target }, e)));
  b.document = document;
  const location = { get href() { return b.href; } };
  const window = { document, location, addEventListener() {}, removeEventListener() {}, dispatchEvent() {} };
  window.window = window;
  const ctx = vm.createContext({
    window, document, console, location, CSS: { escape: (s) => s },
    Date: { now: () => b.now },
    setTimeout: (f) => b.timers.push(f), clearTimeout: (n) => { b.timers[n - 1] = null; },
    MutationObserver: function (answer) { return { observe: (_el, on) => watching.push([answer, on]), disconnect() {} }; },
    Event: function (type) { this.type = type; },
    CustomEvent: function (type) { this.type = type; },
    getComputedStyle: () => stub(), navigator: stub(), history: stub()
  });
  const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");
  for (let i = 0; i < copies; i += 1) vm.runInContext(src, ctx);
  b.tick = () => b.timers.splice(0).forEach((f) => f && f());
  b.hook = window.PhoenixKitProjectsHooks.PkpKeepStack;
  b.boxes = window.PhoenixKitProjectsHooks.PkpCheckBoxes;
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
      querySelector: (s) => (s === "[data-pkp-kept-note]" ? note : null),
      querySelectorAll: (s) => form.elements.filter((el) => s === `[name="${el.name}"]`)
    };
    form.elements.forEach((el) => { el.form = form; el.fired = 0; el.dispatchEvent = () => { el.fired += 1; b.fire(el); }; });
    // The note as the page draws it: its words, its button, and the line that
    // says a Save did not happen.
    const [button, words_, unsaved] = [{}, { hidden: false }, { hidden: true }];
    const parts_ = { "[data-pkp-apply-kept]": button, "[data-pkp-kept-words]": words_, "[data-pkp-not-saved]": unsaved };
    const note = { hidden: true, words: words_, unsaved, querySelector: (sel) => parts_[sel] || null };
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
// by then: an older text over a newer save; a new record's without its
// description; and one it still remembers into every window opened later.
test("a window's form is left out of LiveView's own recovery, a new record's too", () => {
  const b = browser();
  const hook = host(b, page(), "k", ["t1", "t2"], ["versioned", "plain"]);
  hook.destroyed();
  assert.equal(hook.forms[0].attrs["phx-auto-recover"], "ignore");
  assert.equal(hook.forms[1].attrs["phx-auto-recover"], "ignore");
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

// The second copy's hooks are the ones in use, so it is the second that must
// have heard the typing.
test("the script loaded twice keeps what was typed as one copy does", () => {
  const [one, two] = [1, 2].map((copies) => {
    const b = browser(copies);
    const root = page();
    const hook = host(b, root, "k", ["t"], [saved("old", "v1")]);
    hook.dialogs_[0].field.value = "mine";
    b.fire(hook.dialogs_[0].field);
    const { dialog } = cycle(b, root, hook, saved("old", "v1"));
    return [dialog.field.value, dialog.field.fired, dialog.words.fired, dialog.note.hidden];
  });
  assert.equal(two[0], "mine");
  assert.deepEqual(two, one);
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

// ── Kept fields the server has not drawn yet ─────────────────────────
//
// The form of `hook`'s window as a page with fields that come and go: `add`
// draws one (`on`: its language), `lang` is the open language tab.
function drawn(b, hook, version = "v1", lang = null) {
  const d = hook.dialogs_[0];
  const form = d.field.form;
  const live = { lang, asked: [] };
  const add = (name, value, on = null) => {
    const el = { name, type: "text", value, form, fired: 0, getAttribute: () => null };
    el.closest = (s) => (s === "[data-pkp-lang]" && on ? { getAttribute: () => on } : null);
    el.dispatchEvent = () => { el.fired += 1; b.fire(el); };
    form.elements.push(el);
    return el;
  };
  const drop = (el) => form.elements.splice(form.elements.indexOf(el), 1);
  const query = d.querySelector;
  // `live.there`: false while the window is there and its form is not yet,
  // "joining" while the form is there and its view is not connected.
  live.there = true;
  d.querySelector = (s) => {
    if (s === "[data-pkp-lang]") return live.lang && live.there ? { getAttribute: () => live.lang } : null;
    if (s.endsWith(TYPED_FORM) && (!live.there || (live.there === "joining" && s.includes(".phx-connected")))) return null;
    return query(s);
  };
  hook.pushEventTo = (to, name, payload) => { assert.equal(to, form); live.asked.push([name, payload.lang]); };
  form.attrs["data-pkp-version"] = version;
  return Object.assign(live, { d, form, add, drop });
}

function type(b, el, value) {
  el.value = value;
  b.fire(el);
}

// Drops `hook`'s window and brings it back up to the point where the values
// go in; `prepare(view)` shapes the new form before that.
function bringBack(b, root, hook, version, prepare) {
  hook.destroyed();
  const back = host(b, root, "k", []);
  delete back.replay;
  b.tick();
  back.answer(back.sent[0][1].frames);
  back.now(null, [saved("server", version)]);
  const view = drawn(b, back, version);
  prepare(view);
  b.tick();
  return Object.assign(view, { hook: back });
}

function repeatTyped(b, root) {
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const view = drawn(b, hook);
  type(b, view.add("repeat", "none"), "custom");
  type(b, view.add("every", "1"), "3");
  type(b, view.add("unit", "week"), "day");
  return hook;
}

test("a field the server draws only after another one is put back when it is there", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => { v.repeat = v.add("repeat", "none"); });
  assert.equal(view.repeat.value, "custom");
  assert.equal(view.d.note.hidden, true);
  const every = view.add("every", "1");
  const unit = view.add("unit", "week");
  b.tick();
  assert.deepEqual([every.value, unit.value], ["3", "day"]);
  assert.equal(every.fired + unit.fired, 1);
  assert.equal(view.d.note.hidden, true);
  // Done: nothing more goes in later.
  every.value = "5";
  for (let i = 0; i < 40; i++) b.tick();
  assert.equal(every.value, "5");
  assert.equal(view.d.note.hidden, true);
});

test("a field that never gets its place: the note after a few seconds, its button tries again", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => v.add("repeat", "none"));
  for (let i = 0; i < 40; i++) b.tick();
  assert.equal(view.d.note.hidden, false);
  const every = view.add("every", "1");
  view.add("unit", "week");
  b.tick();
  assert.equal(every.value, "1");
  view.d.button.onclick();
  assert.equal(every.value, "3");
  assert.equal(view.d.note.hidden, true);
});

test("waiting ends when the person touches the form, with the note", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => { v.repeat = v.add("repeat", "none"); });
  type(b, view.repeat, "week");
  assert.equal(view.d.note.hidden, false);
  const every = view.add("every", "1");
  b.tick();
  assert.equal(every.value, "1");
});

test("nothing goes in late over a newer record, nor into a closed window", () => {
  for (const how of ["newer", "closed", "replaced"]) {
    const b = browser();
    const root = page();
    const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => v.add("repeat", "none"));
    const every = view.add("every", "1");
    if (how === "newer") view.form.attrs["data-pkp-version"] = "v2";
    if (how === "closed") view.d.isConnected = false;
    if (how === "replaced") view.d.querySelector = () => null;
    b.tick();
    assert.equal(every.value, "1", how);
    if (how === "newer") assert.equal(view.d.note.hidden, false);
  }
});

test("dropped again while waiting: what had no place yet is not lost", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => v.add("repeat", "none"));
  const again = bringBack(b, root, view.hook, "v1", (v) => { v.repeat = v.add("repeat", "none"); });
  assert.equal(again.repeat.value, "custom");
  const every = again.add("every", "1");
  again.add("unit", "week");
  b.tick();
  assert.equal(every.value, "3");
});

// Typed on "en", then on "et" (its fields replace the others), dropped with
// "et" open.
function twoLanguages(b, root) {
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const view = drawn(b, hook, "v1", "en");
  const en = view.add("words[title]", "Hello", "en");
  type(b, en, "Hello there");
  view.drop(en);
  view.lang = "et";
  type(b, view.add("words[et][title]", "", "et"), "Tere");
  return hook;
}

test("text typed on two language tabs: each goes back on its own, the person's tab is open at the end", () => {
  const b = browser();
  const root = page();
  let en;
  const view = bringBack(b, root, twoLanguages(b, root), "v1", (v) => {
    v.lang = "en";
    en = v.add("words[title]", "Hello", "en");
  });
  assert.equal(en.value, "Hello there");
  assert.deepEqual(view.asked, [["switch_language", "et"]]);
  view.drop(en);
  view.lang = "et";
  const et = view.add("words[et][title]", "", "et");
  b.tick();
  assert.equal(et.value, "Tere");
  for (let i = 0; i < 40; i++) b.tick();
  assert.equal(view.asked.length, 1);
  assert.equal(view.d.note.hidden, true);
});

test("another person's save and text on another tab: only the note, its button opens the tab", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  type(b, drawn(b, hook, "v1", "et").add("words[et][title]", "", "et"), "Tere");
  const view = bringBack(b, root, hook, "v2", (v) => { v.lang = "en"; });
  assert.equal(view.d.note.hidden, false);
  assert.deepEqual(view.asked, []);
  view.d.button.onclick();
  assert.deepEqual(view.asked, [["switch_language", "et"]]);
  view.lang = "et";
  const et = view.add("words[et][title]", "newer", "et");
  b.tick();
  assert.equal(et.value, "Tere");
});

// The rich editors of a drawn form, as the script reads them: `text` is in the
// editor, `server` what the server had rendered.
function editors(b, view) {
  const list = [];
  const one = (sel) => list.find((e) => sel.includes(`"${e.id}"`));
  const all = view.d.querySelectorAll;
  const query = view.d.querySelector;
  view.d.querySelectorAll = (s) => (s === "[data-editor-id]" ? list.map((e) => e.ed) : all(s));
  view.d.querySelector = (s) => {
    if (s.includes("data-leaf-sync-input=")) return (one(s) || {}).sync || null;
    if (s.includes("data-editor-id=")) return (one(s) || {}).ed || null;
    return query(s);
  };
  return {
    put(id, lang, server, text = server) {
      const sync = { type: "hidden", value: text, form: view.form, fired: 0, getAttribute: (k) => (k === "value" ? server : null) };
      sync.dispatchEvent = () => { sync.fired += 1; b.fire(sync); };
      const ed = { dataset: { editorId: id }, querySelector: () => null, closest: () => ({ getAttribute: () => lang }) };
      list.splice(0, list.length, { id, ed, sync });
      return sync;
    },
    // The editor on the page with an input that was there before it.
    swap(sync) { list[0].sync = sync; },
    // The person presses a language tab.
    leave() {
      b.fire({ closest: (s) => (s.includes("switch_language") ? {} : s.startsWith("dialog") ? view.d : null) }, "click");
    }
  };
}

test("a description typed on a language tab that was left comes back too", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = drawn(b, hook, "v1", "en");
  const typed = editors(b, first);
  typed.put("text--en", "en", "", "some text");
  typed.leave();
  first.lang = "et";
  typed.put("text--et", "et", "");
  let back;
  const view = bringBack(b, root, hook, "v1", (v) => {
    v.lang = "en";
    back = editors(b, v);
    v.sync = back.put("text--en", "en", "");
  });
  assert.equal(view.sync.value, "some text");
  assert.deepEqual(view.asked, [["switch_language", "et"]]);
  // The next drop, with the person's tab open again: still there.
  view.lang = "et";
  back.put("text--et", "et", "");
  b.tick();
  const again = bringBack(b, root, view.hook, "v1", (v) => {
    v.lang = "en";
    v.sync = editors(b, v).put("text--en", "en", "");
  });
  assert.equal(again.sync.value, "some text");
});

test("a tab left and opened again: its description still counts as changed", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = drawn(b, hook, "v1", "en");
  const typed = editors(b, first);
  typed.put("text--en", "en", "", "some text");
  typed.leave();
  // Drawn by the server from what it had heard, then typed on.
  typed.put("text--en", "en", "some text", "some text more");
  const view = bringBack(b, root, hook, "v1", (v) => {
    v.lang = "en";
    v.sync = editors(b, v).put("text--en", "en", "");
  });
  assert.equal(view.sync.value, "some text more");
});

test("another choice made while waiting: the note's button brings the kept one with all it draws", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => { v.repeat = v.add("repeat", "none"); });
  view.repeat.tagName = "SELECT";
  type(b, view.repeat, "week");
  view.d.button.onclick();
  assert.equal(view.repeat.value, "custom");
  const every = view.add("every", "1");
  b.tick();
  assert.equal(every.value, "3");
});

// Dropped with "et" open and text on three tabs; back on "en".
function threeLanguages(b, root) {
  const hook = twoLanguages(b, root);
  const form = hook.dialogs_[0].field.form;
  const ru = { name: "words[ru][title]", type: "text", value: "Привет", form, getAttribute: () => null };
  ru.closest = () => ({ getAttribute: () => "ru" });
  b.fire(ru);
  return hook;
}

test("the person's own tab is opened last, after another drop on the way as well", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, threeLanguages(b, root), "v1", (v) => { v.lang = "en"; v.add("words[title]", "Hello", "en"); });
  assert.deepEqual(view.asked, [["switch_language", "ru"]]);
  view.lang = "ru";
  const again = bringBack(b, root, view.hook, "v1", (v) => { v.lang = "en"; v.add("words[title]", "Hello", "en"); });
  assert.deepEqual(again.asked, [["switch_language", "ru"]]);
  again.lang = "ru";
  const ru = again.add("words[ru][title]", "", "ru");
  b.tick();
  assert.equal(ru.value, "Привет");
  assert.deepEqual(again.asked, [["switch_language", "ru"], ["switch_language", "et"]]);
});

test("the person presses another tab while the texts go back: no more tabs open, the note", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, twoLanguages(b, root), "v1", (v) => { v.lang = "en"; v.add("words[title]", "Hello", "en"); });
  view.lang = "ru";
  b.tick();
  b.tick();
  assert.equal(view.asked.length, 1);
  assert.equal(view.d.note.hidden, false);
});

test("a debounced field is sent before its tab is left", () => {
  const b = browser();
  const root = page();
  const sent = [];
  bringBack(b, root, twoLanguages(b, root), "v1", (v) => {
    v.lang = "en";
    const en = v.add("words[title]", "Hello", "en");
    en.getAttribute = (k) => (k === "phx-debounce" ? "300" : null);
    en.dispatchEvent = (e) => sent.push(e.type);
  });
  assert.deepEqual(sent, ["input", "blur"]);
});

test("a field the person did not change and that is gone: no waiting, no note", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const view = drawn(b, hook);
  view.add("extra", "1");
  type(b, view.add("repeat", "none"), "week");
  const back = bringBack(b, root, hook, "v1", (v) => { v.repeat = v.add("repeat", "none"); });
  assert.equal(back.repeat.value, "week");
  for (let i = 0; i < 40; i++) b.tick();
  assert.equal(back.d.note.hidden, true);
});

// On a slow line the window is on the page before its form: the open language
// is not known yet, nor is there a place for anything.
for (const what of ["description", "field", "both"]) {
  test(`the window is there and its form is not yet: ${what}`, () => {
    const b = browser();
    const root = page();
    const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
    const first = drawn(b, hook, "v1", "en");
    if (what !== "field") editors(b, first).put("text--en", "en", "", "some text");
    if (what !== "description") type(b, first.add("words[title]", "Hello", "en"), "Hello there");
    const view = bringBack(b, root, hook, "v1", (v) => { v.there = false; v.lang = "en"; });
    for (let i = 0; i < 3; i++) b.tick();
    view.there = true;
    const sync = editors(b, view).put("text--en", "en", "");
    const title = view.add("words[title]", "Hello", "en");
    b.tick();
    assert.equal(sync.value, what === "field" ? "" : "some text");
    assert.equal(title.value, what === "description" ? "Hello" : "Hello there");
    assert.equal(view.d.note.hidden, true);
    assert.deepEqual(view.asked, []);
  });
}

test("time runs out with a form that never connects: the note, not silence", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => { v.there = "joining"; v.repeat = v.add("repeat", "none"); });
  for (let i = 0; i < 60; i++) b.tick();
  assert.equal(view.repeat.value, "none");
  assert.equal(view.d.note.hidden, false);
});

for (const lang of ["en", null]) {
  test(`time runs out for an editor that is not drawn: the note (language: ${lang})`, () => {
    const b = browser();
    const root = page();
    const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
    editors(b, drawn(b, hook, "v1", lang)).put("text", lang, "", "some text");
    const view = bringBack(b, root, hook, "v1", (v) => { v.lang = lang; });
    for (let i = 0; i < 90; i++) b.tick();
    assert.equal(view.d.note.hidden, false);
    const sync = editors(b, view).put("text", lang, "");
    view.d.button.onclick();
    assert.equal(sync.value, "some text");
  });
}

test("a language tab is asked for once, however long the server takes", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, twoLanguages(b, root), "v1", (v) => { v.lang = "en"; v.add("words[title]", "Hello", "en"); });
  for (let i = 0; i < 10; i++) b.tick();
  assert.deepEqual(view.asked, [["switch_language", "et"]]);
});

// ── The small forms beside the main one ──────────────────────────────
//
// A condition's mode, check and number stand in the main form's window but
// belong to forms of their own (`form=`), each with a `data-pkp-part`.
function parts(b, view) {
  const forms = {};
  view.d.querySelectorAll = (s) => {
    const m = s.match(/^form\[data-pkp-part="(.*)"\]$/);
    return m ? (forms[m[1]] ? [forms[m[1]]] : []) : [];
  };
  view.form.closest = () => view.d;
  const events = [];
  return {
    events,
    // `loose`: a condition known by its place in the list only.
    add(part, name, value, tagName = "INPUT", loose = false) {
      const form = {
        elements: [], getAttribute: (k) => (k === "data-pkp-part" ? part : null),
        closest: (s) => (s.startsWith("dialog") ? view.d : null)
      };
      const el = { name, type: "text", value, form, tagName, getAttribute: () => null, closest: (s) => (loose && s === "[data-pkp-loose]" ? {} : null) };
      el.dispatchEvent = () => { events.push([part, el.value]); b.fire(el); };
      form.elements.push(el);
      forms[part] = form;
      return el;
    },
    drop(part) { delete forms[part]; }
  };
}

test("a condition's number the person changed goes back into its own form, the rest stays", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = parts(b, drawn(b, hook));
  first.add("mode:1", "mode", "system");
  first.add("mode:2", "mode", "manual");
  type(b, first.add("param:1:percent", "value", "50"), "30");
  let back;
  const view = bringBack(b, root, hook, "v1", (v) => {
    back = parts(b, v);
    v.mode = back.add("mode:1", "mode", "system");
    v.number = back.add("param:1:percent", "value", "50");
    v.other = back.add("param:2:percent", "value", "50");
  });
  assert.equal(view.number.value, "30");
  assert.equal(view.other.value, "50");
  assert.deepEqual(back.events, [["param:1:percent", "30"]]);
  assert.equal(view.d.note.hidden, true);
});

test("a condition handed to the system: mode, then the check, then its number, as each is drawn", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = parts(b, drawn(b, hook));
  type(b, first.add("param:1:percent", "value", "100"), "30");
  type(b, first.add("pick:1", "check_key", "a", "SELECT"), "paid");
  type(b, first.add("mode:1", "mode", "manual", "SELECT"), "system");
  let back;
  bringBack(b, root, hook, "v1", (v) => { back = parts(b, v); back.add("mode:1", "mode", "manual"); });
  assert.deepEqual(back.events, [["mode:1", "system"]]);
  back.add("pick:1", "check_key", "a");
  b.tick();
  back.add("param:1:percent", "value", "100");
  b.tick();
  assert.deepEqual(back.events, [["mode:1", "system"], ["pick:1", "paid"], ["param:1:percent", "30"]]);
});

test("a condition changed by another person meanwhile: the note, and the button brings mine", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  type(b, parts(b, drawn(b, hook)).add("param:1:percent", "value", "50"), "30");
  const view = bringBack(b, root, hook, "v2", (v) => { v.number = parts(b, v).add("param:1:percent", "value", "80"); });
  assert.equal(view.number.value, "80");
  assert.equal(view.d.note.hidden, false);
  view.d.button.onclick();
  assert.equal(view.number.value, "30");
});

test("a condition's box touched while the rest goes back: the waiting ends with the note", () => {
  const b = browser();
  const root = page();
  let back;
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => { v.add("repeat", "none"); back = parts(b, v); });
  type(b, back.add("mode:1", "mode", "manual", "SELECT"), "system");
  assert.equal(view.d.note.hidden, false);
});

test("a box that is gone by the time of the drop is not kept", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = parts(b, drawn(b, hook));
  type(b, first.add("param:1:percent", "value", "50"), "30");
  type(b, first.add("mode:1", "mode", "system", "SELECT"), "manual");
  first.drop("param:1:percent");
  let back;
  const view = bringBack(b, root, hook, "v1", (v) => { back = parts(b, v); back.add("mode:1", "mode", "system"); });
  for (let i = 0; i < 40; i++) b.tick();
  assert.deepEqual(back.events, [["mode:1", "manual"]]);
  assert.equal(view.d.note.hidden, true);
});

test("a condition's number is sent at once: an answer about another box would redraw it", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  type(b, parts(b, drawn(b, hook)).add("param:1:percent", "value", "50"), "30");
  const sent = [];
  bringBack(b, root, hook, "v1", (v) => {
    const number = parts(b, v).add("param:1:percent", "value", "50");
    number.getAttribute = (k) => (k === "phx-debounce" ? "300" : null);
    number.dispatchEvent = (e) => sent.push(e.type);
  });
  assert.deepEqual(sent, ["input", "blur"]);
});

test("two conditions, all boxes drawn: the check before its number, each number its own", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = parts(b, drawn(b, hook));
  type(b, first.add("param:1:percent", "value", "50"), "30");
  type(b, first.add("param:2:percent", "value", "50"), "70");
  type(b, first.add("pick:1", "check_key", "a", "SELECT"), "paid");
  let back;
  bringBack(b, root, hook, "v1", (v) => {
    back = parts(b, v);
    back.add("param:1:percent", "value", "50");
    back.add("param:2:percent", "value", "50");
    back.add("pick:1", "check_key", "a");
  });
  assert.deepEqual(back.events, [["pick:1", "paid"], ["param:1:percent", "30"], ["param:2:percent", "70"]]);
});

// ── What is remembered per element, and an element that is handed on ──

// The editor's hidden input as a browser has it: its `value` attribute follows
// what Leaf writes, and a tab change KEEPS it and gives it the next editor's
// id and value.
function keptInput(b, view) {
  const list = editors(b, view);
  let sync = null;
  const query = view.form.querySelector;
  view.form.querySelector = (s) => (s.startsWith("[data-editor-id=") ? view.d.querySelector(s) : query(s));
  const draw = (id, lang, value) => {
    const fresh = list.put(id, lang, value);
    if (!sync) {
      sync = Object.assign(fresh, { nodeType: 1, dataset: {}, closest: (q) => (q === "form" ? view.form : null), matches: (s) => s === "input[data-leaf-sync-input]" });
      sync.getAttribute = (k) => (k === "value" ? sync.value : null);
      sync.dataset.leafSyncInput = id;
      return b.added(sync);
    }
    list.swap(sync);
    sync.value = value;
    sync.dataset.leafSyncInput = id;
    b.changed(sync, "data-leaf-sync-input");
  };
  return { draw, leave: list.leave, write: (text) => { sync.value = text; }, sync: () => sync };
}

function secondTab(b, root, typed) {
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const view = drawn(b, hook, "v1", "en");
  const input = keptInput(b, view);
  input.draw("text--en", "en", "words from before");
  input.leave();
  view.lang = "et";
  input.draw("text--et", "et", "");
  if (typed) input.write(typed);
  return hook;
}

test("a tab change that keeps the editor's input: what is typed on the second tab is the person's", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, secondTab(b, root, "uus tekst"), "v1", (v) => {
    v.lang = "et";
    v.sync = editors(b, v).put("text--et", "et", "");
  });
  assert.equal(view.sync.value, "uus tekst");
  assert.equal(view.d.note.hidden, true);
});

test("the same with nothing typed: another person's text there stays, without the note", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, secondTab(b, root, null), "v2", (v) => {
    v.lang = "et";
    v.sync = editors(b, v).put("text--et", "et", "nende tekst");
  });
  assert.equal(view.sync.value, "nende tekst");
  assert.equal(view.d.note.hidden, true);
});

test("back on the first tab, its text drawn again: still held against what the server had at first", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = drawn(b, hook, "v1", "en");
  const input = keptInput(b, first);
  input.draw("text--en", "en", "words from before");
  input.write("my words");
  input.leave();
  first.lang = "et";
  input.draw("text--et", "et", "");
  input.leave();
  first.lang = "en";
  input.draw("text--en", "en", "my words");
  const view = bringBack(b, root, hook, "v1", (v) => {
    v.lang = "en";
    v.sync = editors(b, v).put("text--en", "en", "words from before");
  });
  assert.equal(view.sync.value, "my words");
});

test("Add & next keeps the form: nothing of the task just added goes into the next one", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = drawn(b, hook, "v1", "et");
  const word = first.add("words[et][title]", "", "et");
  type(b, word, "Tere");
  const text = editors(b, first);
  text.put("text--et", "et", "", "tekst");
  text.leave();
  first.drop(word);
  first.lang = "en";
  b.changed(first.form, "data-pkp-entry");
  text.put("text--en", "en", "");
  const view = bringBack(b, root, hook, "v1", (v) => { v.lang = "en"; });
  for (let i = 0; i < 40; i++) b.tick();
  assert.deepEqual(view.asked, []);
  assert.equal(view.d.note.hidden, true);
});

test("Add & next empties the editor's input under the same id: that is the server's, not a change", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  const first = drawn(b, hook, "v1", "en");
  const input = keptInput(b, first);
  input.draw("text--et", "et", "");
  input.leave();
  // Typed before, and drawn by the server from what it had heard.
  input.draw("text--en", "en", "text one");
  const named = first.form.querySelectorAll;
  first.form.querySelectorAll = (s) => (s === "input[data-leaf-sync-input]" ? [input.sync()] : named(s));
  input.write("");
  b.changed(first.form, "data-pkp-entry");
  const view = bringBack(b, root, hook, "v1", (v) => {
    v.lang = "en";
    v.sync = editors(b, v).put("text--en", "en", "");
  });
  assert.equal(view.sync.fired, 0);
  assert.equal(view.d.note.hidden, true);
});

test("Add & next while the texts still go back: the rest is dropped, without the note", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => v.add("repeat", "none"));
  b.changed(view.form, "data-pkp-entry");
  const every = view.add("every", "1");
  for (let i = 0; i < 40; i++) b.tick();
  assert.equal(every.value, "1");
  assert.equal(view.d.note.hidden, true);
});

test("Add & next: the note of the task just added goes with it", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => { v.repeat = v.add("repeat", "none"); });
  type(b, view.repeat, "week");
  assert.equal(view.d.note.hidden, false);
  b.changed(view.form, "data-pkp-entry");
  assert.equal(view.d.note.hidden, true);
});

// ── Save pressed while the values go back ─────────────────────────────

// Presses Save; true when the page's own handler heard it.
function save(b, view, submitter) {
  let heard = true;
  const stop = () => { heard = false; };
  b.fire(view.form, "submit", { submitter, preventDefault() {}, stopPropagation: stop });
  return heard;
}

test("Save waits until everything is back, and goes out once, from the button pressed", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => v.add("repeat", "none"));
  const sent = [];
  view.form.requestSubmit = (by) => { sent.push(by); assert.equal(save(b, view, by), true); };
  const button = { form: view.form };
  assert.equal(save(b, view, button), false);
  assert.equal(save(b, view, button), false);
  const every = view.add("every", "1");
  view.add("unit", "week");
  b.tick();
  assert.equal(every.value, "3");
  assert.deepEqual(sent, [button]);
  assert.equal(save(b, view, button), true);
});

test("Save waited and not everything has a place: the note, nothing is saved", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => v.add("repeat", "none"));
  view.form.requestSubmit = () => assert.fail("saved without what was typed");
  save(b, view, null);
  for (let i = 0; i < 40; i++) b.tick();
  assert.equal(view.d.note.hidden, false);
  assert.equal(view.d.note.words.hidden, false);
  assert.equal(view.d.note.unsaved.hidden, false);
  // Its button puts the rest back; that nothing is saved stays said until Save.
  view.add("every", "1");
  view.add("unit", "week");
  view.d.button.onclick();
  assert.equal(view.d.note.hidden, false);
  assert.equal(view.d.note.words.hidden, true);
  assert.equal(view.d.note.unsaved.hidden, false);
  assert.equal(save(b, view, null), true);
  assert.equal(view.d.note.hidden, true);
});

test("Save waited and the person typed on, or the record is a newer one: told that nothing is saved", () => {
  for (const how of ["typed", "newer"]) {
    const b = browser();
    const root = page();
    const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => { v.repeat = v.add("repeat", "none"); });
    view.form.requestSubmit = () => assert.fail(`${how}: saved without a press`);
    assert.equal(save(b, view, null), false);
    if (how === "typed") type(b, view.repeat, "week");
    if (how === "newer") view.form.attrs["data-pkp-version"] = "v2";
    b.tick();
    assert.equal(view.d.note.hidden, false, how);
    assert.equal(view.d.note.unsaved.hidden, false, how);
    // The next press goes out, and the line goes.
    assert.equal(save(b, view, null), true, how);
    assert.equal(view.d.note.unsaved.hidden, true, how);
  }
});

test("Save waited and all that is left is in the form already: told all the same, with nothing to put back", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => { v.repeat = v.add("repeat", "none"); });
  view.form.requestSubmit = () => assert.fail("saved without a press");
  save(b, view, null);
  view.add("every", "3");
  view.add("unit", "day");
  type(b, view.repeat, "custom");
  assert.equal(view.d.note.hidden, false);
  assert.equal(view.d.note.words.hidden, true);
  assert.equal(view.d.button.hidden, true);
  assert.equal(view.d.note.unsaved.hidden, false);
});

test("a form without the note (a comment's): a press goes out at once, nobody could be told that it did not", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => v.add("repeat", "none"));
  view.form.querySelector = () => null;
  view.form.requestSubmit = () => assert.fail("sent twice");
  assert.equal(save(b, view, null), true);
  view.add("every", "1");
  view.add("unit", "week");
  b.tick();
});

test("no Save was pressed: the note does not speak of one", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, repeatTyped(b, root), "v1", (v) => v.add("repeat", "none"));
  for (let i = 0; i < 40; i++) b.tick();
  assert.equal(view.d.note.hidden, false);
  assert.equal(view.d.note.unsaved.hidden, true);
});

// ── A library task's conditions, known by their place only ────────────

function looseTyped(b, root) {
  const hook = host(b, root, "k", ["t"], [saved("server", "v1")]);
  type(b, parts(b, drawn(b, hook)).add("titles", "titles[d0]", "first", "INPUT", true), "first mine");
  return hook;
}

test("a condition known by its place: over a newer record the note alone, nothing to press", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, looseTyped(b, root), "v2", (v) => { v.first = parts(b, v).add("titles", "titles[d0]", "by another", "INPUT", true); });
  assert.equal(view.d.note.hidden, false);
  assert.equal(view.d.button.hidden, true);
  assert.equal(view.first.value, "by another");
});

test("the same beside a field with a name: the button brings that one, the note stays for the other", () => {
  const b = browser();
  const root = page();
  const hook = looseTyped(b, root);
  type(b, hook.dialogs_[0].field, "mine");
  const view = bringBack(b, root, hook, "v2", (v) => { v.first = parts(b, v).add("titles", "titles[d0]", "by another", "INPUT", true); });
  assert.equal(view.d.button.hidden, false);
  view.d.button.onclick();
  assert.equal(view.d.field.value, "mine");
  assert.equal(view.first.value, "by another");
  assert.equal(view.d.note.hidden, false);
  assert.equal(view.d.button.hidden, true);
});

test("the same record: a condition known by its place goes back", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, looseTyped(b, root), "v1", (v) => { v.first = parts(b, v).add("titles", "titles[d0]", "first", "INPUT", true); });
  assert.equal(view.first.value, "first mine");
  assert.equal(view.d.note.hidden, true);
});

test("the wait for a condition known by its place ends: a button only if the record is the same", () => {
  for (const newer of [false, true]) {
    const b = browser();
    const root = page();
    const view = bringBack(b, root, looseTyped(b, root), "v1", (v) => { parts(b, v); });
    if (newer) view.form.attrs["data-pkp-version"] = "v2";
    else type(b, view.d.words, "typed on");
    b.tick();
    assert.equal(view.d.note.hidden, false);
    assert.equal(view.d.button.hidden, newer);
  }
});

// ── The form as a page of its own ─────────────────────────────────────

test("a condition's box left in focus shows the server's value after the return", () => {
  const b = browser();
  const hook = Object.create(b.boxes);
  const box = (tagName, own, form) => ({
    tagName, value: "typed",
    getAttribute: (k) => (k === "data-pkp-value" ? own : null),
    form: { getAttribute: (k) => ({ "data-pkp-part": "param:1:percent", "data-pkp-value": form })[k] ?? null }
  });
  const back = (el, inside = true) => {
    hook.el = { contains: () => inside };
    b.document.activeElement = el;
    hook.reconnected();
    return el.value;
  };
  assert.equal(back(box("INPUT", "50", null)), "50");
  assert.equal(back(box("INPUT", "", null)), "");
  // LiveView leaves a focused select's attributes alone: its form has it.
  assert.equal(back(box("SELECT", null, "manual")), "manual");
  assert.equal(back(box("INPUT", "50", null), false), "typed");
  assert.equal(back({ tagName: "INPUT", value: "typed", form: null, getAttribute: () => null }), "typed");
});

// ── What was picked for a new record: hidden fields the server draws ──

const WHO = "assignment[assignees][]";

// The picker's hidden fields: an empty one, then one per assignee. `hears`:
// what the form would send, taken at each of its events.
function picker(view, name = WHO) {
  const own = [];
  const draw = (...values) => {
    own.splice(0).forEach((el) => view.drop(el));
    ["", ...values].forEach((value) => own.push(hidden(view, name, value)));
  };
  const shown = () => view.form.elements.filter((el) => el.name === name).map((el) => el.value);
  return { draw, shown };
}

function hidden(view, name, value) {
  const el = Object.assign(view.add(name, value), { type: "hidden" });
  const plainEvent = el.dispatchEvent;
  el.dispatchEvent = () => {
    view.heard = (view.heard || []).concat([view.form.elements.filter((e) => e.type === "hidden").map((e) => [e.name, e.value])]);
    plainEvent();
  };
  el.cloneNode = () => { const copy = hidden(view, name, el.value); view.drop(copy); return copy; };
  el.remove = () => view.drop(el);
  view.form.appendChild = (node) => { view.form.elements.push(node); return node; };
  const [one, all] = [view.form.querySelector, view.form.querySelectorAll];
  const ending = (s) => (s.match(/^input\[type="hidden"\]\[name\$="(.+)"\]$/) || [])[1];
  if (!view.hiddens) {
    view.hiddens = true;
    const found = (end) => view.form.elements.filter((e) => e.type === "hidden" && e.name.endsWith(end));
    view.form.querySelector = (s) => (ending(s) ? found(ending(s))[0] || null : one(s));
    view.form.querySelectorAll = (s) => (ending(s) ? found(ending(s)) : all(s));
  }
  return el;
}

function picked(b, root, version, ...who) {
  const hook = host(b, root, "k", ["t"], [saved("server", version)]);
  const view = drawn(b, hook, version);
  view.who = picker(view);
  view.who.draw(...who);
  return Object.assign(view, { hook });
}

const withPicker = (v) => { v.who = picker(v); v.who.draw(); };
const sentWho = (view) => (view.heard || []).map((form) => form.filter(([name, value]) => name === WHO && value).map(([, value]) => value));
const wait = (b) => { for (let i = 0; i < 40; i++) b.tick(); };

test("a new record's assignees go back, all of them, in their order, once", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, picked(b, root, null, "person:b", "team:a").hook, null, withPicker);
  assert.deepEqual(sentWho(view), [["person:b", "team:a"]]);
  // Sent, not left in the page: what stands there is the server's.
  assert.deepEqual(view.who.shown(), [""]);
  view.who.draw("person:b", "team:a");
  wait(b);
  assert.equal(view.heard.length, 1);
  assert.equal(view.d.note.hidden, true);
});

test("an assignee removed before the drop stays removed", () => {
  const b = browser();
  const root = page();
  const first = picked(b, root, null, "person:a", "person:b");
  first.who.draw("person:b");
  assert.deepEqual(sentWho(bringBack(b, root, first.hook, null, withPicker)), [["person:b"]]);
  const none = picked(b, root, null, "person:a");
  none.who.draw();
  assert.equal(bringBack(b, root, none.hook, null, withPicker).heard, undefined);
});

test("a saved record's assignees are not sent back over it", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, picked(b, root, "v1", "person:a").hook, "v1", withPicker);
  wait(b);
  assert.equal(view.heard, undefined);
});

test("no other hidden field is carried", () => {
  const b = browser();
  const root = page();
  const first = picked(b, root, null, "person:a");
  hidden(first, "assignment[description]", "words");
  hidden(first, "_csrf_token", "secret");
  first.hook.destroyed();
  const names = first.hook.kept.values[0].map((field) => field.name);
  assert.deepEqual(JSON.parse(JSON.stringify(names)), ["[assignees][]"]);
});

test("after Add & next the first task's assignees do not go to the second", () => {
  const b = browser();
  const root = page();
  const first = picked(b, root, null, "person:a");
  first.who.draw();
  b.changed(first.form, "data-pkp-entry");
  const view = bringBack(b, root, first.hook, null, withPicker);
  wait(b);
  assert.equal(view.heard, undefined);
  assert.equal(view.d.note.hidden, true);
});

test("Add & next while the assignees go back: not to the second task, now or after a drop", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, picked(b, root, null, "person:a").hook, null, withPicker);
  b.changed(view.form, "data-pkp-entry");
  wait(b);
  assert.equal(view.heard.length, 1);
  assert.equal(view.d.note.hidden, true);
  assert.equal(bringBack(b, root, view.hook, null, withPicker).heard, undefined);
});

// The page still shows the first task, whole: it comes back as that task,
// title and assignees together.
test("a drop right on Add brings the first task's assignees with its own title only", () => {
  const b = browser();
  const root = page();
  const first = picked(b, root, null, "person:a");
  type(b, first.d.field, "First");
  save(b, first, null);
  const view = bringBack(b, root, first.hook, null, withPicker);
  assert.equal(view.d.field.value, "First");
  assert.deepEqual(sentWho(view), [["person:a"]]);
});

test("a window closed, another new one opened: the first one's assignees stay out of it", () => {
  const b = browser();
  const root = page();
  const first = picked(b, root, null, "person:a");
  first.hook.now([], []);
  first.hook.now(["t"], [saved("", null)]);
  const other = drawn(b, first.hook, null);
  picker(other).draw();
  const view = bringBack(b, root, first.hook, null, withPicker);
  wait(b);
  assert.equal(view.heard, undefined);
  // And closed while they were on their way.
  const again = bringBack(b, root, picked(b, root, null, "person:a").hook, null, withPicker);
  again.d.isConnected = false;
  wait(b);
  assert.equal(again.heard.length, 1);
  assert.equal(again.d.note.hidden, true);
});

test("Save waits for the assignees, though the person types on", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, picked(b, root, null, "person:a").hook, null, withPicker);
  const sent = [];
  view.form.requestSubmit = (by) => sent.push(by);
  type(b, view.d.field, "typed on");
  assert.equal(view.d.note.hidden, true);
  assert.equal(save(b, view, null), false);
  b.tick();
  assert.deepEqual(sent, []);
  view.who.draw("person:a");
  b.tick();
  assert.deepEqual(sent, [null]);
});

test("assignees the server does not take: the note, and its button sends them again", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, picked(b, root, null, "person:a").hook, null, withPicker);
  wait(b);
  assert.equal(view.d.note.hidden, false);
  view.d.button.onclick();
  assert.deepEqual(sentWho(view), [["person:a"], ["person:a"]]);
});

test("dropped again while the assignees go back: they go on", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, picked(b, root, null, "person:a").hook, null, withPicker);
  assert.deepEqual(sentWho(bringBack(b, root, view.hook, null, withPicker)), [["person:a"]]);
});

test("the From library tab of a new task is open again", () => {
  const b = browser();
  const root = page();
  const hook = host(b, root, "k", ["t"], [saved("server", null)]);
  hidden(drawn(b, hook, null), "task_mode", "existing");
  const view = bringBack(b, root, hook, null, (v) => { v.mode = hidden(v, "task_mode", "new"); });
  // The last of a name is the one the server takes.
  assert.deepEqual(view.heard, [[["task_mode", "new"], ["task_mode", "existing"]]]);
  assert.equal(view.mode.value, "new");
});

test("a new task nobody touched keeps nothing: its first tab is not a choice", () => {
  const b = browser();
  const hook = host(b, page(), "k", ["t"], [saved("", null)]);
  const view = drawn(b, hook, null);
  hidden(view, "task_mode", "new");
  picker(view).draw();
  hook.destroyed();
  assert.equal(hook.kept.values[0].length, 0);
});

test("one more picked while the first goes back, dropped again: both go, once", () => {
  const b = browser();
  const root = page();
  const view = bringBack(b, root, picked(b, root, null, "person:a").hook, null, withPicker);
  view.who.draw("person:a", "person:b");
  assert.deepEqual(sentWho(bringBack(b, root, view.hook, null, withPicker)), [["person:a", "person:b"]]);
});
