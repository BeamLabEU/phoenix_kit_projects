// The conditions' counter at the end of a typed-list line ("✓ n/m"): the
// server sends `checks` with the line, the hook keeps it in `data-checks`
// (and in the undo snapshot), and the end of such a line is wider to open.
// Run with `node --test test/js/*.cjs` (also from `mix test`, js_hooks_test.exs).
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

const document = stub();
const window = { document, addEventListener() {}, removeEventListener() {}, CSS: { escape: (s) => s } };
window.window = window;
const ctx = vm.createContext({
  window, document, console, CSS: { escape: (s) => s },
  setTimeout, clearTimeout, MutationObserver: function () { return stub(); },
  getComputedStyle: () => stub(), navigator: stub(), location: stub(), history: stub()
});
const src = fs.readFileSync(path.join(__dirname, "../../priv/static/assets/phoenix_kit_projects.js"), "utf8");
vm.runInContext(src, ctx);

const hook = window.PhoenixKitProjectsHooks.PkpOutline;
const self = { setDepth() {}, setText() {} };
const line = () => ({ dataset: {}, removeAttribute() {} });
const fill = (el, data) => hook.fill.call(self, el, data);

test("a line with conditions keeps their counter, a line without has none", () => {
  const el = line();
  fill(el, { id: "a", text: "T", depth: 0, ref: "P-1", count: "1/2", checks: "✓ 2/3", kind: "task" });
  assert.equal(el.dataset.checks, "✓ 2/3");
  assert.equal(el.dataset.count, "1/2");

  fill(el, { id: "a", text: "T", depth: 0, ref: "P-1", count: "", checks: "", kind: "task" });
  assert.equal("checks" in el.dataset, false);
});

test("the stylesheet draws the counter (worded by the server) ahead of the count, the ref and the arrow", () => {
  assert.match(src, /data-checks\]:not\(\[data-checks=''\]\)::after\{content:attr\(data-checks\)/);
  assert.match(src, /attr\(data-checks\) '   ' attr\(data-count\) '   ' attr\(data-ref\)/);
  // The delete cross keeps its place at the very end.
  assert.match(src, /data-del='1'\] \.pkp-ol-line\[data-checks\][^"]*\\\\2715/);
});
