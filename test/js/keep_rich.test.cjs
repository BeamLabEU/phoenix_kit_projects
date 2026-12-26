// PkpKeepStack's rich editors (phoenix_kit_projects.js): a dropped connection
// keeps each open frame's Leaf text, and the rejoin puts it back through
// Leaf's own `set_content` command — only while the server's value is still
// the one the page had (Max, 2026-11-25: fields came back, the description
// did not). Run with `node --test test/js/*.cjs` (also from `mix test`).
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

// A tiny DOM: elements answer the selectors the hook uses.
function el(attrs = {}, children = []) {
  const node = {
    attrs: Object.assign({}, attrs),
    children,
    value: attrs.value,
    dataset: {},
    getAttribute: (k) => (k in node.attrs ? node.attrs[k] : null),
    querySelector: (sel) => node.querySelectorAll(sel)[0] || null,
    querySelectorAll: (sel) => {
      const out = [];
      const walk = (n) => n.children.forEach((c) => { if (matches(c, sel)) out.push(c); walk(c); });
      walk(node);
      return out;
    }
  };
  if (attrs["data-editor-id"]) node.dataset.editorId = attrs["data-editor-id"];
  return node;
}

function matches(n, sel) {
  let m;
  if ((m = sel.match(/^\[data-editor-id(?:="([^"]+)")?\]$/))) return m[1] ? n.attrs["data-editor-id"] === m[1] : "data-editor-id" in n.attrs;
  if ((m = sel.match(/^input\[type="hidden"\]\[data-leaf-sync-input="([^"]+)"\]$/))) return n.attrs.type === "hidden" && n.attrs["data-leaf-sync-input"] === m[1];
  if (sel === "input[data-leaf-sync-input]") return "data-leaf-sync-input" in n.attrs;
  if (sel === "[data-editor-visual]") return "data-editor-visual" in n.attrs;
  if (/^(\.phx-connected )?form\[phx-change\]/.test(sel)) return n.attrs.tag === "form" && !(sel.includes(":not") && n.attrs["phx-auto-recover"] === "ignore");
  if ((m = sel.match(/^\[name="([^"]+)"\]$/))) return n.attrs.name === m[1];
  return false;
}

function load(byId, dialogs = []) {
  const events = [];
  const document = Object.assign(stub(), {});
  const window = {
    document,
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent: (e) => events.push({ type: e.type, detail: e.detail }),
    CSS: { escape: (s) => s }
  };
  window.window = window;
  function CustomEvent(type, init) { this.type = type; this.detail = init && init.detail; }
  const docProxy = new Proxy(document, {
    get: (t, k) =>
      k === "getElementById"
        ? (id) => byId[id] || null
        : k === "querySelectorAll"
          ? (sel) => (sel === "dialog[data-frame-ref]" ? dialogs : [])
          : t[k]
  });
  window.document = docProxy;
  const ctx = vm.createContext({
    window, document: docProxy, console, CustomEvent, CSS: { escape: (s) => s },
    Event: function (type) { this.type = type; },
    setTimeout, clearTimeout, MutationObserver: function () { return stub(); },
    getComputedStyle: () => stub(), navigator: stub(), location: stub(), history: stub()
  });
  const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");
  vm.runInContext(src, ctx);
  events.hooks = window.PhoenixKitProjectsHooks;
  return { api: window.PhoenixKitProjectsInternals, events };
}

function frame(id, { typed, server, visualHtml = "<p>x</p>" }) {
  const visual = el({ "data-editor-visual": "" });
  visual.innerHTML = visualHtml;
  const editor = el({ "data-editor-id": id }, [visual]);
  const sync = el({ type: "hidden", "data-leaf-sync-input": id, value: server });
  sync.value = typed;
  const md = { value: typed };
  return { dialog: el({}, [editor, sync]), sync, md };
}

test("an edited editor is kept with the server's value beside it; an untouched one is not", () => {
  const a = frame("ed-a", { typed: "My new text", server: "Old text" });
  const b = frame("ed-b", { typed: "Same", server: "Same" });
  const dialog = el({}, [...a.dialog.children, ...b.dialog.children]);
  const { api } = load({ "ed-a-markdown-textarea": a.md, "ed-b-markdown-textarea": b.md });
  const kept = JSON.parse(JSON.stringify(api.keepRich(dialog)));
  assert.equal(kept.length, 1);
  assert.equal(kept[0].id, "ed-a");
  assert.equal(kept[0].markdown, "My new text");
  assert.equal(kept[0].server, "Old text");
});

test("the rejoin restores through Leaf's set_content while the server's value is unchanged", () => {
  const a = frame("ed-a", { typed: "Old text", server: "Old text" });
  const { api, events } = load({});
  const last = api.restoreRich(a.dialog, [{ id: "ed-a", markdown: "My new text", html: "<p>My new text</p>", server: "Old text" }]);
  assert.equal(events.length, 1);
  assert.equal(events[0].type, "phx:leaf-command:ed-a");
  assert.equal(events[0].detail.action, "set_content");
  assert.equal(events[0].detail.content, "My new text");
  assert.equal(a.sync.value, "My new text");
  assert.equal(last, a.sync);
});

test("a newer server value is never overwritten", () => {
  const a = frame("ed-a", { typed: "Someone else's", server: "Someone else's" });
  const { api, events } = load({});
  const last = api.restoreRich(a.dialog, [{ id: "ed-a", markdown: "My new text", html: "", server: "Old text" }]);
  assert.equal(events.length, 0);
  assert.equal(a.sync.value, "Someone else's");
  assert.equal(last, null);
});

// Visual mode, the editor's usual one (grok): the sync input is
// type="hidden", whose value ATTRIBUTE follows every .value Leaf writes, so
// it cannot say what the server had. The hook notes the server's value when
// the input enters the page and compares against that.
test("visual mode: typed text is kept and restored though the hidden input's attribute followed it", () => {
  const { api, events } = load({});
  const before = frame("ed-v", { typed: "Old text", server: "Old text" });
  api.noteServer(before.sync);
  // Leaf writes the typed text: for type=hidden the attribute follows.
  before.sync.value = "My new text";
  before.sync.attrs.value = "My new text";
  const kept = JSON.parse(JSON.stringify(api.keepRich(before.dialog)));
  assert.equal(kept.length, 1);
  assert.equal(kept[0].markdown, "My new text");
  assert.equal(kept[0].server, "Old text");

  // The rejoin renders the stored value again; it is noted as it arrives.
  const after = frame("ed-v", { typed: "Old text", server: "Old text" });
  api.noteServer(after.sync);
  const last = api.restoreRich(after.dialog, kept);
  assert.equal(events.length, 1);
  assert.equal(events[0].detail.content, "My new text");
  assert.equal(last, after.sync);
});

test("one frame whose editor never comes back does not hold the others' fields", () => {
  const input = (name) => {
    const n = el({ name, type: "text", value: "" });
    n.dispatchEvent = () => {};
    return n;
  };
  const formA = el({ tag: "form" }, [input("title")]);
  const formB = el({ tag: "form" }, [input("note")]);
  const dialogA = el({}, [formA]); // its rich editor never comes back
  const dialogB = el({}, [formB]);
  const { api } = load({}, [dialogA, dialogB]);
  api.keepStackReplay(
    [[{ name: "title", value: "Typed A", checked: null }], [{ name: "note", value: "Typed B", checked: null }]],
    [[{ id: "gone", markdown: "x", html: "", server: "" }], []]
  );
  assert.equal(formB.children[0].value, "Typed B");
  // At the deadline A's plain field goes in too, without its lost editor.
  assert.equal(formA.children[0].value, "Typed A");
});

// The comment box: the field Leaf keeps in step is one Leaf adds to the form
// itself, and the server's next answer takes it out again.
function commentBox(id, api, first = "") {
  const visual = el({ "data-editor-visual": "" });
  visual.innerHTML = "<p>x</p>";
  const editor = el({ "data-editor-id": id }, [visual]);
  const form = el({ tag: "form" }, [editor]);
  const box = { dialog: el({}, [form]), form, editor };
  // Leaf on a keystroke: the field if it is there, else a new one.
  box.type = (text) => {
    let field = form.children.find((c) => c !== editor);
    if (!field) {
      field = el({ type: "hidden", "data-leaf-sync-input": id, value: text });
      field.dataset.leafSyncInput = id;
      field.closest = () => form;
      field.dispatchEvent = () => { box.told = (box.told || 0) + 1; };
      form.children.push(field);
      field.value = text;
      api.noteServer(field);
    }
    field.value = text;
  };
  box.answered = () => { form.children.splice(0, form.children.length, editor); };
  box.field = () => form.children.find((c) => c !== editor);
  form.closest = () => form;
  if (first !== null) box.type(first);
  return box;
}

const plain = (x) => JSON.parse(JSON.stringify(x));

test("a comment is kept though its field was taken out of the form", () => {
  const { api } = load({});
  const box = commentBox("c-1", api);
  box.type("Hello");
  box.answered();
  assert.equal(plain(api.keepRich(box.dialog))[0].markdown, "Hello");
  // Typed on: the new field holds typed text from the start.
  box.type("Hello there");
  const [kept] = plain(api.keepRich(box.dialog));
  assert.equal(kept.markdown, "Hello there");
  assert.equal(kept.server, "");
});

// Added and taken out before the page hears of either: only the form it was
// added to is known by then.
test("a field already gone when it is noted still counts as the box's first", () => {
  const { api } = load({});
  const box = commentBox("c-1", api, null);
  const first = el({ type: "hidden", "data-leaf-sync-input": "c-1", value: "" });
  first.dataset.leafSyncInput = "c-1";
  first.closest = () => null;
  api.noteServer(first, box.form);
  box.type("Hello");
  const [kept] = plain(api.keepRich(box.dialog));
  assert.equal(kept.markdown, "Hello");
  assert.equal(kept.server, "");
});

test("a posted comment, whose box the server emptied, is not kept", () => {
  const { api } = load({});
  const box = commentBox("c-1", api);
  box.type("Hello");
  box.answered();
  box.type("");
  box.answered();
  assert.equal(api.keepRich(box.dialog).length, 0);
});

test("the comment goes back into the same box, its field there or not, and the form hears it", () => {
  for (const answered of [false, true]) {
    const { api, events } = load({}, []);
    const box = commentBox("c-1", api);
    if (answered) box.answered();
    const last = api.restoreRich(box.dialog, [{ id: "c-1", markdown: "Hello", html: "<p>Hello</p>", server: "" }]);
    assert.equal(events.length, 1);
    assert.equal(events[0].type, "phx:leaf-command:c-1");
    assert.equal(last.value, "Hello");
  }
});

test("a box of another task or comment gets nothing", () => {
  const { api, events } = load({});
  const box = commentBox("c-2", api);
  assert.equal(api.restoreRich(box.dialog, [{ id: "c-1", markdown: "Hello", html: "", server: "" }]), null);
  assert.equal(events.length, 0);
});

test("a box that has text of its own by then is left alone", () => {
  for (const answered of [false, true]) {
    const { api, events } = load({});
    const box = commentBox("c-1", api);
    box.type("Something new");
    if (answered) box.answered();
    assert.equal(api.restoreRich(box.dialog, [{ id: "c-1", markdown: "Hello", html: "", server: "" }]), null);
    assert.equal(events.length, 0);
  }
});

test("a reply box that is not open again does not hold the comment back for good", () => {
  const dialogs = [];
  const { api, events } = load({}, dialogs);
  const box = commentBox("c-1", api);
  dialogs.push(box.dialog);
  api.keepStackReplay([[]], [[
    { id: "reply", markdown: "x", html: "", server: "" },
    { id: "c-1", markdown: "Hello", html: "", server: "" }
  ]]);
  assert.deepEqual(events.map((e) => e.type), ["phx:leaf-command:c-1"]);
  assert.equal(box.told, 1);
});

// A form LiveView recovered by itself: its field has the text, the editor not.
test("text the server already has again is shown in the editor too", () => {
  const { api, events } = load({});
  const box = commentBox("d-1", api, "Hello");
  api.restoreRich(box.dialog, [{ id: "d-1", markdown: "Hello", html: "<p>Hello</p>", server: "" }]);
  assert.equal(events.length, 1);
});

test("text typed since the page came back is not written over", () => {
  const a = frame("ed-a", { typed: "Newer", server: "Hello" });
  const { api, events } = load({});
  assert.equal(api.restoreRich(a.dialog, [{ id: "ed-a", markdown: "Hello", html: "", server: "" }]), null);
  assert.equal(events.length, 0);
  assert.equal(a.sync.value, "Newer");
});

// "Add & next" gives the next task's description an editor of its own
// (`editor_seq`), and a window that is back counts from the start again: the
// same field of the form, with another id.
function descriptionForm(id, name, version) {
  const editor = frame(id, { typed: "", server: "" });
  editor.sync.attrs.name = name;
  editor.sync.name = name;
  editor.sync.dataset.leafSyncInput = id;
  editor.sync.dispatchEvent = () => {};
  const form = el({ tag: "form", "data-pkp-version": version }, editor.dialog.children);
  form.elements = [editor.sync];
  return { dialog: el({}, [form]), form, sync: editor.sync };
}

function replayed(back, kept) {
  const { events } = load({}, [back.dialog]);
  const hook = Object.create(events.hooks.PkpKeepStack);
  hook.dialogs = () => [back.dialog];
  hook.shows = () => true;
  hook.replay({ frames: ["new"], values: [[]], versions: [null], rich: [[kept]] }, 50);
  return events;
}

const second = { id: "d--en--new-1", name: "assignment[description]", lang: null, markdown: "Second", html: "<p>Second</p>", server: "" };

test("a new record's text goes to the same field's editor, whatever its id is now", () => {
  const back = descriptionForm("d--en--new", "assignment[description]");
  const events = replayed(back, { ...second });
  assert.deepEqual(events.map((e) => e.type), ["phx:leaf-command:d--en--new"]);
  assert.equal(back.sync.value, "Second");
});

test("not to another field's editor, and not to another saved record's", () => {
  const other = descriptionForm("d--fr--new", "task[translations][fr][description]");
  assert.equal(replayed(other, { ...second }).length, 0);
  assert.equal(other.sync.value, "");
  const saved = descriptionForm("d--en--u2", "assignment[description]", "v1");
  assert.equal(replayed(saved, { ...second, id: "d--en--u1" }).length, 0);
  assert.equal(saved.sync.value, "");
});

test("the field's name is kept with an editor's text", () => {
  const typed = descriptionForm("d--en--new-1", "assignment[description]");
  typed.sync.value = "Second";
  const { api } = load({});
  assert.equal(plain(api.keepRich(typed.dialog))[0].name, "assignment[description]");
});
