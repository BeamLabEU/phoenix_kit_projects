// The status list beside a ⋮ menu's "Change status": open while the keyboard is
// on its entry or in it, so that the arrow keys can go in, through and out. Run
// with `node --test test/js/*.cjs`.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");

function page({ phone = false, top = 100, height = 300, listed = 0, left = null } = {}) {
  const on = {};
  const attrs = (own) => ({
    own,
    hasAttribute(n) { return n in own; },
    setAttribute(n, v) { own[n] = v; },
    removeAttribute(n) { delete own[n]; },
    toggleAttribute(n, yes) { if (yes) own[n] = ""; else delete own[n]; }
  });
  let toggle, list, watch = null, entered = 0;
  // The menu as drawn: it grows by the list (`listed`) once that is open, and
  // is no higher than the screen lets it.
  const screen = 600;
  const box = (t, h) => ({ top: t, height: h, bottom: t + h });
  const drawn = () => height + (list.hasAttribute("data-open") ? listed : 0);
  const menu = {
    contains: (node) => node === list,
    querySelectorAll: () => [list],
    style: { top: top + "px" }, scrollTop: 0,
    getBoundingClientRect: () => box(parseFloat(menu.style.top), Math.min(drawn(), screen - 16))
  };
  // One "Change status" with its list, as the server draws it: shut.
  const draw = () => {
    toggle = attrs({ "aria-expanded": "false" });
    list = {
      ...attrs({}),
      querySelector: (s) => (s.includes("-list]") ? { focus: () => { entered += 1; } } : toggle),
      closest: () => menu,
      // Its entry is the menu's last.
      getBoundingClientRect: () =>
        box(parseFloat(menu.style.top) - menu.scrollTop + height - 44, 44 + (list.hasAttribute("data-open") ? listed : 0))
    };
    const [item, entry] = [list, toggle];
    toggle.closest = (s) => ({ "[data-pkp-submenu]": item, "[data-pkp-submenu-toggle]": entry })[s] || null;
  };
  draw();
  const style = { setAttribute() {}, style: {} };
  const document = {
    addEventListener(n, f) { (on[n] = on[n] || []).push(f); },
    removeEventListener() {}, createElement: () => style,
    getElementById: (id) => ({ focus() { document.activeElement = id; } }),
    querySelector: () => null,
    querySelectorAll: (s) => (s === "[data-pkp-submenu][data-open]" ? [left, list].filter((l) => l && l.hasAttribute("data-open")) : []),
    head: { appendChild() {} }, documentElement: { style: {} }, body: {}
  };
  const window = { document, addEventListener() {}, removeEventListener() {}, CSS: { escape: (s) => s },
    innerHeight: screen, matchMedia: () => ({ matches: phone }) };
  window.window = window;
  vm.runInContext(src, vm.createContext({
    window, document, console, setTimeout, clearTimeout,
    MutationObserver: function (f) {
      return { observe(node) { if (node === menu) watch = f; }, disconnect() { if (watch === f) watch = null; } };
    },
    navigator: {}, location: {}, history: {}
  }));
  const focus = (inside, keyboard, id) => {
    const target = {
      id,
      matches: (s) => s === ":focus-visible" && keyboard,
      closest: (s) => (s === "[data-pkp-submenu]" && inside ? list : null)
    };
    (on.focusin || []).forEach((f) => f({ target }));
  };
  const press = (detail) =>
    on.click.forEach((f) => f({ target: toggle, detail, stopPropagation() {}, preventDefault() {} }));
  // The items with the focus are gone; it falls to the page, or is elsewhere.
  const update = (active) => {
    draw();
    document.activeElement = active || document.body;
    if (watch) watch([]);
  };
  return { menu, focus, press, update, focused: () => document.activeElement, entered: () => entered, open: () => [list.hasAttribute("data-open"), toggle.own["aria-expanded"]] };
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

test("a second press of a keyboard or a screen reader closes it, a third opens it again", () => {
  // Without a focus of the keyboard's, as a screen reader presses.
  const p = page();
  p.press(0);
  assert.deepEqual([p.open(), p.entered()], [[true, "true"], 1]);
  p.press(0);
  assert.deepEqual([p.open(), p.entered()], [[false, "false"], 1]);
  p.press(0);
  assert.deepEqual([p.open(), p.entered()], [[true, "true"], 2]);
});

test("opened by the keys' focus: Enter goes in, back on the entry Enter closes it", () => {
  const p = page();
  p.focus(true, true);
  p.press(0);
  assert.deepEqual([p.open()[0], p.entered()], [true, 1]);
  // Up from the list to its entry.
  p.focus(true, true);
  p.press(0);
  assert.deepEqual(p.open(), [false, "false"]);
  // Left and come back to: a new start.
  p.focus(false, true);
  p.focus(true, true);
  p.press(0);
  assert.deepEqual([p.open()[0], p.entered()], [true, 2]);
});

test("an update of the row does not forget that it was opened by a press", () => {
  const p = page();
  p.press(0);
  p.update();
  assert.equal(p.open()[0], true);
  p.press(0);
  assert.equal(p.open()[0], false);
});

test("a focus that is not the keyboard's does not open it", () => {
  const p = page();
  p.focus(true, false);
  assert.deepEqual(p.open(), [false, "false"]);
});

// The row is updated: core's script puts fresh items into the open menu.
test("an update of the row leaves the list open and the focus on its item", () => {
  const p = page();
  p.focus(true, true, "status-done");
  p.update();
  assert.deepEqual(p.open(), [true, "true"]);
  assert.equal(p.focused(), "status-done");
  // Another one after it as well.
  p.update();
  assert.deepEqual([p.open()[0], p.focused()], [true, "status-done"]);
});

test("one opened with the finger stays open too, one left is not opened again", () => {
  const p = page();
  p.press(1);
  p.update();
  assert.equal(p.open()[0], true);
  p.focus(false, true);
  p.update();
  assert.equal(p.open()[0], false);
});

test("a focus that went elsewhere meanwhile is left there", () => {
  const p = page();
  p.focus(true, true, "status-done");
  p.update("elsewhere");
  assert.deepEqual([p.open()[0], p.focused()], [true, "elsewhere"]);
});

test("a list another row's menu was closed with does not take the watch along", () => {
  const own = { "data-open": "" };
  const left = {
    hasAttribute: (n) => n in own,
    toggleAttribute: (n, yes) => { if (!yes) delete own[n]; },
    querySelector: () => ({ setAttribute() {} })
  };
  const p = page({ left });
  p.press(1);
  p.focus(true, false, "status-done");
  assert.equal(left.hasAttribute("data-open"), false);
  p.update();
  assert.deepEqual([p.open()[0], p.focused()], [true, "status-done"]);
});

// On a phone the list is drawn in the menu, which grows by it.
test("a menu that grew past the screen's end moves up, and no further", () => {
  const p = page({ phone: true, top: 250, height: 300, listed: 200 });
  p.press(1);
  assert.deepEqual([p.menu.style.top, p.menu.scrollTop], ["92px", 0]);

  const stays = page({ phone: true, top: 50, height: 300, listed: 200 });
  stays.press(1);
  assert.equal(stays.menu.style.top, "50px");
});

test("one higher than the screen is scrolled to its list", () => {
  const p = page({ phone: true, top: 50, height: 500, listed: 200 });
  p.press(1);
  assert.equal(p.menu.style.top, "8px");
  // 500 + 200 in 584.
  assert.equal(p.menu.scrollTop, 116);
  // Walking in it leaves the scroll to the browser.
  p.menu.scrollTop = 40;
  p.focus(true, true, "status-done");
  assert.equal(p.menu.scrollTop, 40);
});

test("from 640 px the list stands beside the menu, which stays where it is", () => {
  const p = page({ top: 250, height: 300, listed: 200 });
  p.press(1);
  assert.deepEqual([p.menu.style.top, p.menu.scrollTop], ["250px", 0]);
});
