// `PkpBoard`: a card whose drop was refused goes back where it was picked up,
// or to the column the server says it stands in by now. Run with
// `node --test test/js/*.cjs`.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");

function board(columns) {
  const lists = {};
  const page = {
    querySelectorAll: () => Object.values(lists)
  };
  for (const [status, ids] of Object.entries(columns)) {
    const list = {
      dataset: { boardStatus: status, boardGroup: "board-1" },
      isConnected: true,
      cards: [],
      parentElement: { parentElement: page },
      querySelectorAll() { return this.cards; },
      insertBefore(card, ref) { put(card, this, this.cards.indexOf(ref)); },
      appendChild(card) { put(card, this, this.cards.length); }
    };
    list.cards = ids.map((id) => ({ dataset: { id }, parentNode: list }));
    lists[status] = list;
  }
  function put(card, list, at) {
    const old = card.parentNode.cards;
    old.splice(old.indexOf(card), 1);
    list.cards.splice(at, 0, card);
    card.parentNode = list;
  }
  const ids = () => Object.fromEntries(Object.entries(lists).map(([s, l]) => [s, l.cards.map((c) => c.dataset.id)]));
  return { lists, put, ids };
}

function hookOn(list) {
  const style = { setAttribute() {}, style: {} };
  const document = {
    addEventListener() {}, removeEventListener() {}, createElement: () => style,
    getElementById: () => null, querySelector: () => null, querySelectorAll: () => [],
    head: { appendChild() {} }, documentElement: { style: {} }, body: {}
  };
  const window = { document, addEventListener() {}, removeEventListener() {}, CSS: { escape: (s) => s } };
  window.window = window;
  vm.runInContext(src, vm.createContext({
    window, document, console, setTimeout, clearTimeout,
    MutationObserver: function () { return { observe() {}, disconnect() {} }; },
    navigator: {}, location: {}, history: {}
  }));
  const handlers = {};
  const hook = Object.create(window.PhoenixKitProjectsHooks.PkpBoard);
  hook.el = list;
  hook.handleEvent = (name, fn) => { handlers[name] = fn; };
  // Sortable itself is not loaded here: the drop is made by hand.
  try { hook.mounted(); } catch (_) { /* no loader on this page */ }
  return { hook, revert: handlers["pkp-board:revert"] };
}

function dropped(page, from, id, to) {
  const list = page.lists[from];
  const { hook, revert } = hookOn(list);
  const index = list.cards.findIndex((c) => c.dataset.id === id);
  const item = list.cards[index];
  page.put(item, page.lists[to], 0);
  hook.lastMove = { id, item, from: list, index };
  return revert;
}

test("back to its place in the column it was picked up in", () => {
  const page = board({ todo: ["a", "b", "c"], done: ["x"] });
  dropped(page, "todo", "b", "done")({ uuid: "b", column: "todo" });
  assert.deepEqual(page.ids(), { todo: ["a", "b", "c"], done: ["x"] });
});

test("without a column named, the same", () => {
  const page = board({ todo: ["a", "b"], done: [] });
  dropped(page, "todo", "a", "done")({ uuid: "a", column: null });
  assert.deepEqual(page.ids(), { todo: ["a", "b"], done: [] });
});

test("into the column it stands in by now", () => {
  const page = board({ todo: ["a", "b"], in_progress: [], done: ["x"] });
  dropped(page, "todo", "b", "in_progress")({ uuid: "b", column: "done" });
  assert.deepEqual(page.ids(), { todo: ["a"], in_progress: [], done: ["x", "b"] });
});

test("the page has put it in that column already: its place there is kept", () => {
  const page = board({ todo: ["a", "b"], in_progress: [], done: ["x", "y"] });
  const revert = dropped(page, "todo", "b", "in_progress");
  page.put(page.lists.in_progress.cards[0], page.lists.done, 1);
  revert({ uuid: "b", column: "done" });
  assert.deepEqual(page.ids(), { todo: ["a"], in_progress: [], done: ["x", "b", "y"] });
});
