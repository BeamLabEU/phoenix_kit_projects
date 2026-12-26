/*
 * phoenix_kit_projects — browser hooks.
 *
 * PkpOutline: a project's task list as ONE text field. One line is one
 * task, an indent is "sits under the line above", the box in the gutter is
 * the tick. The browser owns the text while it is being typed; the server
 * owns the tasks. After every pause the whole list goes to the server as
 * lines ({id, tmp, text, depth}) and the server reconciles: a line with no
 * id becomes a task, a changed line is renamed, a line that is gone is
 * removed (or held, when the task carries something), and the order and
 * nesting are rewritten (`PhoenixKitProjects.Outline.sync/4`).
 *
 * Identity never comes from the text: every line element carries the uuid
 * of its task (`data-id`), and every structural edit — Enter, a deletion
 * across lines, paste, cut, Tab — is done HERE on those elements rather
 * than left to the browser, so an id can only ever move with its line.
 *
 * PkpTitle: one task title edited in place on a card row.
 *
 * PkpPop: a task card's small menu (status, deadline, who has it) drawn in
 * the browser's top layer, under its trigger.
 *
 * PkpQuickTop: the quiet "+ Add a task" line at the top of a task list;
 * Enter adds, the cursor stays for the next title.
 *
 * PkpWide: tells the page whether the screen is 2xl wide, so the side
 * panel's view is built only where it shows.
 *
 * PkpBoard: one column of the board, its cards dragged between columns.
 *
 * PkpTabScroll: the one scroll area under a tab strip, back to its top
 * only when the open tab changes.
 *
 * PkpTabStay: on a phone, a shorter tab does not move the strip.
 *
 * PkpDrawerUrl / PkpUrlMirror: the task open in a drawer in the page's
 * address (`?task=`), and the project page's tab address keeping it.
 *
 * PkpCalendarWorkday: a calendar's Week and Day grids open at the start of
 * the work day instead of midnight.
 *
 * PkpFrameClose: centres the popup's ✕ on the open frame's header row.
 * PkpZone: tells a form the browser's time zone (an IANA name), so a viewer
 * whose profile names none types and reads times in their own zone.
 *
 * PkpKeepStack: a popup host's open frames survive a dropped connection —
 * handed back to the server on reconnect, with what was typed in them.
 *
 * PkpCheckBoxes: the box in focus among a task's conditions shows what the
 * server has after a dropped connection, not what was typed last.
 */
(function () {
  "use strict";

  // A <style> this file creates is checked against the host's
  // Content-Security-Policy like any other inline style: under a nonce policy
  // it needs the page's nonce BEFORE it joins the document. Core's bundle
  // knows that nonce (`PhoenixKitInternals.adoptStyle`); a core without it
  // has no nonce support at all, and this file loading ahead of core's reads
  // the nonce of a <style> the page already carries.
  function adoptStyle(el) {
    var kit = window.PhoenixKitInternals;
    if (kit && typeof kit.adoptStyle === "function") {
      kit.adoptStyle(el);
    } else {
      var probe = document.querySelector("style[nonce]");
      if (probe && probe.nonce) el.nonce = probe.nonce;
    }
    return el;
  }

  // What `onclick="window.print()"` did: no nonce covers an inline handler.
  if (!window.__pkpPrint) {
    window.__pkpPrint = true;
    document.addEventListener("click", function (e) {
      var button = e.target && e.target.closest && e.target.closest("[data-pkp-print]");
      if (button) window.print();
    });
  }

  var STYLE_ID = "pkp-outline-style";
  var MIME = "application/x-pkp-outline";
  var SYNC_MS = 600;
  var INDENT_REM = 1.5;

  var CSS = [
    ".pkp-ol{outline:none;min-height:3rem;padding:.25rem 0;line-height:1.75rem;font-size:.95rem;white-space:pre-wrap;word-break:break-word;caret-color:currentColor}",
    ".pkp-ol-line{position:relative;min-height:1.75rem;padding-right:5.5rem;padding-left:calc(1.9rem + var(--d,0) * " + INDENT_REM + "rem);border-radius:.375rem}",
    ".pkp-ol-line:hover{background-color:color-mix(in oklab,currentColor 4%,transparent)}",
    ".pkp-ol-line::before{content:'';position:absolute;left:calc(.35rem + var(--d,0) * " + INDENT_REM + "rem);top:.4rem;width:.95rem;height:.95rem;border:1.5px solid color-mix(in oklab,currentColor 45%,transparent);border-radius:.25rem;cursor:pointer;box-sizing:border-box}",
    ".pkp-ol-line[data-done='1']::before{background:#16a34a;border-color:#16a34a;background-image:url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16'%3E%3Cpath fill='none' stroke='white' stroke-width='2.2' stroke-linecap='round' stroke-linejoin='round' d='M3.5 8.5l3 3 6-7'/%3E%3C/svg%3E\");background-size:100% 100%}",
    ".pkp-ol-line[data-done='1']{text-decoration:line-through;color:color-mix(in oklab,currentColor 50%,transparent)}",
    ".pkp-ol-line[data-kind='project']::before{border-radius:50%;border-style:dashed;cursor:default}",
    ".pkp-ol-line[data-kind='project']{font-weight:600}",
    ".pkp-ol-line::after{content:attr(data-ref) '  \\203A';position:absolute;right:.5rem;top:0;font-size:.75rem;opacity:0;cursor:pointer;text-decoration:none;white-space:nowrap;color:color-mix(in oklab,currentColor 70%,transparent)}",
    ".pkp-ol-line[data-id]:hover::after,.pkp-ol-line[data-id].pkp-ol-cur::after{opacity:.75}",
    ".pkp-ol-line[data-count]:not([data-count=''])::after{content:attr(data-count) '   ' attr(data-ref) '  \\203A';opacity:.6}",
    // The ✕ at the end of a line (settings: "a delete button on each line").
    ".pkp-ol[data-del='1'] .pkp-ol-line[data-id]::after{content:attr(data-ref) '  \\203A     \\2715'}",
    ".pkp-ol[data-del='1'] .pkp-ol-line[data-count]:not([data-count=''])::after{content:attr(data-count) '   ' attr(data-ref) '  \\203A     \\2715'}",
    // Drag handles (settings: "drag handles"): a grip in front of the box.
    ".pkp-ol[data-handles='1'] .pkp-ol-line{padding-left:calc(3rem + var(--d,0) * " + INDENT_REM + "rem)}",
    ".pkp-ol[data-handles='1'] .pkp-ol-line::before{left:calc(1.45rem + var(--d,0) * " + INDENT_REM + "rem)}",
    ".pkp-ol[data-handles='1'] .pkp-ol-line[data-id]:hover{background-image:url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 16'%3E%3Cg fill='%23888'%3E%3Ccircle cx='3' cy='3' r='1.3'/%3E%3Ccircle cx='7' cy='3' r='1.3'/%3E%3Ccircle cx='3' cy='8' r='1.3'/%3E%3Ccircle cx='7' cy='8' r='1.3'/%3E%3Ccircle cx='3' cy='13' r='1.3'/%3E%3Ccircle cx='7' cy='13' r='1.3'/%3E%3C/g%3E%3C/svg%3E\");background-repeat:no-repeat;background-size:.6rem 1rem;background-position:calc(.4rem + var(--d,0) * " + INDENT_REM + "rem) .4rem}",
    ".pkp-ol-line.pkp-ol-dragging{opacity:.4}",
    ".pkp-ol-line[data-drop='before']{box-shadow:inset 0 2px 0 0 #3b82f6}",
    ".pkp-ol-line[data-drop='after']{box-shadow:inset 0 -2px 0 0 #3b82f6}",
    ".pkp-ol[data-empty='1'] .pkp-ol-line:first-child::after{content:attr(data-placeholder);left:1.9rem;right:auto;opacity:.45;font-size:.95rem;pointer-events:none}",
    ".pkp-ol[data-readonly='1'] .pkp-ol-line::before{cursor:default}",
    ".pkp-ol-bar{display:flex;gap:.75rem;align-items:center;min-height:1.5rem;font-size:.75rem;opacity:.7;padding:.25rem .35rem}",
    ".pkp-ol-bar button{text-decoration:underline;cursor:pointer}",
    ".pkp-ol-bar[data-tone='warn']{opacity:1;color:#b45309}"
  ].join("\n");

  function ensureStyle() {
    if (document.getElementById(STYLE_ID)) return;
    var style = adoptStyle(document.createElement("style"));
    style.id = STYLE_ID;
    style.textContent = CSS;
    document.head.appendChild(style);
  }

  function tmpId() {
    return "t" + Date.now().toString(36) + Math.random().toString(36).slice(2, 8);
  }

  // "  - [x] Buy milk" → {text, depth, done}. Leading list markers are how
  // people write lists everywhere else; they are not part of the task.
  function parsePasted(text) {
    var raw = text.replace(/\r\n?/g, "\n").split("\n");
    var rows = [];
    raw.forEach(function (line) {
      if (line.trim() === "") return;
      var lead = line.match(/^[\t ]*/)[0];
      var tabs = (lead.match(/\t/g) || []).length;
      var spaces = lead.length - tabs;
      var rest = line.slice(lead.length);
      var done = false;
      var m = rest.match(/^(?:[-*+•◦‣]|\d{1,3}[.)])\s+/);
      if (m) rest = rest.slice(m[0].length);
      m = rest.match(/^\[( |x|X)?\]\s*/);
      if (m) {
        done = /x/i.test(m[1] || "");
        rest = rest.slice(m[0].length);
      }
      rest = rest.trim();
      if (rest === "") return;
      rows.push({ text: rest, indent: tabs * 4 + spaces, done: done });
    });
    // Indent widths → levels: each distinct width seen is one level deeper
    // than the nearest smaller one above it.
    var stack = [];
    rows.forEach(function (row) {
      while (stack.length && stack[stack.length - 1] >= row.indent) stack.pop();
      row.depth = stack.length;
      stack.push(row.indent);
    });
    return rows;
  }

  var Outline = {
    mounted: function () {
      ensureStyle();
      var self = this;
      this.known = {};
      this.dirty = false;
      this.inflight = false;
      this.composing = false;
      this.pendingRemote = null;
      this.undoStack = [];
      this.redoStack = [];
      this.timer = null;
      this.canEdit = this.el.dataset.canEdit === "1";
      this.canTick = this.el.dataset.canTick === "1";
      this.canNest = this.el.dataset.canNest !== "0";

      this.root = document.createElement("div");
      this.root.className = "pkp-ol";
      this.root.setAttribute("role", "textbox");
      this.root.setAttribute("aria-multiline", "true");
      this.root.setAttribute("aria-label", this.el.dataset.label || "Tasks");
      // Announced to screen readers: open a line, tick it.
      this.root.setAttribute("aria-keyshortcuts", "Control+Enter Meta+Enter Control+Shift+Enter Meta+Shift+Enter");
      this.root.spellcheck = true;
      if (this.canEdit) this.root.contentEditable = "true";
      else this.root.dataset.readonly = "1";
      if (this.canEdit && this.el.dataset.delete === "1") this.root.dataset.del = "1";
      if (this.canEdit && this.el.dataset.handles === "1") this.root.dataset.handles = "1";
      this.bar = document.createElement("div");
      this.bar.className = "pkp-ol-bar";
      this.el.appendChild(this.root);
      this.el.appendChild(this.bar);

      var lines = [];
      try {
        lines = JSON.parse(this.el.dataset.lines || "[]");
      } catch (_e) {
        lines = [];
      }
      this.applyRemote(lines);
      this.say(this.el.dataset.hint || "");

      this.handleEvent("pkp_outline:lines", function (payload) {
        if (payload.id !== self.el.id) return;
        self.pendingRemote = payload.lines;
        self.maybeApplyRemote();
      });

      this.root.addEventListener("beforeinput", function (e) { self.onBeforeInput(e); });
      this.root.addEventListener("input", function () { self.onInput(); });
      this.root.addEventListener("keydown", function (e) { self.onKeyDown(e); });
      this.root.addEventListener("paste", function (e) { self.onPaste(e); });
      this.root.addEventListener("cut", function (e) { self.onCopy(e, true); });
      this.root.addEventListener("copy", function (e) { self.onCopy(e, false); });
      this.root.addEventListener("drop", function (e) { e.preventDefault(); });
      this.root.addEventListener("click", function (e) { self.onClick(e); });
      this.root.addEventListener("pointerdown", function (e) { self.onPointerDown(e); });
      this.root.addEventListener("compositionstart", function () { self.composing = true; });
      this.root.addEventListener("compositionend", function () {
        self.composing = false;
        self.onInput();
      });
      this.root.addEventListener("blur", function () { self.flush(); });
      this.onSelection = function () { self.markCurrent(); };
      document.addEventListener("selectionchange", this.onSelection);
      this.onHide = function () { if (document.visibilityState === "hidden") self.flush(); };
      document.addEventListener("visibilitychange", this.onHide);
    },

    destroyed: function () {
      document.removeEventListener("selectionchange", this.onSelection);
      document.removeEventListener("visibilitychange", this.onHide);
      clearTimeout(this.timer);
    },

    // ── lines ────────────────────────────────────────────────────────

    lines: function () {
      return Array.prototype.slice.call(this.root.querySelectorAll(":scope > .pkp-ol-line"));
    },

    makeLine: function (data) {
      var el = document.createElement("div");
      el.className = "pkp-ol-line";
      this.fill(el, data);
      return el;
    },

    fill: function (el, data) {
      if (data.id) el.dataset.id = data.id; else delete el.dataset.id;
      if (data.tmp) el.dataset.tmp = data.tmp; else if (!data.id) el.dataset.tmp = tmpId();
      this.setDepth(el, data.depth || 0);
      el.dataset.done = data.done ? "1" : "0";
      el.dataset.ref = data.ref || "";
      el.dataset.count = data.count || "";
      if (data.kind === "project") {
        el.dataset.kind = "project";
        el.contentEditable = "false";
      } else {
        delete el.dataset.kind;
        el.removeAttribute("contenteditable");
      }
      if (data.open) el.dataset.open = data.open; else delete el.dataset.open;
      if (data.href) el.dataset.href = data.href; else delete el.dataset.href;
      this.setText(el, data.text || "");
      el.dataset.orig = data.text || "";
    },

    text: function (el) { return el.textContent.replace(/ /g, " ").replace(/\n/g, " "); },

    setText: function (el, text) {
      el.textContent = text;
      if (text === "") el.appendChild(document.createElement("br"));
    },

    depth: function (el) { return parseInt(el.dataset.depth || "0", 10) || 0; },

    setDepth: function (el, depth) {
      depth = Math.max(0, depth);
      el.dataset.depth = String(depth);
      el.style.setProperty("--d", String(depth));
    },

    locked: function (el) { return el.dataset.kind === "project"; },

    lineOf: function (node) {
      while (node && node !== this.root) {
        if (node.nodeType === 1 && node.classList.contains("pkp-ol-line")) return node;
        node = node.parentNode;
      }
      return null;
    },

    // The lines under `el` (deeper, directly following).
    branch: function (el) {
      var all = this.lines();
      var i = all.indexOf(el);
      var d = this.depth(el);
      var out = [];
      for (var j = i + 1; j < all.length && this.depth(all[j]) > d; j++) out.push(all[j]);
      return out;
    },

    refreshEmpty: function () {
      var all = this.lines();
      if (all.length === 0) {
        this.root.appendChild(this.makeLine({ text: "", depth: 0 }));
        all = this.lines();
      }
      var empty = all.length === 1 && this.text(all[0]) === "" && !all[0].dataset.id;
      this.root.dataset.empty = empty ? "1" : "0";
      all[0].dataset.placeholder = this.el.dataset.placeholder || "";
    },

    // Whatever the browser did, the root holds line elements and nothing
    // else, and no line holds anything but text.
    normalize: function () {
      var self = this;
      Array.prototype.slice.call(this.root.childNodes).forEach(function (node) {
        if (node.nodeType === 1 && node.classList.contains("pkp-ol-line")) {
          if (node.querySelector("div,p,span,b,i,u,a,font")) self.setText(node, self.text(node));
          return;
        }
        var text = (node.textContent || "").trim();
        if (text === "") {
          self.root.removeChild(node);
        } else {
          var line = self.makeLine({ text: text, depth: 0 });
          self.root.replaceChild(line, node);
        }
      });
      // A browser that split a line itself copied the id onto both halves.
      var seen = {};
      this.lines().forEach(function (el) {
        var id = el.dataset.id;
        if (!id) return;
        if (seen[id]) {
          delete el.dataset.id;
          el.dataset.tmp = tmpId();
          el.dataset.ref = "";
          el.dataset.count = "";
        }
        seen[id] = true;
      });
      this.clampDepths();
      this.refreshEmpty();
    },

    clampDepths: function () {
      var prev = -1;
      var self = this;
      this.lines().forEach(function (el) {
        var d = Math.min(self.depth(el), prev + 1);
        if (d !== self.depth(el)) self.setDepth(el, d);
        prev = d;
      });
    },

    // ── caret ────────────────────────────────────────────────────────

    caret: function () {
      var sel = window.getSelection();
      if (!sel || sel.rangeCount === 0) return null;
      var range = sel.getRangeAt(0);
      if (!this.root.contains(range.startContainer)) return null;
      var start = this.point(range.startContainer, range.startOffset);
      var end = range.collapsed ? start : this.point(range.endContainer, range.endOffset);
      if (!start || !end) return null;
      return { start: start, end: end, collapsed: range.collapsed, multi: start.line !== end.line };
    },

    point: function (node, offset) {
      var line = this.lineOf(node);
      if (!line) {
        // On the root itself: between two lines.
        if (node === this.root) {
          var all = this.lines();
          var el = all[Math.min(offset, all.length - 1)];
          if (!el) return null;
          return { line: el, offset: offset >= all.length ? this.text(el).length : 0 };
        }
        return null;
      }
      var r = document.createRange();
      r.selectNodeContents(line);
      try { r.setEnd(node, offset); } catch (_e) { return { line: line, offset: 0 }; }
      return { line: line, offset: r.toString().length };
    },

    setCaret: function (line, offset) {
      if (!line || !line.isConnected) return;
      var sel = window.getSelection();
      var range = document.createRange();
      var node = line.firstChild;
      if (!node || node.nodeType !== 3) {
        range.setStart(line, 0);
      } else {
        range.setStart(node, Math.min(offset, node.length));
      }
      range.collapse(true);
      sel.removeAllRanges();
      sel.addRange(range);
      if (this.locked(line)) return;
      line.scrollIntoView({ block: "nearest" });
    },

    markCurrent: function () {
      var c = this.caret();
      var cur = c && c.collapsed ? c.start.line : null;
      this.lines().forEach(function (el) { el.classList.toggle("pkp-ol-cur", el === cur); });
    },

    // ── undo ─────────────────────────────────────────────────────────

    snapshot: function () {
      var self = this;
      var c = this.caret();
      var all = this.lines();
      return {
        lines: all.map(function (el) {
          return {
            id: el.dataset.id, tmp: el.dataset.tmp, text: self.text(el), depth: self.depth(el),
            done: el.dataset.done === "1", ref: el.dataset.ref, count: el.dataset.count,
            kind: el.dataset.kind, open: el.dataset.open, href: el.dataset.href
          };
        }),
        at: c ? { index: all.indexOf(c.start.line), offset: c.start.offset } : null
      };
    },

    remember: function () {
      this.undoStack.push(this.snapshot());
      if (this.undoStack.length > 200) this.undoStack.shift();
      this.redoStack = [];
    },

    restore: function (snap) {
      var self = this;
      this.root.textContent = "";
      snap.lines.forEach(function (data) { self.root.appendChild(self.makeLine(data)); });
      this.refreshEmpty();
      if (snap.at) {
        var el = this.lines()[snap.at.index];
        if (el) this.setCaret(el, snap.at.offset);
      }
      this.changed();
    },

    undo: function (redo) {
      var from = redo ? this.redoStack : this.undoStack;
      var to = redo ? this.undoStack : this.redoStack;
      if (from.length === 0) return;
      to.push(this.snapshot());
      this.restore(from.pop());
    },

    // ── editing ──────────────────────────────────────────────────────

    // Removes what a selection across lines covers: lines wholly inside go,
    // the first keeps what is before the selection, the last what is after
    // it. Two tasks are never fused into one by a keystroke. Returns the
    // point to type at.
    deleteRange: function (c) {
      var all = this.lines();
      var i = all.indexOf(c.start.line);
      var j = all.indexOf(c.end.line);
      var first = c.start.line;
      var last = c.end.line;
      var self = this;

      if (i === j) {
        var t = this.text(first);
        this.setText(first, t.slice(0, c.start.offset) + t.slice(c.end.offset));
        return { line: first, offset: c.start.offset };
      }

      for (var k = i + 1; k < j; k++) if (!this.locked(all[k])) this.root.removeChild(all[k]);

      var lastText = this.text(last);
      var tail = lastText.slice(c.end.offset);
      if (!this.locked(last)) {
        if (tail === "" || c.end.offset >= lastText.length) this.root.removeChild(last);
        else if (c.end.offset > 0) this.setText(last, tail);
      }

      if (this.locked(first)) return { line: first, offset: 0 };
      var head = this.text(first).slice(0, c.start.offset);
      if (head === "" && c.start.offset === 0 && first.isConnected && this.lines().length > 1 && self.text(first) !== "") {
        // The whole first line was selected too.
        var next = first.nextElementSibling || first.previousElementSibling;
        this.root.removeChild(first);
        this.refreshEmpty();
        var at = next && next.isConnected ? next : this.lines()[0];
        return { line: at, offset: 0, whole: true };
      }
      this.setText(first, head);
      return { line: first, offset: head.length };
    },

    insertText: function (at, text) {
      var t = this.text(at.line);
      this.setText(at.line, t.slice(0, at.offset) + text + t.slice(at.offset));
      this.setCaret(at.line, at.offset + text.length);
    },

    splitLine: function (at) {
      var line = at.line;
      if (this.locked(line)) return;
      var t = this.text(line);
      var head = t.slice(0, at.offset).replace(/\s+$/, "");
      var tail = t.slice(at.offset).replace(/^\s+/, "");

      // Enter on an empty indented line steps it out one level.
      if (t === "" && this.depth(line) > 0) {
        this.setDepth(line, this.depth(line) - 1);
        this.setCaret(line, 0);
        return;
      }

      // Enter at the very start pushes the task down: the new, empty line
      // goes above and the task keeps its line.
      if (at.offset === 0 && t !== "") {
        var above = this.makeLine({ text: "", depth: this.depth(line) });
        this.root.insertBefore(above, line);
        this.setCaret(line, 0);
        return;
      }

      this.setText(line, head);
      var d = this.depth(line);
      var kids = this.branch(line);
      // A new line after a task that has subtasks is its first subtask —
      // unless the text was split, when the second half stays a sibling
      // placed after the whole branch.
      var fresh;
      if (tail === "" && kids.length > 0) {
        fresh = this.makeLine({ text: "", depth: d + 1 });
        this.root.insertBefore(fresh, line.nextSibling);
      } else {
        fresh = this.makeLine({ text: tail, depth: d });
        var after = kids.length ? kids[kids.length - 1] : line;
        this.root.insertBefore(fresh, after.nextSibling);
      }
      this.setCaret(fresh, 0);
    },

    onBeforeInput: function (e) {
      if (!this.canEdit) { e.preventDefault(); return; }
      var type = e.inputType || "";
      var c = this.caret();
      if (!c) return;

      if (type === "historyUndo") { e.preventDefault(); this.undo(false); return; }
      if (type === "historyRedo") { e.preventDefault(); this.undo(true); return; }
      if (type === "insertFromPaste" || type === "insertFromDrop" || type === "deleteByCut") {
        // The paste and cut events do these.
        e.preventDefault();
        return;
      }
      if (/^format/.test(type)) { e.preventDefault(); return; }

      if (this.locked(c.start.line) && !c.multi) { e.preventDefault(); return; }

      if (c.multi) {
        if (this.composing || type === "insertCompositionText") return;
        e.preventDefault();
        this.remember();
        var at = this.deleteRange(c);
        if (type === "insertText" && e.data && at.line && !this.locked(at.line)) {
          if (at.whole) {
            var fresh = this.makeLine({ text: "", depth: this.depth(at.line) });
            this.root.insertBefore(fresh, at.line);
            at = { line: fresh, offset: 0 };
          }
          this.insertText(at, e.data);
        } else if (type === "insertParagraph" || type === "insertLineBreak") {
          this.setCaret(at.line, at.offset);
          this.splitLine(at);
        } else if (at.line) {
          this.setCaret(at.line, at.offset);
        }
        this.changed();
        return;
      }

      if (type === "insertParagraph" || type === "insertLineBreak") {
        e.preventDefault();
        this.remember();
        var point = c.collapsed ? c.start : this.deleteRange(c);
        this.splitLine(point);
        this.changed();
        return;
      }

      if (c.collapsed && (type === "deleteContentBackward" || type === "deleteWordBackward" || type === "deleteSoftLineBackward" || type === "deleteHardLineBackward") && c.start.offset === 0) {
        e.preventDefault();
        var line = c.start.line;
        if (this.depth(line) > 0) {
          this.remember();
          this.outdent([line]);
        } else if (this.text(line) === "") {
          var prev = line.previousElementSibling;
          if (prev || this.lines().length > 1) {
            this.remember();
            this.root.removeChild(line);
            this.refreshEmpty();
            var to = prev || this.lines()[0];
            this.setCaret(to, prev ? this.text(to).length : 0);
          }
        }
        this.changed();
        return;
      }

      if (c.collapsed && (type === "deleteContentForward" || type === "deleteWordForward" || type === "deleteSoftLineForward" || type === "deleteHardLineForward") && c.start.offset >= this.text(c.start.line).length) {
        // The end of a line: nothing to delete but the line break, and two
        // tasks are not joined by a keystroke.
        e.preventDefault();
        var cur = c.start.line;
        if (this.text(cur) === "" && this.lines().length > 1 && this.depth(cur) === 0) {
          this.remember();
          var nxt = cur.nextElementSibling || cur.previousElementSibling;
          this.root.removeChild(cur);
          this.refreshEmpty();
          this.setCaret(nxt, 0);
          this.changed();
        }
        return;
      }

      // Typing inside one line is the browser's own business; a pause in
      // it is one undo step.
      if (!this.typing) {
        this.remember();
        this.typing = true;
        var self = this;
        clearTimeout(this.typingTimer);
        this.typingTimer = setTimeout(function () { self.typing = false; }, 1500);
      }
    },

    onInput: function () {
      if (this.composing) return;
      var c = this.caret();
      this.normalize();
      if (c && c.start.line && c.start.line.isConnected && this.text(c.start.line) === "" && !c.start.line.firstChild) {
        this.setText(c.start.line, "");
        this.setCaret(c.start.line, 0);
      }
      this.changed();
    },

    indent: function (lines) {
      var self = this;
      var all = this.lines();
      var set = this.withBranches(lines);
      var first = set[0];
      var i = all.indexOf(first);
      if (i <= 0) return;
      if (this.depth(first) > this.depth(all[i - 1])) return;
      set.forEach(function (el) { self.setDepth(el, self.depth(el) + 1); });
    },

    outdent: function (lines) {
      var self = this;
      var set = this.withBranches(lines);
      if (this.depth(set[0]) === 0) return;
      set.forEach(function (el) { self.setDepth(el, self.depth(el) - 1); });
      this.clampDepths();
    },

    // The lines named, each with what sits under it, in list order.
    withBranches: function (lines) {
      var self = this;
      var all = this.lines();
      var pick = {};
      lines.forEach(function (el) {
        pick[all.indexOf(el)] = true;
        self.branch(el).forEach(function (kid) { pick[all.indexOf(kid)] = true; });
      });
      return all.filter(function (_el, i) { return pick[i]; });
    },

    selectedLines: function (c) {
      var all = this.lines();
      var i = all.indexOf(c.start.line);
      var j = all.indexOf(c.end.line);
      if (c.multi && c.end.offset === 0) j -= 1;
      return all.slice(i, Math.max(i, j) + 1);
    },

    move: function (line, dir) {
      var all = this.lines();
      var block = [line].concat(this.branch(line));
      var d = this.depth(line);
      var i = all.indexOf(line);
      var self = this;
      if (dir < 0) {
        // The sibling above (same depth, nothing shallower in between).
        var k = i - 1;
        while (k >= 0 && this.depth(all[k]) > d) k--;
        if (k < 0 || this.depth(all[k]) < d) return;
        block.forEach(function (el) { self.root.insertBefore(el, all[k]); });
      } else {
        var after = i + block.length;
        if (after >= all.length || this.depth(all[after]) < d) return;
        var next = all[after];
        var nextBlock = [next].concat(this.branch(next));
        var anchor = nextBlock[nextBlock.length - 1].nextSibling;
        block.forEach(function (el) { self.root.insertBefore(el, anchor); });
      }
    },

    onKeyDown: function (e) {
      var c = this.caret();
      if (!c) return;
      var mod = e.metaKey || e.ctrlKey;

      if (mod && !e.altKey && (e.key === "z" || e.key === "Z")) {
        e.preventDefault();
        this.undo(e.shiftKey);
        return;
      }
      if (mod && !e.altKey && (e.key === "y" || e.key === "Y")) {
        e.preventDefault();
        this.undo(true);
        return;
      }
      // Ctrl/⌘ + Shift + Enter ticks the line (the box in the gutter is
      // otherwise a mouse target only); Ctrl/⌘ + Enter opens it.
      if (mod && e.shiftKey && e.key === "Enter") {
        e.preventDefault();
        if (c.collapsed) this.tick(c.start.line);
        return;
      }
      if (mod && e.key === "Enter") {
        e.preventDefault();
        this.open(c.start.line);
        return;
      }
      if (!this.canEdit) return;

      if (e.key === "Tab") {
        e.preventDefault();
        if (!this.canNest && !e.shiftKey) return;
        this.remember();
        var lines = this.selectedLines(c);
        var keep = { line: c.start.line, offset: c.start.offset };
        if (e.shiftKey) this.outdent(lines); else this.indent(lines);
        if (c.collapsed) this.setCaret(keep.line, keep.offset);
        this.changed();
        return;
      }
      if (e.altKey && (e.key === "ArrowUp" || e.key === "ArrowDown") && c.collapsed) {
        e.preventDefault();
        this.remember();
        var off = c.start.offset;
        this.move(c.start.line, e.key === "ArrowUp" ? -1 : 1);
        this.setCaret(c.start.line, off);
        this.changed();
        return;
      }
      if (e.key === "Escape" && c.collapsed && c.start.line.dataset.id) {
        var line = c.start.line;
        if (this.text(line) !== line.dataset.orig) {
          e.preventDefault();
          this.setText(line, line.dataset.orig || "");
          this.setCaret(line, (line.dataset.orig || "").length);
          this.changed();
        }
      }
    },

    // ── clipboard ────────────────────────────────────────────────────

    onCopy: function (e, cut) {
      var c = this.caret();
      if (!c || c.collapsed) return;
      var whole = !c.multi && c.start.offset === 0 && c.end.offset >= this.text(c.start.line).length && this.text(c.start.line) !== "";
      if (!c.multi && !whole) {
        // Part of one line: ordinary text.
        if (cut && this.canEdit) { this.remember(); var self = this; setTimeout(function () { self.onInput(); }, 0); }
        return;
      }
      e.preventDefault();
      var self2 = this;
      var lines = this.selectedLines(c).filter(function (el) { return !self2.locked(el); });
      if (lines.length === 0) return;
      var base = Math.min.apply(null, lines.map(function (el) { return self2.depth(el); }));
      var rows = lines.map(function (el) {
        return { id: el.dataset.id || null, text: self2.text(el), depth: self2.depth(el) - base, done: el.dataset.done === "1" };
      }).filter(function (row) { return row.text.trim() !== ""; });
      var plain = rows.map(function (row) {
        return new Array(row.depth + 1).join("\t") + (row.done ? "[x] " : "") + row.text;
      }).join("\n");
      e.clipboardData.setData("text/plain", plain);
      e.clipboardData.setData(MIME, JSON.stringify({ plain: plain, rows: rows }));
      if (cut && this.canEdit) {
        this.remember();
        lines.forEach(function (el) { self2.root.removeChild(el); });
        this.refreshEmpty();
        this.clampDepths();
        var all = this.lines();
        var at = all[Math.min(all.length - 1, Math.max(0, all.indexOf(c.start.line)))] || all[0];
        if (!at.isConnected) at = all[0];
        this.setCaret(at, 0);
        this.changed();
      }
    },

    onPaste: function (e) {
      e.preventDefault();
      if (!this.canEdit) return;
      var c = this.caret();
      if (!c) return;
      var plain = (e.clipboardData && e.clipboardData.getData("text/plain")) || "";
      if (plain === "") return;
      var rows = null;
      try {
        var raw = e.clipboardData.getData(MIME);
        var payload = raw ? JSON.parse(raw) : null;
        // Only when the text is still what was cut: a clipboard edited on
        // the way here is new text, not those tasks.
        if (payload && payload.plain === plain) rows = payload.rows;
      } catch (_e) { rows = null; }

      // Nothing is pasted onto (or across from) a sub-project line: refuse
      // before touching the lines, not after.
      if (this.locked(c.start.line)) return;
      this.remember();
      var at = c.collapsed ? c.start : this.deleteRange(c);
      if (!at.line || this.locked(at.line)) { this.changed(); return; }

      if (!rows && plain.indexOf("\n") === -1) {
        this.insertText(at, plain.replace(/\s+/g, " "));
        this.changed();
        return;
      }

      if (!rows) rows = parsePasted(plain);
      if (rows.length === 0) return;

      var self = this;
      var present = {};
      this.lines().forEach(function (el) { if (el.dataset.id) present[el.dataset.id] = true; });
      var base = this.depth(at.line);
      var target = at.line;
      var anchor;
      var made = [];
      var replace = this.text(target) === "" && !target.dataset.id;

      if (replace) {
        anchor = target;
      } else {
        var kids = this.branch(target);
        anchor = (kids.length ? kids[kids.length - 1] : target).nextSibling;
      }
      rows.forEach(function (row) {
        // A cut task that is no longer in the list comes back as itself;
        // one that is still here (copied) is a new task with the same text.
        var id = row.id && !present[row.id] ? row.id : null;
        if (id) present[id] = true;
        var el = self.makeLine({ id: id, text: row.text, depth: base + (row.depth || 0), done: row.done });
        self.root.insertBefore(el, anchor);
        made.push(el);
      });
      if (replace) this.root.removeChild(target);
      this.clampDepths();
      this.refreshEmpty();
      var last = made[made.length - 1];
      this.setCaret(last, this.text(last).length);
      this.changed();
    },

    // ── the gutter and the row's end ─────────────────────────────────

    onClick: function (e) {
      var line = this.lineOf(e.target);
      if (!line || e.target !== line) {
        if (!line) return;
      }
      var rect = line.getBoundingClientRect();
      var rem = parseFloat(getComputedStyle(document.documentElement).fontSize) || 16;
      var x = e.clientX - rect.left;
      var handles = this.root.dataset.handles === "1" ? 1.1 : 0;
      var gutter = (0.1 + handles + this.depth(line) * INDENT_REM) * rem;
      // The ✕ is the line's last 1.6rem.
      if (this.root.dataset.del === "1" && line.dataset.id && !this.locked(line) &&
          rect.right - e.clientX <= 1.6 * rem && e.clientY - rect.top < 1.9 * rem) {
        e.preventDefault();
        this.removeLine(line);
        return;
      }
      if (x >= gutter && x <= gutter + 1.6 * rem && e.clientY - rect.top < 1.9 * rem) {
        e.preventDefault();
        this.tick(line);
        return;
      }
      if (rect.right - e.clientX <= 4.5 * rem && line.dataset.id && e.clientY - rect.top < 1.9 * rem) {
        var textRange = document.createRange();
        textRange.selectNodeContents(line);
        var tr = textRange.getBoundingClientRect();
        if (e.clientX > tr.right + 4 || this.locked(line)) {
          e.preventDefault();
          this.open(line);
        }
      } else if (this.locked(line)) {
        this.open(line);
      }
    },

    // The ✕: the line goes, as if its text had been cut — the server deletes
    // the task, or holds it when it carries work. Its subtasks stay, one
    // level up. Undo brings it back.
    removeLine: function (line) {
      if (!this.canEdit || this.locked(line)) return;
      this.remember();
      var next = line.nextElementSibling || line.previousElementSibling;
      this.root.removeChild(line);
      this.clampDepths();
      this.refreshEmpty();
      if (next && next.isConnected) this.setCaret(next, 0);
      this.changed();
    },

    // Drag handles: press on the grip, drop above or below another line. The
    // line moves with everything under it and takes the depth of the line it
    // lands beside.
    onPointerDown: function (e) {
      if (this.root.dataset.handles !== "1" || e.button !== 0) return;
      var line = this.lineOf(e.target);
      if (!line || this.locked(line)) return;
      var rem = parseFloat(getComputedStyle(document.documentElement).fontSize) || 16;
      var x = e.clientX - line.getBoundingClientRect().left;
      var grip = this.depth(line) * INDENT_REM * rem;
      if (x < grip || x > grip + 1.2 * rem) return;
      e.preventDefault();
      var self = this;
      var block = [line].concat(this.branch(line));
      block.forEach(function (el) { el.classList.add("pkp-ol-dragging"); });
      var target = null;
      var where = null;
      var clear = function () {
        self.lines().forEach(function (el) { delete el.dataset.drop; });
      };
      var move = function (ev) {
        clear();
        target = null;
        var lines = self.lines().filter(function (el) { return block.indexOf(el) === -1; });
        for (var i = 0; i < lines.length; i++) {
          var r = lines[i].getBoundingClientRect();
          if (ev.clientY < r.top + r.height / 2) { target = lines[i]; where = "before"; break; }
          target = lines[i];
          where = "after";
        }
        if (target) target.dataset.drop = where;
      };
      var up = function () {
        document.removeEventListener("pointermove", move);
        document.removeEventListener("pointerup", up);
        block.forEach(function (el) { el.classList.remove("pkp-ol-dragging"); });
        clear();
        if (!target) return;
        self.remember();
        var shift = self.depth(target) - self.depth(line);
        var anchor = where === "before" ? target : (self.branch(target).slice(-1)[0] || target).nextSibling;
        block.forEach(function (el) {
          self.root.insertBefore(el, anchor);
          self.setDepth(el, self.depth(el) + shift);
        });
        self.clampDepths();
        self.changed();
      };
      document.addEventListener("pointermove", move);
      document.addEventListener("pointerup", up);
    },

    tick: function (line, force) {
      if (!this.canTick || this.locked(line)) return;
      var done = line.dataset.done !== "1";
      var self = this;
      if (!line.dataset.id) {
        line.dataset.done = done ? "1" : "0";
        this.changed();
        return;
      }
      line.dataset.done = done ? "1" : "0";
      this.pushEvent("outline_tick", { id: line.dataset.id, done: done, force: !!force }, function (reply) {
        if (reply && reply.asked) {
          // The page asked first (someone else's subtasks); its answer
          // refreshes the list.
          line.dataset.done = done ? "0" : "1";
        } else if (reply && reply.error) {
          line.dataset.done = done ? "0" : "1";
          self.say(reply.error, "warn");
        }
      });
    },

    open: function (line) {
      if (!line || !line.dataset.id) return;
      var self = this;
      var go = function () {
        if (line.dataset.open) {
          var o = JSON.parse(line.dataset.open);
          self.pushEvent("open_embed", { lv: o.lv, session: o.session });
        } else if (line.dataset.href) {
          var a = document.createElement("a");
          a.href = line.dataset.href;
          a.setAttribute("data-phx-link", "redirect");
          a.setAttribute("data-phx-link-state", "push");
          a.style.display = "none";
          self.el.appendChild(a);
          a.click();
          self.el.removeChild(a);
        }
      };
      if (this.dirty || this.inflight) this.flush(go); else go();
    },

    // ── the bar under the list ───────────────────────────────────────

    say: function (text, tone) {
      this.bar.textContent = text || "";
      if (tone) this.bar.dataset.tone = tone; else delete this.bar.dataset.tone;
    },

    // ── talking to the server ────────────────────────────────────────

    changed: function () {
      var self = this;
      this.dirty = true;
      this.refreshEmpty();
      clearTimeout(this.timer);
      this.timer = setTimeout(function () { self.sync(); }, SYNC_MS);
    },

    flush: function (then) {
      clearTimeout(this.timer);
      if (this.dirty && !this.inflight) this.sync(then);
      else if (this.inflight && then) this.afterSync = then;
      else if (then) then();
    },

    sync: function (then) {
      var self = this;
      if (!this.canEdit) return;
      if (this.inflight || this.composing) {
        if (then) this.afterSync = then;
        return;
      }
      this.normalize();
      this.inflight = true;
      this.dirty = false;
      var sent = this.lines();
      var lines = sent.map(function (el) {
        return {
          id: el.dataset.id || null,
          tmp: el.dataset.tmp || null,
          text: self.text(el),
          depth: self.depth(el),
          done: el.dataset.done === "1"
        };
      });
      this.say(this.el.dataset.saving || "");
      this.pushEvent("outline_sync", { lines: lines, known: Object.keys(this.known) }, function (reply) {
        self.inflight = false;
        if (!reply || reply.error) {
          self.dirty = true;
          self.say((reply && reply.error) || self.el.dataset.failed || "", "warn");
          return;
        }
        var created = reply.created || {};
        self.lines().forEach(function (el) {
          var made = el.dataset.tmp && created[el.dataset.tmp];
          if (made && !el.dataset.id) {
            el.dataset.id = made.uuid;
            el.dataset.ref = made.ref || "";
            if (made.open) el.dataset.open = made.open;
            if (made.href) el.dataset.href = made.href;
            el.dataset.orig = self.text(el);
            self.known[made.uuid] = true;
          }
        });
        (reply.gone || []).forEach(function (id) {
          delete self.known[id];
          self.lines().forEach(function (el) {
            if (el.dataset.id === id) { delete el.dataset.id; el.dataset.ref = ""; el.dataset.tmp = tmpId(); }
          });
        });
        self.say(reply.note || self.el.dataset.saved || "", reply.note ? "warn" : null);
        var next = self.afterSync;
        self.afterSync = null;
        if (self.dirty) self.changed();
        else self.maybeApplyRemote();
        if (next) next();
      });
      if (then) this.afterSync = then;
    },

    maybeApplyRemote: function () {
      if (!this.pendingRemote || this.dirty || this.inflight || this.composing) return;
      var lines = this.pendingRemote;
      this.pendingRemote = null;
      this.applyRemote(lines);
    },

    // The server's list, laid over what is on screen without disturbing
    // the caret: a line that already exists is reused (and moved), new
    // ones are made, lines the server no longer has go — except the blank
    // or not-yet-saved ones, which stay where they are.
    applyRemote: function (lines) {
      var self = this;
      var c = this.caret();
      var keep = c && c.collapsed ? { line: c.start.line, offset: c.start.offset } : null;
      var byId = {};
      var locals = [];
      this.lines().forEach(function (el) {
        if (el.dataset.id) byId[el.dataset.id] = el;
        else locals.push({ el: el, after: el.previousElementSibling, before: el.nextElementSibling });
      });

      var frag = document.createDocumentFragment();
      // What the browser has been shown is what the server last sent:
      // a task gone from there is no longer this list's to remove.
      this.known = {};
      lines.forEach(function (data) {
        self.known[data.id] = true;
        var el = byId[data.id];
        if (el) {
          delete byId[data.id];
          var typed = self.text(el);
          var mine = keep && keep.line === el && typed !== el.dataset.orig;
          var text = mine ? typed : data.text;
          self.fill(el, Object.assign({}, data, { text: text }));
          el.dataset.orig = data.text;
        } else {
          el = self.makeLine(data);
        }
        frag.appendChild(el);
      });
      Object.keys(byId).forEach(function (id) {
        var el = byId[id];
        if (el.parentNode === self.root) self.root.removeChild(el);
      });
      this.root.appendChild(frag);
      locals.forEach(function (local) {
        if (self.text(local.el) === "" && local.el !== (keep && keep.line) && lines.length > 0) {
          if (local.el.parentNode === self.root) self.root.removeChild(local.el);
          return;
        }
        // Beside the line it followed; failing that, before the one it
        // preceded; only then at the end — never jumped to the top.
        var after = local.after && local.after.isConnected ? local.after : null;
        var before = local.before && local.before.isConnected ? local.before : null;
        if (after) self.root.insertBefore(local.el, after.nextSibling);
        else if (before) self.root.insertBefore(local.el, before);
        else self.root.appendChild(local.el);
      });
      this.refreshEmpty();
      if (keep && keep.line.isConnected && document.activeElement === this.root) this.setCaret(keep.line, keep.offset);
    }
  };

  /*
   * PkpTitle: a task's title on a card row, edited in place. Enter saves
   * and adds a task below; Tab / Shift+Tab nest and un-nest; Backspace on
   * an emptied title of a new task removes it; Ctrl+Enter opens the form.
   * Pasting several lines adds a task per line below.
   */
  var Title = {
    mounted: function () {
      var self = this;
      var el = this.el;
      this.saved = el.value;
      el.addEventListener("keydown", function (e) {
        var mod = e.metaKey || e.ctrlKey;
        if (e.key === "Enter" && mod) {
          e.preventDefault();
          self.save(function () { self.pushEvent("outline_open", { id: el.dataset.id }); });
        } else if (e.key === "Enter") {
          e.preventDefault();
          var at = el.selectionStart;
          var head = el.value.slice(0, at);
          var tail = el.selectionEnd >= el.value.length ? "" : el.value.slice(el.selectionEnd);
          if (tail !== "") el.value = head;
          self.save(function () { self.pushEvent("outline_add", { after: el.dataset.id, text: tail }); });
        } else if (e.key === "Tab") {
          e.preventDefault();
          self.save(function () { self.pushEvent("outline_nest", { id: el.dataset.id, dir: e.shiftKey ? "out" : "in" }); });
        } else if (e.key === "Escape") {
          el.value = self.saved;
          el.blur();
        } else if (e.key === "Backspace" && el.value === "") {
          e.preventDefault();
          self.pushEvent("outline_drop", { id: el.dataset.id });
        } else if (e.key === "ArrowUp" || e.key === "ArrowDown") {
          var all = Array.prototype.slice.call(document.querySelectorAll("[phx-hook='PkpTitle']"));
          var i = all.indexOf(el);
          var to = all[i + (e.key === "ArrowUp" ? -1 : 1)];
          if (to && !e.altKey && !e.shiftKey) { e.preventDefault(); to.focus(); }
        }
      });
      el.addEventListener("paste", function (e) {
        var plain = (e.clipboardData && e.clipboardData.getData("text/plain")) || "";
        if (plain.indexOf("\n") === -1) return;
        e.preventDefault();
        var rows = parsePasted(plain);
        if (rows.length === 0) return;
        self.save(function () { self.pushEvent("outline_paste", { after: el.dataset.id, lines: rows }); });
      });
      el.addEventListener("blur", function () {
        if (el.value.trim() === "") { self.pushEvent("outline_drop", { id: el.dataset.id }); return; }
        // Saved, then the row turns back into the task's link.
        self.save(function () { self.pushEvent("outline_blur", { id: el.dataset.id }); });
      });
      this.wanted = el.dataset.focus === "1";
      if (this.wanted) { el.focus(); el.setSelectionRange(0, 0); }
    },
    updated: function () {
      if (document.activeElement !== this.el) this.saved = this.el.value;
      // Only on the change to "take the cursor", not on every refresh.
      var wants = this.el.dataset.focus === "1";
      if (wants && !this.wanted && document.activeElement !== this.el) {
        this.el.focus();
        this.el.setSelectionRange(0, 0);
      }
      this.wanted = wants;
    },
    save: function (then) {
      var el = this.el;
      var self = this;
      var value = el.value.replace(/\s+/g, " ").trim();
      if (value === this.saved || value === "") { if (then) then(); return; }
      this.pushEvent("outline_rename", { id: el.dataset.id, text: value }, function () {
        self.saved = value;
        if (then) then();
      });
    }
  };

  /*
   * PkpLinks: a task list's connections, shown without writing them on the
   * cards. Hovering a connected task (a fine pointer only) marks the tasks
   * it waits on and the ones it unlocks, draws arrows between them in the
   * list's left gutter (into the hovered task from what it waits on, out of
   * it to what it unlocks) and fades every other task to half; its trace
   * button (and the card's ⋮ "Trace connections") does the same for the
   * whole chain, before and after, and it stays until it is turned off: the
   * button or the menu entry again, or Escape. A click elsewhere no longer
   * ends it (Max, 2026-11-27: "stay on until the trace is turned off"). All here
   * in the browser from `data-links` ([[before, after], …]); the server is
   * never asked.
   *
   * Nothing on a card is touched: the marks are this hook's own <style>
   * rules, keyed by task uuid (the labels are their `content`), so a
   * LiveView patch of a card — a status changing while it is traced —
   * cannot strip them. Only the button's aria-pressed is set on the DOM,
   * and `updated` sets it again. The arrows live in the list's own
   * `<svg data-pkp-arrows phx-update="ignore">`, which a patch leaves alone.
   */
  var LINKS_STYLE_ID = "pkp-links-style";
  var LINKS_CSS = [
    "[data-pkp-card]{transition:opacity .12s,background-color .12s}",
    // The label is a tab on the card's top-left edge, out of the row's flow:
    // it comes and goes without moving anything (the view icon stays put).
    "[data-pkp-rel]{position:absolute;left:.75rem;top:-.6rem;z-index:1;pointer-events:none;display:inline-flex;align-items:center;gap:.3rem;font-size:.7rem;font-weight:600;line-height:1.15rem;white-space:nowrap;border-radius:999px}",
    // While no arrows show, a top-level card reaches over the gutter they
    // use (its contents stay put); `apply` draws it back while they show.
    ".pkp-links-gutter .pkp-row-card{margin-left:-2rem;padding-left:2rem;transition:margin-left .15s ease,padding-left .15s ease}",
    // A phone has no width for a gutter: it is there only while a chain is traced.
    "@media (max-width:639.98px){.pkp-links-gutter .pkp-row-card{margin-left:0;padding-left:0}}",
    ".pkp-links-gutter.sortable-dragging .pkp-row-card,.pkp-links-gutter .sortable-ghost .pkp-row-card{transition:none}",
    "@media (prefers-reduced-motion:reduce){[data-pkp-card],.pkp-links-gutter .pkp-row-card{transition:none}}"
  ].join("\n");
  var LK_BEFORE = "#7c5cd6", LK_AFTER = "#e0682b", LK_AFTER_TEXT = "#d0571d";
  var LK_PRIMARY = "var(--color-primary,#4f46e5)";

  function cssString(text) {
    return '"' + String(text || "").replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/[\r\n]+/g, " ") + '"';
  }

  var Links = {
    mounted: function () {
      if (!document.getElementById(LINKS_STYLE_ID)) {
        var style = adoptStyle(document.createElement("style"));
        style.id = LINKS_STYLE_ID;
        style.textContent = LINKS_CSS;
        document.head.appendChild(style);
      }
      var self = this;
      this.marks = adoptStyle(document.createElement("style"));
      this.marks.setAttribute("data-pkp-links-for", this.el.id);
      document.head.appendChild(this.marks);
      this.pin = null;
      this.hover = null;
      this.arrows = this.el.querySelector("[data-pkp-arrows]");
      this.onResize = function () { if (self.pin !== null || self.hover !== null) self.apply(); };
      window.addEventListener("resize", this.onResize);
      this.fine = window.matchMedia("(hover: hover) and (pointer: fine)");
      this.read();

      // Hover after a short pause; between two cards the highlight moves
      // straight over, and leaving clears after a grace period — moving
      // down the list does not flicker.
      this.onOver = function (e) {
        if (!self.fine.matches) return;
        var card = e.target.closest("[data-pkp-card]");
        if (!card || !self.el.contains(card)) return;
        var id = card.getAttribute("data-pkp-card");
        clearTimeout(self.leaveT);
        clearTimeout(self.enterT);
        if (!self.linked(id)) { self.leaveT = setTimeout(function () { self.setHover(null); }, 90); return; }
        if (self.hover === id) return;
        self.enterT = setTimeout(function () { self.setHover(id); }, self.hover === null ? 140 : 60);
      };
      this.onOut = function (e) {
        if (!self.fine.matches) return;
        var card = e.target.closest("[data-pkp-card]");
        if (!card || card.contains(e.relatedTarget)) return;
        clearTimeout(self.enterT);
        clearTimeout(self.leaveT);
        self.leaveT = setTimeout(function () { self.setHover(null); }, 120);
      };
      this.onClick = function (e) {
        var button = e.target.closest("[data-pkp-trace]");
        if (!button || !self.el.contains(button)) return;
        e.preventDefault();
        var id = button.getAttribute("data-pkp-trace");
        self.pin = self.pin === id ? null : id;
        self.hover = null;
        self.apply();
      };
      this.onFocus = function (e) {
        var button = e.target.closest && e.target.closest("[data-pkp-trace]");
        if (button && self.pin === null) self.setHover(button.getAttribute("data-pkp-trace"));
      };
      this.onBlur = function (e) {
        if (e.target.closest && e.target.closest("[data-pkp-trace]") && self.pin === null) self.setHover(null);
      };
      this.onKey = function (e) {
        if (e.key === "Escape" && (self.pin !== null || self.hover !== null)) {
          self.pin = null;
          self.hover = null;
          self.apply();
        }
      };
      // A trace stays until it is turned off (Max, 2026-11-27); a click
      // elsewhere used to end it. What this listens for now is the card's ⋮
      // "Trace connections": an open row menu is moved under <body>, out of
      // the list, so its click never reaches `onClick`. It is taken when it
      // belongs to this list, even if a second embed shows the same task.
      this.onDoc = function (e) {
        var b = e.target.closest && e.target.closest("[data-pkp-trace]");
        if (!self.traceButtons.has(b) || self.el.contains(b)) return;
        var id = b.getAttribute("data-pkp-trace");
        self.pin = self.pin === id ? null : id;
        self.hover = null;
        self.apply();
      };
      // Dragging a card: no highlight while it moves.
      this.onDrag = function () {
        self.hover = null;
        self.pin = null;
        self.apply();
      };

      this.el.addEventListener("pointerover", this.onOver);
      this.el.addEventListener("pointerout", this.onOut);
      this.el.addEventListener("click", this.onClick);
      this.el.addEventListener("focusin", this.onFocus);
      this.el.addEventListener("focusout", this.onBlur);
      this.el.addEventListener("dragstart", this.onDrag);
      document.addEventListener("keydown", this.onKey);
      document.addEventListener("click", this.onDoc, true);
      this.apply();
    },
    updated: function () {
      this.read();
      if (this.pin !== null && !this.card(this.pin)) this.pin = null;
      if (this.hover !== null && !this.card(this.hover)) this.hover = null;
      this.apply();
    },
    destroyed: function () {
      clearTimeout(this.enterT);
      clearTimeout(this.leaveT);
      clearTimeout(this.drawT);
      document.removeEventListener("keydown", this.onKey);
      document.removeEventListener("click", this.onDoc, true);
      window.removeEventListener("resize", this.onResize);
      if (this.marks) this.marks.remove();
    },
    read: function () {
      // Keep the actual controls while a row menu is portalled under body.
      // Each embedded list owns its own controls, even for the same task.
      this.traceButtons = this.traceButtons || new Set();
      this.traceButtons.forEach(function (button, _, buttons) {
        if (!button.isConnected) buttons.delete(button);
      });
      this.el.querySelectorAll("[data-pkp-trace]").forEach(function (button) {
        this.traceButtons.add(button);
      }, this);
      var pairs = [];
      this.arrows = this.el.querySelector("[data-pkp-arrows]");
      try { pairs = JSON.parse(this.el.dataset.links || "[]"); } catch (_) { pairs = []; }
      try { this.labels = JSON.parse(this.el.dataset.labels || "{}"); } catch (_) { this.labels = {}; }
      var up = {}, down = {};
      // The ids end up in CSS selectors: only uuids pass.
      var uuid = /^[0-9a-f-]{36}$/i;
      pairs = pairs.filter(function (p) {
        return Array.isArray(p) && uuid.test(p[0]) && uuid.test(p[1]);
      });
      this.pairs = pairs;
      pairs.forEach(function (p) {
        (up[p[1]] = up[p[1]] || []).push(p[0]);
        (down[p[0]] = down[p[0]] || []).push(p[1]);
      });
      this.up = up;
      this.down = down;
    },
    linked: function (id) { return !!(this.up[id] || this.down[id]); },
    card: function (id) {
      return this.el.querySelector('[data-pkp-card="' + (window.CSS && window.CSS.escape ? window.CSS.escape(id) : id) + '"]');
    },
    // Everything reachable from `id` one way, guarded against a cycle.
    reach: function (id, map) {
      var seen = {}, stack = (map[id] || []).slice();
      while (stack.length) {
        var x = stack.pop();
        if (seen[x] || x === id) continue;
        seen[x] = true;
        (map[x] || []).forEach(function (y) { stack.push(y); });
      }
      return seen;
    },
    setHover: function (id) {
      if (this.hover === id) return;
      this.hover = id;
      if (this.pin === null) this.apply();
    },
    apply: function () {
      var self = this;
      var labels = this.labels || {};
      var src = this.pin !== null ? this.pin : this.hover;
      var traced = this.pin !== null;

      // The list's buttons, and its cards' menu entries wherever an open
      // menu has been moved.
      this.traceButtons.forEach(function (b) {
        var on = b.getAttribute("data-pkp-trace") === self.pin;
        b.setAttribute("aria-pressed", on ? "true" : "false");
        if (labels.trace) b.title = on ? labels.stop : labels.trace;
        // The ⋮ entry names what a press does now.
        var text = b.hasAttribute("data-trace-start") && b.querySelector("span:last-child");
        if (text) text.textContent = on ? b.getAttribute("data-trace-stop") : b.getAttribute("data-trace-start");
      });
      var wasOn = this.gutterOn === true;
      this.gutterOn = src !== null;
      if (src === null) { clearTimeout(this.drawT); this.marks.textContent = ""; this.draw([]); return; }

      // Hover: direct neighbours only, nothing fades. Trace: the whole
      // chain, and what is not part of it fades a little.
      var b1 = {}, a1 = {};
      (this.up[src] || []).forEach(function (x) { b1[x] = true; });
      (this.down[src] || []).forEach(function (x) { a1[x] = true; });
      var bAll = traced ? this.reach(src, this.up) : b1;
      var aAll = traced ? this.reach(src, this.down) : a1;

      var scope = "#" + (window.CSS && window.CSS.escape ? window.CSS.escape(this.el.id) : this.el.id) + " ";
      var card = function (id) { return scope + '[data-pkp-card="' + id + '"]'; };
      var rel = function (id) { return scope + '[data-pkp-rel="' + id + '"]'; };
      var rules = [];
      var mark = function (id, colour, direct, label, textColour) {
        rules.push(card(id) + (direct
          ? "{opacity:1;background-color:color-mix(in oklab," + colour + " 6%,transparent);box-shadow:inset 3px 0 0 " + colour + "}"
          : "{opacity:1;background-image:repeating-linear-gradient(to bottom," + colour + " 0 3px,transparent 3px 6px);background-size:2px 100%;background-repeat:no-repeat;background-position:left top}"));
        rules.push(rel(id) + "{color:" + textColour + ";background-color:var(--color-base-100,#fff);padding:0 .45rem;box-shadow:0 0 0 1px " +
          (direct ? "currentColor" : "color-mix(in oklab,currentColor 45%,transparent)") + "}");
        rules.push(rel(id) + "::before{content:'';width:.4rem;height:.4rem;border-radius:50%;" +
          (direct ? "background:currentColor" : "box-shadow:inset 0 0 0 1.5px currentColor") + "}");
        rules.push(rel(id) + "::after{content:" + cssString(label) + "}");
      };

      // Everything outside what is shown fades to half, hover and trace.
      rules.push(scope + "[data-pkp-card]{opacity:.4}");
      // The cards give the gutter back to the arrows.
      rules.push(scope + ".pkp-row-card{margin-left:0;padding-left:0}");
      rules.push("@media (max-width:639.98px){" + scope.trim() + "{padding-left:2rem}}");
      rules.push(card(src) + "{opacity:1;box-shadow:inset 0 0 0 1px color-mix(in oklab,currentColor 28%,transparent)}");
      Object.keys(b1).forEach(function (id) { mark(id, LK_BEFORE, true, labels.before, LK_BEFORE); });
      Object.keys(a1).forEach(function (id) { if (!b1[id]) mark(id, LK_AFTER, true, labels.after, LK_AFTER_TEXT); });
      Object.keys(bAll).forEach(function (id) { if (!b1[id] && !a1[id] && id !== src) mark(id, LK_BEFORE, false, labels.earlier, LK_BEFORE); });
      Object.keys(aAll).forEach(function (id) { if (!b1[id] && !a1[id] && !bAll[id] && id !== src) mark(id, LK_AFTER, false, labels.later, LK_AFTER_TEXT); });
      if (traced) rules.push(scope + '[data-pkp-trace="' + src + '"]{color:' + LK_PRIMARY + ";background-color:color-mix(in oklab," + LK_PRIMARY + " 12%,transparent)}");

      this.marks.textContent = rules.join("\n");

      // Arrows run in the flow's direction, from what comes first to what
      // it frees. Hover: the hovered task's own. Trace: every connection
      // inside the chain, the ones not touching it dashed.
      var inChain = {};
      inChain[src] = true;
      Object.keys(bAll).forEach(function (id) { inChain[id] = true; });
      Object.keys(aAll).forEach(function (id) { inChain[id] = true; });
      var edges = (this.pairs || []).filter(function (p) {
        return traced ? inChain[p[0]] && inChain[p[1]] : p[0] === src || p[1] === src;
      }).map(function (p) {
        return { from: p[0], to: p[1], after: !!aAll[p[1]] && !bAll[p[1]], direct: p[0] === src || p[1] === src };
      });
      // Coming from no arrows, the cards are still sliding back: drawn once
      // they stand where the arrows meet them (the slide is .15s).
      clearTimeout(this.drawT);
      var slides = !wasOn && this.el.classList.contains("pkp-links-gutter") &&
        !(window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches);
      if (slides) {
        this.draw([]);
        this.drawT = setTimeout(function () { if (self.gutterOn) self.draw(edges); }, 170);
      } else {
        this.draw(edges);
      }
    },
    // Draws `edges` into the list's arrow layer: a curve from the left edge
    // of the earlier task, out into the gutter and back into the later
    // one, with a head. Cards out of view (folded) are skipped.
    draw: function (edges) {
      var svg = this.arrows;
      if (!svg) return;
      var NS = "http://www.w3.org/2000/svg";
      while (svg.firstChild) svg.removeChild(svg.firstChild);
      if (!edges.length) return;
      var self = this, base = this.el.getBoundingClientRect();
      var HEAD = 9;
      var mid = this.el.id.replace(/[^\w-]/g, "");
      var defs = document.createElementNS(NS, "defs");
      [["b", LK_BEFORE], ["a", LK_AFTER]].forEach(function (m) {
        var marker = document.createElementNS(NS, "marker");
        marker.setAttribute("id", mid + "-head-" + m[0]);
        marker.setAttribute("viewBox", "0 0 10 10");
        // A fixed size in the layer's own pixels (not scaled by the stroke),
        // its tip on the path's end.
        marker.setAttribute("markerUnits", "userSpaceOnUse");
        marker.setAttribute("refX", "10");
        marker.setAttribute("refY", "5");
        marker.setAttribute("markerWidth", "9");
        marker.setAttribute("markerHeight", "9");
        marker.setAttribute("orient", "auto-start-reverse");
        var head = document.createElementNS(NS, "path");
        head.setAttribute("d", "M0,0 L10,5 L0,10 z");
        head.setAttribute("fill", m[1]);
        marker.appendChild(head);
        defs.appendChild(marker);
      });
      svg.appendChild(defs);
      // An arrow leaves a task low on its edge and arrives high on the
      // next one's, so on the hovered task what comes in and what goes out
      // do not meet at one point.
      var point = function (id, leaving) {
        var c = self.card(id);
        if (!c) return null;
        var r = c.getBoundingClientRect();
        if (!r.height) return null;
        var inset = Math.min(14, r.height / 4);
        return { x: r.left - base.left, y: (leaving ? r.bottom - inset : r.top + inset) - base.top };
      };
      edges.forEach(function (e) {
        var p0 = point(e.from, true), p1 = point(e.to, false);
        if (!p0 || !p1) return;
        // Farther apart, wider out — stacked arrows do not sit on each other.
        var bow = Math.max(8, Math.min(18, 8 + Math.abs(p1.y - p0.y) / 30));
        var bx = Math.min(p0.x, p1.x) - bow - HEAD;
        var path = document.createElementNS(NS, "path");
        // The curve comes back level and ends in a straight run as long as
        // the head, so the head sits on a straight line, not on the bend.
        var runIn = p1.x - 1 - HEAD;
        path.setAttribute(
          "d",
          "M" + (p0.x - 1) + "," + p0.y + " C" + bx + "," + p0.y + " " + bx + "," + p1.y + " " +
            runIn + "," + p1.y + " L" + (p1.x - 1) + "," + p1.y
        );
        path.setAttribute("fill", "none");
        path.setAttribute("stroke", e.after ? LK_AFTER : LK_BEFORE);
        path.setAttribute("stroke-width", e.direct ? "2" : "1.5");
        path.setAttribute("stroke-linecap", "round");
        if (!e.direct) path.setAttribute("stroke-dasharray", "4 3");
        path.setAttribute("marker-end", "url(#" + mid + "-head-" + (e.after ? "a" : "b") + ")");
        svg.appendChild(path);
        var dot = document.createElementNS(NS, "circle");
        dot.setAttribute("cx", p0.x);
        dot.setAttribute("cy", p0.y);
        dot.setAttribute("r", "2.5");
        dot.setAttribute("fill", e.after ? LK_AFTER : LK_BEFORE);
        svg.appendChild(dot);
      });
    }
  };

  // ── PkpBoard: one column of the board ────────────────────────────────
  //
  // Core's SortableGrid serves sortable lists; the board needs three things
  // it does not take as options (the boss, 2026-10-29: a card dropped only
  // when let go over one particular spot):
  //   * the whole card picks up, not a small handle — its links and buttons
  //     still click (a press that does not move is a click; a drag that
  //     started on a link swallows the click after it, SortableJS's own);
  //   * on a touch screen only after a short hold, so a swipe still scrolls
  //     the board instead of grabbing whatever card is under the finger;
  //   * while a card is held, every column shows it takes drops and the one
  //     under the card lights up, with a dashed gap where it will land.
  // The column's whole body is the list (the template makes it fill the
  // column, empty or not), so anywhere in a column is a drop.
  //
  // Sends what SortableGrid sends — `{ordered_ids, moved_id, status,
  // fromStatus}` under the column's `data-board-event` — and answers the
  // page's `sortable:flash` and `pkp-board:revert` (a refused drop: the
  // card goes back to where it was picked up). SortableJS is the host's
  // vendored copy, loaded through core's loader (`PhoenixKitLibraries`, in
  // core since 2.60).
  var BOARD_STYLE_ID = "pkp-board-style";
  var BOARD_CSS = [
    ".pkp-board-card{-webkit-touch-callout:none;-webkit-user-select:none;user-select:none}",
    ".pkp-board-list{transition:background-color .12s,box-shadow .12s}",
    // Held: every column is a place to drop; the one holding the gap lights up.
    ".pkp-board-dragging .pkp-board-list{box-shadow:inset 0 0 0 2px color-mix(in oklab,currentColor 10%,transparent)}",
    ".pkp-board-dragging .pkp-board-list:has(.pkp-board-ghost){background-color:color-mix(in oklab,var(--color-primary,#4f46e5) 10%,transparent);box-shadow:inset 0 0 0 2px var(--color-primary,#4f46e5)}",
    // The gap: where the card lands, as a dashed outline of its size.
    ".pkp-board-ghost{opacity:1!important;background:transparent!important;border:2px dashed var(--color-primary,#4f46e5)!important;box-shadow:none!important}",
    ".pkp-board-ghost>*{visibility:hidden}",
    ".pkp-board-drag{cursor:grabbing!important;transform:rotate(1.5deg);box-shadow:0 10px 15px -3px rgba(0,0,0,.15)}",
    ".pkp-board-list:has(.sortable-item) .pkp-board-empty{display:none}",
    ".pkp-board-ok,.pkp-board-err{position:relative}",
    ".pkp-board-ok::after,.pkp-board-err::after{content:'';position:absolute;inset:0;pointer-events:none;border-radius:inherit;animation:pkp-board-flash 1.1s ease-out}",
    ".pkp-board-ok::after{--pkp-flash:rgba(34,197,94,.35)}",
    ".pkp-board-err::after{--pkp-flash:rgba(239,68,68,.35)}",
    "@keyframes pkp-board-flash{15%{background-color:var(--pkp-flash)}100%{background-color:transparent}}",
    "@media (prefers-reduced-motion:reduce){.pkp-board-drag{transform:none}.pkp-board-ok::after,.pkp-board-err::after{animation:none}}"
  ].join("\n");

  function loadSortable() {
    if (typeof window.Sortable === "function") return Promise.resolve();
    var libs = window.PhoenixKitLibraries;
    if (!libs || typeof libs.loadVendored !== "function") {
      return Promise.reject(new Error("SortableJS is not available"));
    }
    return libs.loadVendored("SortableJS", "sortable", {
      check: function () { return typeof window.Sortable === "function"; }
    });
  }

  var Board = {
    mounted: function () {
      var self = this;
      this.gone = false;
      if (!document.getElementById(BOARD_STYLE_ID)) {
        var style = adoptStyle(document.createElement("style"));
        style.id = BOARD_STYLE_ID;
        style.textContent = BOARD_CSS;
        document.head.appendChild(style);
      }
      // Every column hears it; one card answers, so it flashes once.
      this.handleEvent("sortable:flash", function (payload) {
        if (!payload || !payload.uuid || !self.el.isConnected) return;
        var cls = payload.status === "ok" ? "pkp-board-ok" : payload.status === "error" ? "pkp-board-err" : null;
        if (!cls) return;
        var card = self.el.querySelector('.sortable-item[data-id="' + window.CSS.escape(payload.uuid) + '"]');
        if (!card) return;
        card.classList.remove("pkp-board-ok", "pkp-board-err");
        void card.offsetWidth;
        card.classList.add(cls);
        setTimeout(function () { card.classList.remove(cls); }, 1200);
      });
      // A drop the page refused (or a dialog now asks about): the card goes
      // back where it was picked up, or into the column it stands in by now
      // (`column`: somebody moved it meanwhile). The server's columns did not
      // change, so no patch would ever move it back. The column it came from
      // remembers the move and answers; the others ignore it.
      this.handleEvent("pkp-board:revert", function (payload) {
        var last = self.lastMove;
        if (!payload || !last || last.id !== payload.uuid) return;
        self.lastMove = null;
        var from = last.from;
        var item = last.item;
        if (!from || !from.isConnected || !item) return;
        if (payload.column && payload.column !== from.dataset.boardStatus) {
          var page = from.parentElement && from.parentElement.parentElement;
          var now = page && Array.prototype.find.call(
            page.querySelectorAll("[data-board-status]"),
            function (n) { return n.dataset.boardStatus === payload.column; }
          );
          if (now) {
            // Where the page has put it there already, it has its place.
            if (item.parentNode !== now) now.appendChild(item);
            return;
          }
        }
        var siblings = Array.prototype.filter.call(
          from.querySelectorAll(".sortable-item"),
          function (n) { return n !== item && n.parentNode === from; }
        );
        var ref = siblings[last.index] || null;
        if (ref) from.insertBefore(item, ref);
        else from.appendChild(item);
      });
      loadSortable().then(function () {
        if (!self.gone) self.init();
      }, function () {
        // Reported by core's loader; the step buttons still move cards.
      });
    },

    init: function () {
      var self = this;
      var el = this.el;
      var board = function () { return el.parentElement && el.parentElement.parentElement; };
      this.sortable = window.Sortable.create(el, {
        group: el.dataset.boardGroup,
        draggable: ".sortable-item",
        // Form controls never start a drag; links and buttons may (a press
        // that does not move is still their click), and nothing filtered is
        // prevented, so no click is lost to the filter.
        filter: "input, textarea, select, .sortable-ignore",
        preventOnFilter: false,
        forceFallback: true,
        fallbackOnBody: true,
        fallbackTolerance: 4,
        delay: 180,
        delayOnTouchOnly: true,
        touchStartThreshold: 6,
        animation: 150,
        emptyInsertThreshold: 24,
        ghostClass: "pkp-board-ghost",
        chosenClass: "pkp-board-chosen",
        dragClass: "pkp-board-drag",
        onStart: function () {
          var b = board();
          if (b) b.classList.add("pkp-board-dragging");
        },
        onEnd: function (evt) {
          var b = board();
          if (b) b.classList.remove("pkp-board-dragging");
          if (evt.from === evt.to && evt.oldIndex === evt.newIndex) return;
          // Kept by the column the card left, for `pkp-board:revert`.
          self.lastMove = {
            id: evt.item.dataset.id,
            item: evt.item,
            from: evt.from,
            index: evt.oldDraggableIndex
          };
          try {
            var to = evt.to;
            var ids = Array.prototype.map.call(
              to.querySelectorAll(".sortable-item[data-id]"),
              function (n) { return n.dataset.id; }
            );
            self.pushEvent(to.dataset.boardEvent || el.dataset.boardEvent, {
              ordered_ids: ids,
              moved_id: evt.item.dataset.id,
              status: to.dataset.boardStatus,
              fromStatus: evt.from.dataset.boardStatus
            });
          } catch (err) {
            console.error("PkpBoard.onEnd failed:", err);
          }
        }
      });
    },

    destroyed: function () {
      this.gone = true;
      if (this.sortable) {
        this.sortable.destroy();
        this.sortable = null;
      }
    }
  };

  // PkpTabScroll: tabs never jump (the panel, 2026-10-31). Under every tab
  // strip there is ONE scroll area holding only the open tab, and the strip
  // sits outside it. This takes that area back to its top when the open tab
  // changes — never on any other update, so a patch while someone reads
  // halfway down a tab leaves them there.
  //   * on a form's strip (`FormParts.form_tabs/1`, `data-active` the open
  //     pane) the area is the open pane, found through its tab;
  //   * with `data-pkp-fill` (the project page's views) the area is the
  //     element itself, sized from where it starts to the window's bottom,
  //     so the page around it has nothing to scroll and the strip above it
  //     stays where it is. Too far down the page to be worth it (an embed
  //     under a host's own content): left at its own height. On a phone
  //     too: there the whole page scrolls (`PkpTabStay`).
  var FILL_MIN_PX = 320;
  var FILL_GAP_PX = 16;
  var PHONE_PX = 640;

  function onPhone() { return window.innerWidth < PHONE_PX; }

  var TabScroll = {
    mounted: function () {
      var self = this;
      this.tab = this.el.dataset.active;
      if (this.el.hasAttribute("data-pkp-fill")) {
        this.onResize = function () { self.fill(); };
        window.addEventListener("resize", this.onResize);
        this.fill();
      }
    },
    // A patch takes off the height set here, and measuring without it lays
    // the area out with nothing to scroll: the place is kept across.
    beforeUpdate: function () {
      if (this.onResize) this.kept = this.el.scrollTop;
    },
    updated: function () {
      var tab = this.el.dataset.active;
      var same = tab === this.tab;
      if (!same) {
        this.tab = tab;
        var area = this.area();
        if (area) area.scrollTop = 0;
      }
      if (this.onResize) {
        this.fill();
        if (same) this.el.scrollTop = this.kept || 0;
      }
    },
    destroyed: function () {
      if (this.onResize) window.removeEventListener("resize", this.onResize);
    },
    area: function () {
      if (this.el.hasAttribute("data-pkp-fill")) return this.el;
      var tab = this.el.querySelector('[role="tab"][aria-selected="true"]');
      var id = tab && tab.getAttribute("aria-controls");
      var pane = id ? document.getElementById(id) : null;
      // A form whose tabs sit outside it scrolls the area holding the panes.
      return (pane && pane.closest("[data-pkp-scroll]")) || pane;
    },
    fill: function () {
      // A tab that is not open has no place to measure from (the project
      // page's other tabs carry this hook too): sized when it shows.
      if (this.el.offsetParent === null) return;
      if (onPhone()) { this.el.style.height = ""; return; }
      var top = this.el.getBoundingClientRect().top + window.scrollY;
      var height = window.innerHeight - top - FILL_GAP_PX;
      this.el.style.height = height < FILL_MIN_PX ? "" : height + "px";
    }
  };

  // PkpTabStay: on a phone the whole page scrolls, so a tab shorter than the
  // one before it would let the browser pull the page down, and the strip
  // would jump away from the finger that pressed it. The page's root keeps
  // the height it needs for the strip to stay, until the next tab
  // (`data-tab`, the open one).
  var TabStay = {
    mounted: function () {
      this.tab = this.el.dataset.tab;
      this.hold = 0;
      var self = this;
      // Turned to a wide screen, nothing patches the page to take it off.
      this.onResize = function () {
        if (onPhone() || !self.hold) return;
        self.hold = 0;
        self.el.style.minHeight = "";
      };
      window.addEventListener("resize", this.onResize);
    },
    destroyed: function () { window.removeEventListener("resize", this.onResize); },
    beforeUpdate: function () { this.top = this.el.getBoundingClientRect().top; },
    updated: function () {
      var same = this.el.dataset.tab === this.tab;
      this.tab = this.el.dataset.tab;
      if (!onPhone() || (same && !this.hold)) { this.hold = 0; return; }

      var now = this.el.getBoundingClientRect();
      var moved = now.top - this.top;
      if (!same) this.hold = moved > 0 ? now.height + moved : 0;
      if (!this.hold) return;
      this.el.style.minHeight = this.hold + "px";
      if (moved > 0) window.scrollBy(0, moved);
      this.reach();
    },
    // The document ended above the window's bottom, or something below the
    // root shrank: the page could not scroll that far. Given a window more it
    // can; what it did not need of that is taken off again. Inside a frame that
    // scrolls by itself the window moves nothing, and nothing is added.
    reach: function () {
      var left = this.el.getBoundingClientRect().top - this.top;
      if (left < 1) return;
      this.el.style.minHeight = this.hold + left + window.innerHeight + "px";
      window.scrollBy(0, left);
      if (this.el.getBoundingClientRect().top - this.top >= left) {
        this.el.style.minHeight = this.hold + "px";
        return;
      }
      var over = document.documentElement.scrollHeight - window.innerHeight - window.scrollY;
      this.hold = Math.ceil(this.hold + left + window.innerHeight - over);
      this.el.style.minHeight = this.hold + "px";
    }
  };

  // PkpDrawerUrl: the task open in a drawer is in the page's address
  // (`?task=ACME-12`, `PopupHostLive`), so a reload or a shared link opens
  // it again and Back closes it instead of leaving the page. Rendered only
  // when the host named the parameter (`data-param`, PopupHostLive's
  // `"url_param"`); only that parameter is ever touched, the host's path
  // and its own parameters stay as they are.
  //
  // Opening pushes ONE history entry (marked `pkpTask`); another task
  // replaces it; closing goes back over it — or, when the page was loaded
  // with the parameter (nothing was pushed), drops it in place. A Back or
  // Forward that changes only `task` is this hook's, not a navigation:
  // its listener runs in the capture phase and keeps LiveView's own
  // popstate handler from treating it as one (which would remount the
  // page), then tells the server what the address now names.
  var TASK_PARAM = "task";

  function taskOf(loc, name) {
    try { return new URLSearchParams(loc.search).get(name || TASK_PARAM) || ""; } catch (_e) { return ""; }
  }

  function withTask(loc, ref, name) {
    var params = new URLSearchParams(loc.search);
    if (ref) params.set(name || TASK_PARAM, ref); else params.delete(name || TASK_PARAM);
    var search = params.toString();
    return loc.pathname + (search ? "?" + search : "") + loc.hash;
  }

  function withoutTask(loc, name) {
    return withTask({ pathname: loc.pathname, search: loc.search, hash: "" }, "", name);
  }

  var DrawerUrl = {
    mounted: function () {
      var self = this;
      this.param = this.el.dataset.param || TASK_PARAM;
      var wanted = taskOf(window.location, this.param);
      this.ref = this.el.dataset.task || "";
      this.base = withoutTask(window.location, this.param);

      this.onPop = function (e) {
        // Another page, or another of the host's own parameters: not ours.
        if (withoutTask(window.location, self.param) !== self.base) return;
        e.stopImmediatePropagation();
        var now = taskOf(window.location, self.param);
        if (now !== self.ref) {
          self.ref = now;
          self.pushEvent("pkp_url_task", { task: now });
        }
      };
      window.addEventListener("popstate", this.onPop, true);

      // Back over unsaved changes: the host asks first and hands the task
      // back, so the address names it again while the question is up (and
      // after "Stay"). "Discard" then closes it like any Back.
      this.handleEvent("pkp_url_restore", function (payload) {
        var task = payload && payload.task;
        if (!task) return;
        self.ref = task;
        try {
          window.history.pushState({ pkpTask: task, back: window.history.state }, "", withTask(window.location, task, self.param));
        } catch (_e) {}
      });

      if (wanted && wanted !== this.ref) {
        // A reload or a link: the address already says it, so nothing is
        // pushed when the frame opens.
        this.ref = wanted;
        this.pushEvent("pkp_url_task", { task: wanted });
      } else if (this.ref && !wanted) {
        this.replace(this.ref);
      }
    },
    updated: function () {
      var ref = this.el.dataset.task || "";
      if (ref === this.ref) return;
      var was = this.ref;
      this.ref = ref;
      this.base = withoutTask(window.location, this.param);
      var state = window.history.state;

      try {
        if (ref && !was) {
          window.history.pushState({ pkpTask: ref, back: state }, "", withTask(window.location, ref, this.param));
        } else if (ref) {
          this.replace(ref);
        } else if (state && state.pkpTask) {
          window.history.back();
        } else {
          this.replace("");
        }
      } catch (_e) {
        // A refused URL: leave the address bar alone.
      }
    },
    destroyed: function () {
      window.removeEventListener("popstate", this.onPop, true);
    },
    replace: function (ref) {
      try {
        window.history.replaceState(window.history.state, "", withTask(window.location, ref, this.param));
      } catch (_e) {}
    }
  };

  // PkpUrlMirror: core's PkUrlMirror (the address bar follows the project
  // page's tab, `data-url`, replaced never pushed) keeping the `task`
  // parameter the page's drawer writes (`PkpDrawerUrl`) — core's would
  // drop it on the page's next update.
  var UrlMirror = {
    mounted: function () { this.sync(); },
    updated: function () { this.sync(); },
    sync: function () {
      var url = this.el.dataset.url;
      if (typeof url !== "string" || url.charAt(0) !== "/") return;
      if (url.charAt(1) === "/" || url.charAt(1) === "\\") return;
      if (/[\u0000-\u001f\u007f#?]/.test(url)) return;
      var task = taskOf(window.location);
      var target = task ? url + "?" + TASK_PARAM + "=" + encodeURIComponent(task) : url;
      if (target === window.location.pathname + window.location.search) return;
      try {
        window.history.replaceState(window.history.state, "", target + window.location.hash);
      } catch (_e) {}
    }
  };

  // PkpCalendarWorkday: a calendar's Week and Day grids open at the start
  // of the work day (`data-start`, "08:00:00"), not at midnight (the
  // walk-through, 2026-10-31). Each time a time grid appears or shows other
  // days, the scroll box holding it — the nearest one inside this element,
  // never the page — is moved so that slot is at its top; scrolling within
  // the same days is left alone. A MutationObserver, because the calendar
  // is a LiveComponent: its own patches (prev / next) never reach this
  // element's `updated`.
  var CalendarWorkday = {
    mounted: function () {
      var self = this;
      this.key = null;
      this.queued = false;
      this.observer = new MutationObserver(function () { self.queue(); });
      this.observer.observe(this.el, { childList: true, subtree: true });
      this.apply();
    },
    updated: function () { this.queue(); },
    destroyed: function () {
      if (this.observer) this.observer.disconnect();
    },
    queue: function () {
      var self = this;
      if (this.queued) return;
      this.queued = true;
      window.requestAnimationFrame(function () {
        self.queued = false;
        self.apply();
      });
    },
    apply: function () {
      var cols = this.el.querySelectorAll(".cal-day-column[data-date]");
      if (!cols.length) { this.key = null; return; }
      var key = Array.prototype.map.call(cols, function (c) { return c.getAttribute("data-date"); }).join(",");
      if (key === this.key) return;
      var start = this.el.dataset.start || "08:00:00";
      var slot = cols[0].querySelector('[data-slot="' + start + '"]');
      if (!slot) return;
      var box = scrollBoxWithin(slot, this.el);
      if (!box) return;
      this.key = key;
      box.scrollTop += slot.getBoundingClientRect().top - box.getBoundingClientRect().top;
    }
  };

  function scrollBoxWithin(node, stop) {
    for (var el = node.parentElement; el && el !== stop; el = el.parentElement) {
      if (el.scrollHeight > el.clientHeight + 1) {
        var y = window.getComputedStyle(el).overflowY;
        if (y === "auto" || y === "scroll") return el;
      }
    }
    return null;
  }

  // A side menu inside a row's ⋮ menu ("Change status ›", the boss,
  // 2026-10-31): it opens on hover, and a press on its entry (touch, a
  // keyboard's Enter) toggles it. The row menu closes on ANY click inside
  // it, so this press is taken in the capture phase, before that listener
  // and before LiveView, and goes no further. Its items are ordinary
  // menu items: their click closes the menu and runs as usual.
  if (!window.__pkpSubmenu) {
    window.__pkpSubmenu = true;
    // The row menu is a popover, which the browser clips (`overflow:auto`):
    // a menu holding a side list lets it out. On a phone there is no room
    // beside it: the list is drawn in the menu, which scrolls when it is
    // higher than the screen.
    var subStyle = adoptStyle(document.createElement("style"));
    subStyle.textContent = "[data-row-menu-content]:has([data-pkp-submenu]){overflow:visible}" +
      "@media (width < 40rem){[data-row-menu-content]:has([data-pkp-submenu])" +
      "{overflow:hidden auto;overscroll-behavior:contain;max-height:calc(100dvh - 1rem)}}";
    document.head.appendChild(subStyle);
    // Core places the menu as it opens. Grown by the list, it is moved up as
    // far as it must to stay on the screen, then scrolled to the list.
    var fitSubmenu = function (item, menu) {
      if (!window.matchMedia("(width < 40rem)").matches) return;
      var room = window.innerHeight - 8;
      var box = menu.getBoundingClientRect();
      if (box.bottom > room) {
        menu.style.top = parseFloat(menu.style.top) + Math.max(8, room - box.height) - box.top + "px";
        box = menu.getBoundingClientRect();
      }
      var part = item.getBoundingClientRect();
      if (part.bottom > box.bottom) menu.scrollTop += Math.min(part.bottom - box.bottom, part.top - box.top);
    };
    // An update of the row while its menu is open puts fresh items into the
    // menu (core's RowMenu), the list shut among them, and the focus falls to
    // the page: the open one is opened again, the focus back on its item.
    var subWatch = null, subWatched = null, subFocus = null;
    // Whether a press went into the open list (its focus alone opens it too).
    var subEntered = false;
    var openSubmenu = function (item, open) {
      if (open && item.hasAttribute("data-open") && subWatched === item) return;
      if (subWatch && (open || subWatched === item)) {
        subWatch.disconnect();
        subWatch = subWatched = null;
      }
      if (!open) subEntered = false;
      item.toggleAttribute("data-open", open);
      item.querySelector("[data-pkp-submenu-toggle]").setAttribute("aria-expanded", open ? "true" : "false");
      var menu = open && item.closest("[data-row-menu-content]");
      if (!menu) return;
      var at = Array.prototype.indexOf.call(menu.querySelectorAll("[data-pkp-submenu]"), item);
      subWatch = new MutationObserver(function () {
        if (menu.contains(item)) return;
        var fresh = menu.querySelectorAll("[data-pkp-submenu]")[at];
        if (!fresh) return;
        openSubmenu(fresh, true);
        var last = document.activeElement === document.body && subFocus && document.getElementById(subFocus);
        if (last) last.focus({ preventScroll: true });
      });
      subWatch.observe(menu, { childList: true });
      subWatched = item;
      fitSubmenu(item, menu);
    };
    // The keyboard's focus opens it, and it stays open while the focus is in
    // it. By CSS alone (`:focus-visible`) it closed between two items, as the
    // focus left the one, and the other could not take it: the arrow keys
    // fell out of the menu.
    document.addEventListener("focusin", function (e) {
      var item = e.target.closest && e.target.closest("[data-pkp-submenu]");
      Array.prototype.forEach.call(document.querySelectorAll("[data-pkp-submenu][data-open]"), function (other) {
        if (other !== item) openSubmenu(other, false);
      });
      subFocus = item ? e.target.id : null;
      if (item && e.target.matches(":focus-visible")) openSubmenu(item, true);
    });
    document.addEventListener("click", function (e) {
      var toggle = e.target && e.target.closest && e.target.closest("[data-pkp-submenu-toggle]");
      if (!toggle) return;
      e.stopPropagation();
      e.preventDefault();
      var item = toggle.closest("[data-pkp-submenu]");
      if (!item) return;
      // From the keyboard or a screen reader (no `detail`) the first press goes
      // into the list, open already by the focus; the next one closes it.
      var open = !item.hasAttribute("data-open") || (e.detail === 0 && !subEntered);
      openSubmenu(item, open);
      if (open) {
        subEntered = true;
        var first = item.querySelector("[data-pkp-submenu-list] [role='menuitem']");
        if (first) first.focus({ preventScroll: true });
      }
    }, true);
  }

  // A description editor's image button: the server answers its insert
  // request with the id of the upload's hidden file input, opened here
  // (`DescriptionImages.pick/1`).
  if (!window.__pkpPickFile) {
    window.__pkpPickFile = true;
    window.addEventListener("phx:pkp:pick-file", function (e) {
      var input = e.detail && e.detail.id && document.getElementById(e.detail.id);
      if (input) input.click();
    });
  }

  /*
   * PkpQuickTop: the quick-add line at the top of a task list (the boss,
   * 2026-11-18). At rest only its "+ Add a task" button shows; a click
   * opens the field. Enter sends the title (`outline_quick_add`), empties
   * the field and keeps the cursor in it for the next one; the reply's
   * count and last title fill the note under it, since the new task lands
   * where the list's order puts it, often out of sight. A pasted list adds
   * a task per line. Escape, or leaving an empty field, folds it back.
   */
  var QuickTop = {
    mounted: function () {
      var self = this;
      var root = this.el;
      var open = root.querySelector("[data-quick-open]");
      var field = root.querySelector("[data-quick-field]");
      var input = root.querySelector("input");
      var note = root.querySelector("[data-quick-note]");
      this.total = 0;

      function show(on) {
        open.classList.toggle("hidden", on);
        field.classList.toggle("hidden", !on);
        if (on) { input.focus(); } else { input.value = ""; note.textContent = ""; self.total = 0; }
      }

      function send(payload) {
        self.pushEvent("outline_quick_add", payload, function (reply) {
          if (!reply || !reply.added) return;
          self.total += reply.added;
          // Count first, then the title by split/join: a title holding
          // "%{count}" or "$&" stays as typed (codex, 2026-11-19).
          note.textContent = (root.dataset.added || "Added: %{title} · %{count} added")
            .split("%{count}").join(String(self.total))
            .split("%{title}").join(reply.last || "");
        });
      }

      open.addEventListener("click", function () { show(true); });
      input.addEventListener("keydown", function (e) {
        if (e.key === "Enter" && !e.isComposing) {
          e.preventDefault();
          var text = input.value.replace(/\s+/g, " ").trim();
          if (text === "") return;
          input.value = "";
          send({ text: text });
        } else if (e.key === "Escape") {
          e.preventDefault();
          show(false);
        }
      });
      input.addEventListener("paste", function (e) {
        var plain = (e.clipboardData && e.clipboardData.getData("text/plain")) || "";
        if (plain.indexOf("\n") === -1) return;
        e.preventDefault();
        var lines = parsePasted(plain).map(function (r) { return r.text; });
        if (lines.length) send({ lines: lines });
      });
      input.addEventListener("blur", function () {
        if (input.value.trim() === "") setTimeout(function () {
          if (document.activeElement !== input) show(false);
        }, 150);
      });
    }
  };

  /*
   * PkpPop: a card's menu as a native popover (`popover="auto"`): the top
   * layer, so no neighbouring card can paint over it (a faded card makes a
   * stacking context that a z-index cannot leave), and the browser closes
   * one when another opens, on Esc and on a click outside. This hook only
   * places the panel under its trigger, above it when there is no room
   * below, inside the viewport, and keeps it there while the page scrolls.
   * A menu item, or anything marked `data-pop-close`, closes it once
   * clicked and not off (a form marked so: once submitted). Browsers without the
   * Popover API get a plain toggle.
   */
  var Pop = {
    mounted: function () {
      var self = this;
      this.trigger = this.el.querySelector("[data-pop-trigger]");
      this.panel = this.el.querySelector("[data-pop-panel]");
      this.place = function () { self.position(); };
      var panel = this.panel;
      if (!panel || !this.trigger) return;

      if (typeof panel.showPopover !== "function") {
        panel.removeAttribute("popover");
        panel.style.display = "none";
        panel.style.position = "fixed";
        panel.style.zIndex = "9999";
        this.trigger.removeAttribute("popovertarget");
        this.trigger.addEventListener("click", function () {
          var open = panel.style.display === "none";
          panel.style.display = open ? "block" : "none";
          if (open) self.position();
        });
      } else {
        panel.addEventListener("toggle", function (e) {
          if (e.newState === "open") {
            self.position();
            window.addEventListener("scroll", self.place, true);
            window.addEventListener("resize", self.place);
          } else {
            window.removeEventListener("scroll", self.place, true);
            window.removeEventListener("resize", self.place);
          }
        });
      }

      panel.addEventListener("click", function (e) {
        var hit = e.target.closest("[role='menuitem'], [data-pop-close]");
        var off = hit && (hit.disabled || hit.getAttribute("aria-disabled") === "true");
        if (hit && hit.tagName !== "FORM" && !off) setTimeout(function () { self.close(); }, 0);
      });
      panel.addEventListener("submit", function (e) {
        if (e.target.closest("[data-pop-close]")) setTimeout(function () { self.close(); }, 0);
      });
    },
    updated: function () { if (this.isOpen()) this.position(); },
    destroyed: function () {
      window.removeEventListener("scroll", this.place, true);
      window.removeEventListener("resize", this.place);
    },
    isOpen: function () {
      var p = this.panel;
      if (!p) return false;
      try { return p.matches(":popover-open"); } catch (_e) { return p.style.display === "block"; }
    },
    close: function () {
      var p = this.panel;
      if (!p) return;
      if (typeof p.hidePopover === "function") { try { p.hidePopover(); } catch (_e) {} }
      else p.style.display = "none";
    },
    position: function () {
      var p = this.panel, t = this.trigger;
      if (!p || !t) return;
      var r = t.getBoundingClientRect();
      var gap = 4, margin = 8;
      var w = p.offsetWidth, h = p.offsetHeight;
      var vw = document.documentElement.clientWidth, vh = window.innerHeight;
      var top = r.bottom + gap;
      if (top + h > vh - margin && r.top - gap - h >= margin) top = r.top - gap - h;
      var left = Math.min(Math.max(r.left, margin), Math.max(margin, vw - w - margin));
      p.style.position = "fixed";
      p.style.top = Math.round(top) + "px";
      p.style.left = Math.round(left) + "px";
      p.style.right = "auto";
      p.style.bottom = "auto";
      p.style.margin = "0";
    }
  };

  /**
   * PkpWide: on the project page's side panel. The panel is CSS-hidden
   * below 2xl (96rem); this says which side of that line the screen is on,
   * at mount and on every crossing, so the server builds the panel's view
   * (a comment thread, a history, a Gantt) only where it is seen (the
   * boss's review of #63). `data-event` names the event.
   */
  var Wide = {
    mounted: function () {
      var self = this;
      this.mq = window.matchMedia ? window.matchMedia("(min-width: 96rem)") : null;
      this.send = function () {
        self.pushEvent(self.el.dataset.event || "side_panel_wide", { wide: !!(self.mq && self.mq.matches) });
      };
      if (this.mq) {
        if (this.mq.addEventListener) this.mq.addEventListener("change", this.send);
        else if (this.mq.addListener) this.mq.addListener(this.send);
      }
      this.send();
    },
    reconnected: function () { this.send(); },
    destroyed: function () {
      if (!this.mq) return;
      if (this.mq.removeEventListener) this.mq.removeEventListener("change", this.send);
      else if (this.mq.removeListener) this.mq.removeListener(this.send);
    }
  };

  // ---------------------------------------------------------------------
  // Leaf's floating parts inside a task popup. Leaf (the rich editor) puts
  // its `@`/`#` suggestion list, its image menu, its image-address box and
  // their backdrops on <body>. A task popup is a <dialog> opened with
  // showModal(): it sits in the browser's top layer, above everything on
  // <body> whatever its z-index, and makes the rest of the page inert — so
  // the list showed UNDER the popup and took no click (Max, 2026-11-24).
  // Core's own mention menu moves into the open dialog for the same reason.
  //
  // Here: a Leaf part that appears on <body> while the editor being used
  // sits in an open dialog is moved into that dialog. These parts are
  // `position: fixed` in viewport coordinates, and the dialog is not a
  // containing block (unlike its scaled .modal-box), so they stay where
  // Leaf puts them. LiveView keeps a node marked `data-phx-teleported` (its
  // own portals use it) through a patch of the dialog and sends its events
  // to the view it names, so the moved node carries the id of the view
  // that holds the editor. Leaf's own removals still remove it.
  // The selection toolbar is left alone: it is positioned in document
  // coordinates, which inside a dialog would be off by the page's scroll.
  // ---------------------------------------------------------------------
  // Parts made while their editor is in use. The image menu is not here:
  // Leaf puts it on <body> when an editor MOUNTS, so the editor in use is
  // not necessarily its own; it is adopted when its button is clicked.
  var LEAF_FLOATING =
    ".leaf-suggest-popup, .leaf-suggest-sr, .leaf-image-url-backdrop, " +
    ".leaf-image-url-dialog, .leaf-grip-tooltip";

  function leafHost(node) {
    // The suggestion list names its editor; everything else follows the
    // editor being used (focus stays in it: Leaf's menus keep it there).
    var editorId = node.dataset && node.dataset.leafSuggestPopup;
    var from = (editorId && document.getElementById(editorId)) || document.activeElement;
    var dialog = from && from.closest ? from.closest("dialog[open]") : null;
    if (!dialog) return null;
    // The editor's own view, inside the dialog (a task popup's frame) or
    // around it (a page's own dialog): LiveView keeps a node that names a
    // view through a patch, and sends its events there.
    var view = from.closest("[data-phx-session]");
    return { dialog: dialog, viewId: view ? view.id : null };
  }

  // Leaf focuses its image-address box in the same turn it appends it to
  // <body>; outside the open modal that focus is ignored (inert), so typing,
  // Enter and Esc went to the description (grok, ran in Chromium). Moving a
  // node also drops any focus inside it. After the move, a part that holds a
  // text field gets it focused; the suggestion list holds none, so focus
  // stays in the editor as before.
  var LEAF_FIELD = "input:not([type=hidden]):not([disabled]), textarea:not([disabled])";

  function adoptLeafNode(node, host) {
    if (!host || node.parentNode === host.dialog) return;
    if (host.viewId) node.setAttribute("data-phx-teleported", host.viewId);
    host.dialog.appendChild(node);

    var field = node.matches && node.matches(LEAF_FIELD) ? node : node.querySelector && node.querySelector(LEAF_FIELD);
    if (field && typeof field.focus === "function") field.focus();
  }

  window.PhoenixKitProjectsInternals = window.PhoenixKitProjectsInternals || {};
  window.PhoenixKitProjectsInternals.adoptLeafNode = adoptLeafNode;

  function moveLeafFloats(nodes) {
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      if (node.nodeType !== 1 || node.parentNode !== document.body) continue;
      if (!node.matches(LEAF_FLOATING)) continue;
      adoptLeafNode(node, leafHost(node));
    }
  }

  if (!window.__pkpLeafLayer && typeof MutationObserver === "function") {
    window.__pkpLeafLayer = true;

    var startLeafLayer = function () {
      new MutationObserver(function (records) {
        for (var i = 0; i < records.length; i++) moveLeafFloats(records[i].addedNodes);
      }).observe(document.body, { childList: true });

      // The image menu is moved to <body> when its editor MOUNTS, before
      // anyone uses it; it is adopted when its button is clicked inside a
      // dialog (after Leaf's own handler has shown it).
      document.addEventListener("click", function (e) {
        var trigger = e.target.closest && e.target.closest("[data-image-dropdown-trigger]");
        var dialog = trigger && trigger.closest("dialog[open]");
        if (!dialog) return;
        var view = trigger.closest("[data-phx-session]");
        var host = { dialog: dialog, viewId: view ? view.id : null };
        var open = document.body.querySelectorAll(
          ":scope > [data-image-dropdown-menu]:not(.hidden), :scope > .leaf-image-url-backdrop"
        );
        for (var i = 0; i < open.length; i++) adoptLeafNode(open[i], host);
      });
    };

    if (document.body) startLeafLayer();
    else document.addEventListener("DOMContentLoaded", startLeafLayer);
  }

  // PkpFrameClose (Max, 2026-11-25: the popup's ✕ "looks too low compared
  // to the content on the same row"). The ✕ is the popup host's, absolutely
  // placed over a frame whose header is the frame's own (a form's title, a
  // task's ref and name), so a fixed `top` only suits one of them. It is
  // centred on the frame's header row (`[data-pkp-frame-head]`) instead,
  // again whenever the frame's content or size changes; with no header row
  // (or before the frame's LiveView has joined) the CSS position stands.
  var FrameClose = {
    mounted: function () {
      var self = this;
      this.box = this.el.closest(".modal-box") || this.el.parentElement;
      this.queued = false;
      this.schedule = function () {
        if (self.queued) return;
        self.queued = true;
        requestAnimationFrame(function () {
          self.queued = false;
          self.align();
        });
      };
      if (typeof MutationObserver === "function" && this.box) {
        this.mo = new MutationObserver(this.schedule);
        this.mo.observe(this.box, { childList: true, subtree: true });
      }
      if (typeof ResizeObserver === "function" && this.box) {
        this.ro = new ResizeObserver(this.schedule);
        this.ro.observe(this.box);
      }
      this.align();
    },
    updated: function () {
      this.align();
    },
    destroyed: function () {
      if (this.mo) this.mo.disconnect();
      if (this.ro) this.ro.disconnect();
    },
    align: function () {
      var box = this.box;
      var head = box && box.querySelector("[data-pkp-frame-head]");
      if (!head || head.getClientRects().length === 0) {
        this.el.style.top = "";
        return;
      }
      var b = box.getBoundingClientRect();
      var h = head.getBoundingClientRect();
      var top = h.top - b.top + box.scrollTop + (h.height - this.el.offsetHeight) / 2;
      this.el.style.top = Math.max(4, Math.round(top)) + "px";
    }
  };

  // PkpZone (Max, 2026-11-25): times in each person's own zone. Sent on
  // mount and again on a rejoin (a new server process, which has forgotten
  // it; the element survives, so only `reconnected` runs); the server keeps
  // a profile's zone over it.
  var Zone = {
    mounted: function () { this.send(); },
    reconnected: function () { this.send(); },
    send: function () {
      var zone = null;
      try {
        zone = Intl.DateTimeFormat().resolvedOptions().timeZone;
      } catch (_e) {
        zone = null;
      }
      if (zone) this.pushEvent("pkp_zone", { zone: zone });
    }
  };

  // PkpKeepStack (Max, 2026-11-25: "my internet flickered and the popup
  // closed and when I opened it again some of the fields were reset"). The
  // host's stack lives in its process; a rejoin rebuilds it from the
  // session alone, so a form opened from a button was gone. This element
  // carries the open frames (what opened each, `data-frames`); on a
  // disconnect it keeps them and the values typed in each frame's form, and
  // on the rejoin, if the host came back with nothing open, it hands them
  // back (`pkp_restore_stack` — the server checks each like any opening)
  // and types the values back in once the forms are there. Hidden inputs
  // are not replayed: they are the forms' own bookkeeping, and the rich
  // editors' text is theirs to keep.
  // What the server rendered for each Leaf sync input, noted the moment the
  // input enters the page. The input is type="hidden", whose value
  // ATTRIBUTE follows every .value Leaf writes while the person types, so
  // the attribute cannot say what the server had (grok, 2026-11-25: the
  // restore never fired in visual mode). A WeakMap keyed by the element:
  // LiveView keeps the element across patches and would strip a data
  // attribute it did not render.
  var serverValues = typeof WeakMap === "function" ? new WeakMap() : null;

  // An editor's latest sync input. In a form that renders none (the comment
  // box) Leaf adds its own, and the server's next answer takes it out: its
  // value is still what was typed, and one added after it starts with typed
  // text, so it takes over what the first one had from the server.
  var fields = typeof WeakMap === "function" ? new WeakMap() : null;

  // `parent`: what it was added to, for one already taken out again.
  // `handedOn`: LiveView has given the input to another editor, id and value
  // (a language tab opened): what it had from the server is that one's now.
  function noteServer(sync, parent, handedOn) {
    if (!serverValues || !sync || (serverValues.has(sync) && !handedOn)) return;
    var form = sync.closest && (sync.closest("form") || (parent && parent.closest && parent.closest("form")));
    var ed = form && form.querySelector('[data-editor-id="' + sync.dataset.leafSyncInput + '"]');
    var before = !handedOn && ed && fields.get(ed);
    serverValues.set(sync, before ? serverOf(before) : sync.getAttribute("value") || "");
    if (ed) fields.set(ed, sync);
  }

  function syncOf(dialog, id) {
    var ed = dialog.querySelector('[data-editor-id="' + id + '"]');
    return dialog.querySelector('input[type="hidden"][data-leaf-sync-input="' + id + '"]') || (ed && fields && fields.get(ed)) || null;
  }

  function serverOf(sync) {
    return serverValues && serverValues.has(sync) ? serverValues.get(sync) : sync.getAttribute("value") || "";
  }

  function noteSyncInputs(root, parent) {
    if (!root || root.nodeType !== 1) return;
    if (root.matches && root.matches("input[data-leaf-sync-input]")) noteServer(root, parent);
    if (root.querySelectorAll) Array.prototype.forEach.call(root.querySelectorAll("input[data-leaf-sync-input]"), function (sync) { noteServer(sync, parent); });
  }

  var watchingSync = false;
  function watchSyncInputs() {
    if (watchingSync || typeof MutationObserver !== "function" || !document.body) return;
    watchingSync = true;
    noteSyncInputs(document.body);
    new MutationObserver(function (records) {
      records.forEach(function (r) {
        if (r.attributeName === "data-leaf-sync-input") noteServer(r.target, null, true);
        if (r.attributeName === "data-pkp-entry") forget(r.target);
        Array.prototype.forEach.call(r.addedNodes || [], function (node) { noteSyncInputs(node, r.target); });
      });
    }).observe(document.body, {
      childList: true, subtree: true, attributes: true, attributeFilter: ["data-leaf-sync-input", "data-pkp-entry"]
    });
  }

  // The fields the person has changed, by their form: only these may go back
  // over a newer record, and a form without one keeps nothing. The events this
  // script sends itself (`applyKept`) are not theirs.
  var touched = typeof WeakMap === "function" ? new WeakMap() : null;
  var replaying = false;

  // The language tab an element stands on (`FormParts.words_block/1`), and the
  // one open in a window. Only the open tab's fields are in the form.
  function langOf(el) {
    var words = el && typeof el.closest === "function" ? el.closest("[data-pkp-lang]") : null;
    return words ? words.getAttribute("data-pkp-lang") : null;
  }

  function shownLang(dialog) {
    var words = dialog.querySelector("[data-pkp-lang]");
    return (words && typeof words.getAttribute === "function" && words.getAttribute("data-pkp-lang")) || null;
  }

  // A condition's mode, check, number and text stand in the main form's window
  // but belong to small forms of their own (`CheckList.checks_forms/1`), each
  // with a `data-pkp-part`. What the person changed there is kept with the
  // main form, under the same rules.
  function partOf(form) {
    return (form && typeof form.getAttribute === "function" && form.getAttribute("data-pkp-part")) || null;
  }

  function mainOf(form) {
    var dialog = partOf(form) && form.closest("dialog[data-frame-ref]");
    return (dialog && dialog.querySelector(TYPED_FORM)) || form;
  }

  function touchKey(name, part) {
    return part ? part + " " + name : name;
  }

  // With its value: a tab that is left takes its fields out of the form.
  function touch(form, name, lang, value, part) {
    if (!touched.has(form)) touched.set(form, Object.create(null));
    touched.get(form)[touchKey(name, part)] = { name: name, lang: lang || null, value: value, part: part || null };
  }

  // The changed boxes of the small forms, in the order they depend on each
  // other: the mode draws the check, the check its numbers.
  var PARTS = ["mode", "pick", "param", "titles"];

  function keptParts(form, own) {
    return Object.keys(own).map(function (key) { return own[key]; }).filter(function (field) {
      return field.part && placesOf(form, field).length > 0;
    }).map(function (field) {
      var el = placesOf(form, field)[0];
      return {
        name: field.name, own: true, part: field.part, lang: null, value: el.value, checked: null,
        // Known by its place in the list only (a library task's condition).
        loose: !!el.closest("[data-pkp-loose]")
      };
    }).sort(function (a, b) {
      return PARTS.indexOf(a.part.split(":")[0]) - PARTS.indexOf(b.part.split(":")[0]);
    });
  }

  // A new record's assignees, and the tab its task comes from, are pressed and
  // not typed: hidden fields the server draws. Only these two are carried, and
  // never to a saved record, where another person's choice may be newer.
  var PICKED = ["[assignees][]", "task_mode"];

  function picksOf(form, name) {
    var els = form.querySelectorAll('input[type="hidden"][name$="' + name + '"]');
    // A new record starts with nobody and with "new": nobody's choice.
    return Array.prototype.filter.call(els, function (el) { return el.value && el.value !== "new"; }).map(function (el) { return el.value; });
  }

  function keepPicked(form) {
    if (!form || versionOf(form)) return [];
    return PICKED.map(function (name) {
      return { name: name, own: true, lang: null, checked: null, picked: picksOf(form, name) };
    }).filter(function (field) { return field.picked.length > 0; });
  }

  // Sends one the way the form itself posts it. True while the server has not
  // drawn it yet: Save waits for that (`later`).
  function putPicked(form, field, later) {
    var shown = picksOf(form, field.name);
    if (field.picked.every(function (value) { return shown.indexOf(value) >= 0; })) return false;
    var place = form.querySelector('input[type="hidden"][name$="' + field.name + '"]');
    if (!place || later.sent[field.name]) return true;
    later.sent[field.name] = true;
    var ours = field.picked.map(function (value) { return form.appendChild(Object.assign(place.cloneNode(), { value: value })); });
    announce(ours[0]);
    ours.forEach(function (el) { el.remove(); });
    return true;
  }

  // What is still going back into a form (`applyKept`).
  var waiting = typeof WeakMap === "function" ? new WeakMap() : null;

  function noteTouch(e) {
    var el = e.target;
    if (replaying || !el || ownChange(el)) return;
    var part = partOf(el.form);
    var form = mainOf(el.form || (typeof el.closest === "function" && el.closest("form")));
    if (!form) return;
    var later = waiting.get(form);
    // Only the server's answer about what was picked is out: typing on is fine.
    var answers = later && later.rich.length === 0 && later.saved.length > 0 && later.saved.every(function (field) { return later.sent[field.name]; });
    // Another choice than the kept one: the note offers that one again, with
    // the fields it draws.
    if (later && !answers) later.stop(el.tagName === "SELECT" ? touchKey(el.name, part) : null);
    if (el.form && el.name) touch(form, el.name, langOf(el), el.value, part);
  }

  // No "already loaded" guard: the hooks of a second copy of this file replace
  // the first one's, and `touched` and `waiting` are what those hooks read. A
  // copy that did not listen would forget what was typed; the first copy's own
  // record is read by nobody then.
  if (touched) {
    document.addEventListener("input", noteTouch, true);
    document.addEventListener("change", noteTouch, true);
    document.addEventListener("click", function (e) {
      var tab = e.target && typeof e.target.closest === "function" && e.target.closest('[phx-click*="switch_language"]');
      var dialog = tab && e.target.closest("dialog[data-frame-ref]");
      if (dialog) leaveTab(dialog);
    }, true);
    // Save pressed while values still go back waits for them (`applyKept`):
    // a condition on its way was stored with its check's default number. Not
    // in a form without the note (a comment's): a press that is not sent in
    // the end has to be told.
    document.addEventListener("submit", function (e) {
      var later = waiting.get(e.target);
      if (!later || !e.target.querySelector("[data-pkp-kept-note]")) return notSaved(e.target, false);
      e.preventDefault();
      e.stopPropagation();
      later.save = { by: e.submitter };
    }, true);
  }

  // A page of its own has no `PkpKeepStack`: what was typed last in a
  // condition is not brought back, but LiveView leaves the box in focus as it
  // was typed. It shows what the server has, which is what Save stores.
  var CheckBoxes = {
    mounted: function () { this.show(); },
    reconnected: function () { this.show(); },
    show: function () {
      var el = document.activeElement;
      if (!el || !this.el.contains(el) || !partOf(el.form)) return;
      // LiveView does not touch a focused select's own attributes.
      var value = (el.tagName === "SELECT" ? el.form : el).getAttribute("data-pkp-value");
      if (value !== null) el.value = value;
    }
  };

  // The rich editors of the language tabs that were left, per form: a tab that
  // is left takes its editor out of the page.
  var leftRich = typeof WeakMap === "function" ? new WeakMap() : null;

  // "Add & next" keeps the form for the next task (`data-pkp-entry`): what
  // was typed belongs to the one just added, and its editors keep their ids
  // with the next one's text.
  function forget(form) {
    var later = waiting && waiting.get(form);
    if (later) later.end();
    if (touched) touched.delete(form);
    if (leftRich) leftRich.delete(form);
    notSaved(form, false);
    var note = form.querySelector("[data-pkp-kept-note]");
    if (note) note.hidden = true;
    Array.prototype.forEach.call(form.querySelectorAll("input[data-leaf-sync-input]"), function (sync) { noteServer(sync, null, true); });
  }

  function leaveTab(dialog) {
    var form = dialog.querySelector(TYPED_FORM);
    if (form && leftRich) leftRich.set(form, richOf(dialog, form));
  }

  // What the person changed in the editors on the page and on the tabs left.
  // One that is back on the page is held against what the server had rendered
  // at first, not against its own text drawn again.
  function richOf(dialog, form) {
    var left = (form && leftRich && leftRich.get(form)) || [];
    var here = keepRich(dialog, left);
    return here.concat(left.filter(function (e) {
      return !here.some(function (h) { return h.id === e.id; }) && !dialog.querySelector('[data-editor-id="' + e.id + '"]');
    }));
  }

  // The rich (Leaf) editors of one frame: each editor's text as the person
  // left it (its live sync input; Leaf's markdown textarea as a fallback)
  // and what the server had rendered for it, so a newer server value is
  // never overwritten.
  function keepRich(dialog, left) {
    return Array.prototype.slice
      .call(dialog.querySelectorAll("[data-editor-id]"))
      .map(function (ed) {
        var id = ed.dataset.editorId;
        var md = document.getElementById(id + "-markdown-textarea");
        var sync = syncOf(dialog, id);
        var visual = ed.querySelector("[data-editor-visual]");
        var markdown = sync ? sync.value : md ? md.value : null;
        var before = (left || []).filter(function (e) { return e.id === id; })[0];
        return {
          id: id,
          name: (sync && sync.name) || null,
          lang: langOf(ed),
          markdown: markdown,
          html: visual ? visual.innerHTML : null,
          server: before ? before.server : sync ? serverOf(sync) : null
        };
      })
      .filter(function (e) {
        // Only what the person changed: an untouched editor needs nothing.
        return e.markdown != null && e.server != null && e.markdown !== e.server;
      });
  }

  // "Add & next" and a library task picked give a new record's description an
  // editor of its own, and a window that is back counts from the start again:
  // the same field of its form, by another id.
  function findAgain(dialog, e) {
    if (!e.name || dialog.querySelector('[data-editor-id="' + e.id + '"]') || versionOf(dialog.querySelector(TYPED_FORM))) return;
    var same = Array.prototype.filter.call(dialog.querySelectorAll("input[data-leaf-sync-input]"), function (sync) { return sync.name === e.name; });
    if (same.length === 1) e.id = same[0].dataset.leafSyncInput;
  }

  // Every kept editor of the frame is back (its sync input rendered).
  function richReady(dialog, kept) {
    return kept.every(function (e) {
      findAgain(dialog, e);
      return !!dialog.querySelector('[data-editor-id="' + e.id + '"]') && !!syncOf(dialog, e.id);
    });
  }

  // Puts the kept text back through Leaf's own command (its hook listens
  // for `phx:leaf-command:<id>` on window), only while the server's value is
  // still the one the page had (or the kept text itself, recovered by
  // LiveView) and nothing has been typed since. Answers the last sync input
  // it filled, or null when it restored nothing.
  function restoreRich(dialog, kept, force) {
    var last = null;
    kept.forEach(function (e) {
      var sync = syncOf(dialog, e.id);
      if (!sync) return;
      var now = serverOf(sync);
      if (!force && (sync.value !== now || (now !== e.server && now !== e.markdown))) return;
      window.dispatchEvent(new CustomEvent("phx:leaf-command:" + e.id, {
        detail: { action: "set_content", content: e.markdown, html: e.html || "" }
      }));
      // Leaf fills the input itself; set it too, so the form's input event
      // carries the text even if the editor is in another mode.
      sync = syncOf(dialog, e.id);
      sync.value = e.markdown;
      last = sync;
    });
    return last;
  }

  // The popup host is a nested LiveView, and LiveView destroys those when the
  // connection drops: the hook gets `destroyed`, never `disconnected`, and
  // after the rejoin a new one is mounted on a new element. What was open goes
  // from the one to the other here, under the page's own element, which a
  // rejoin keeps and a navigation replaces.
  var KEPT_MS = 60000;
  var keptByPage = typeof WeakMap === "function" ? new WeakMap() : null;

  // The outermost LiveView an element is in.
  function pageOf(el) {
    var page = null;
    var view = el.closest("[data-phx-session]");
    while (view) {
      page = view;
      view = view.parentElement && view.parentElement.closest("[data-phx-session]");
    }
    return page;
  }

  function leaveKept(el, kept) {
    // Out of the document: the page took the host away itself.
    var page = keptByPage && kept && el.isConnected ? pageOf(el) : null;
    if (!page) return;
    var hosts = keptByPage.get(page) || {};
    hosts[el.id] = { kept: kept, at: Date.now(), href: window.location.href };
    keptByPage.set(page, hosts);
  }

  function takeKept(el) {
    var page = keptByPage && pageOf(el);
    var hosts = page && keptByPage.get(page);
    var left = hosts && hosts[el.id];
    if (!left) return null;
    delete hosts[el.id];
    return left.href === window.location.href && Date.now() - left.at <= KEPT_MS ? left.kept : null;
  }

  // A window's form that holds what was typed. One that writes at once is left
  // out: a project's page starts with its status picker, and an old status
  // must not go back over a newer one.
  var TYPED_FORM = 'form[phx-change]:not([phx-auto-recover="ignore"])';

  var KeepStack = {
    mounted: function () {
      watchSyncInputs();
      this.read();
      this.giveBack(takeKept(this.el));
    },
    updated: function () {
      this.read();
    },
    destroyed: function () {
      this.gone = true;
      if (this.timer) clearTimeout(this.timer);
      this.disconnected();
      leaveKept(this.el, this.kept);
      // LiveView recovers a form of the same id by itself on the rejoin,
      // whatever its record has become, without a new record's description,
      // and into every window opened later; these go back by `replayFrame`.
      this.dialogs().forEach(function (dialog) {
        var form = dialog.querySelector(TYPED_FORM);
        if (form) form.setAttribute("phx-auto-recover", "ignore");
      });
    },
    read: function () {
      try {
        this.frames = JSON.parse(this.el.dataset.frames || "[]");
      } catch (_e) {
        this.frames = [];
      }
      if (!this.first && this.frames.length > 0) this.first = JSON.stringify(this.frames);
    },
    dialogs: function () {
      var host = this.el.closest("[data-phx-session]");
      if (!host) return [];
      return Array.from(host.querySelectorAll("dialog[data-frame-ref]")).filter(function (dialog) {
        return dialog.closest("[data-phx-session]") === host;
      });
    },
    shows: function (kept) {
      return JSON.stringify(this.frames) === JSON.stringify(kept.frames);
    },
    disconnected: function () {
      // Dropped again while a copy was going back. Until the host has
      // answered, the page shows nothing, or the one task it reopened from the
      // address: untouched, the copy goes on. After that the page counts, and
      // the copy only for a window that is there but not filled in yet.
      var giving = this.giving;
      if (giving && !this.answered && this.frames.length < 2 && JSON.stringify(this.frames) === (this.first || "[]")) {
        this.kept = giving;
        return;
      }
      if (!this.frames || this.frames.length === 0) {
        this.kept = null;
        return;
      }
      var dialogs = this.dialogs();
      this.kept = {
        frames: this.frames,
        rich: dialogs.map(function (dialog) {
          var form = dialog.querySelector(TYPED_FORM);
          var later = form && waiting && waiting.get(form);
          return later ? richOf(dialog, form).concat(later.rich) : richOf(dialog, form);
        }),
        // The language tab open in each, to be open again.
        langs: dialogs.map(function (dialog) {
          var form = dialog.querySelector(TYPED_FORM);
          var later = form && waiting && waiting.get(form);
          return (later && later.lang) || shownLang(dialog);
        }),
        // The record's version as the form had it (`data-pkp-version`).
        versions: dialogs.map(function (dialog) {
          return versionOf(dialog.querySelector(TYPED_FORM));
        }),
        values: dialogs.map(function (dialog) {
          var form = dialog.querySelector(TYPED_FORM);
          var later = form && waiting && waiting.get(form);
          var own = (form && touched && touched.get(form)) || (later && {});
          var picked = keepPicked(form);
          if (!own) return picked;
          var still = later ? later.saved.filter(function (field) { return !picked.some(function (p) { return p.name === field.name; }); }) : [];
          var lang = shownLang(dialog);
          var tabs = Object.keys(own).map(function (key) { return own[key]; }).filter(function (field) {
            return field.lang && field.lang !== lang;
          }).map(function (field) {
            return { name: field.name, own: true, lang: field.lang, value: field.value, checked: null };
          });
          return Array.prototype.slice
            .call(form.elements)
            .filter(function (el) {
              // A field with its own `phx-change` (the "Add dependency"
              // select) is an action, not a value: never kept or replayed.
              return el.name && el.type !== "hidden" && el.type !== "file" && el.type !== "submit" && el.type !== "button" &&
                !ownChange(el);
            })
            .map(function (el) {
              return {
                name: el.name,
                own: !!own[el.name],
                lang: langOf(el),
                value: el.value,
                checked: el.type === "checkbox" || el.type === "radio" ? el.checked : null
              };
            }).concat(tabs, keptParts(form, own), still, picked);
        })
      };
      if (giving && this.shows(giving)) {
        for (var i = 0; i < dialogs.length; i++) {
          if (this.given[i]) continue;
          this.kept.rich[i] = giving.rich[i];
          this.kept.versions[i] = giving.versions[i];
          this.kept.langs[i] = giving.langs[i];
          this.kept.values[i] = giving.values[i];
        }
      }
    },
    reconnected: function () {
      var kept = this.kept;
      this.kept = null;
      this.giveBack(kept);
    },
    giveBack: function (kept) {
      if (!kept) return;
      var self = this;
      if (this.timer) clearTimeout(this.timer);
      this.giving = kept;
      this.given = [];
      this.answered = false;
      this.first = null;
      this.read();
      // The rejoin's own render first: the host may have reopened a task
      // from the address, and then nothing is handed back.
      // The address's task (one view frame) may be back already: the host
      // hands the kept frames back over it when they start on that task,
      // and refuses otherwise (`restorable?/2`).
      this.timer = setTimeout(function () {
        if (self.gone) return;
        self.read();
        if (self.frames.length > 1 || self.shows(kept)) {
          self.giving = null;
          return;
        }
        var typed = kept.rich.concat(kept.values).some(function (list) { return list.length > 0; });
        // Called with the host's answer already on the page.
        self.pushEvent("pkp_restore_stack", { frames: kept.frames, typed: typed }, function () {
          if (self.giving === kept) self.answered = true;
        });
        self.replay(kept, 0);
      }, 50);
    },
    // Waits (up to ~10 s) for the restored frames, then types each frame's
    // kept values back in as soon as THAT frame is ready (its form, and its
    // rich editors if it had kept text), one input event per form so the
    // server hears it. Nothing goes in until the host shows exactly the
    // frames that were kept (a different stack is not ours to fill). A frame
    // whose editor never comes back no longer holds the others up (kimi): at
    // the deadline its plain values still go in.
    replay: function (kept, tries) {
      var self = this;
      if (this.gone) return;
      var values = kept.values;
      var rich = kept.rich || [];
      var done = this.given || (this.given = []);
      var dialogs = this.dialogs();
      var last = tries >= 50;
      if (last) this.giving = null;
      if (!this.shows(kept) || dialogs.length !== values.length) {
        if (!last) self.timer = setTimeout(function () { self.replay(kept, tries + 1); }, 200);
        return;
      }
      var pending = false;
      for (var i = 0; i < values.length; i++) {
        if (done[i]) continue;
        var d = dialogs[i];
        // The window can be there before its form, and only the form says
        // which language is open: an editor of a language waits for it too.
        var needsForm = (values[i] || []).length > 0 || (rich[i] || []).some(function (e) { return e.lang; });
        var formReady = d && (!needsForm || d.querySelector(".phx-connected " + TYPED_FORM));
        // The editors of the open language; the others' come with their tab.
        var lang = d && shownLang(d);
        var here = (rich[i] || []).filter(function (e) { return !e.lang || e.lang === lang; });
        var richOk = d && richReady(d, here);
        if (formReady && (richOk || last)) {
          // At the deadline an editor may still be missing: `applyKept` ends
          // with the note for it.
          replayFrame(this, d, values[i] || [], rich[i] || [], (kept.versions || [])[i], (kept.langs || [])[i]);
          done[i] = true;
        } else {
          if (last && d) {
            var form = d.querySelector(TYPED_FORM);
            offerKept(this, d, form, values[i] || [], rich[i] || [], (kept.langs || [])[i], isNewer(form, (kept.versions || [])[i]));
          }
          pending = true;
        }
      }
      if (pending && !last) {
        self.timer = setTimeout(function () { self.replay(kept, tries + 1); }, 200);
      } else {
        this.giving = null;
      }
    }
  };

  // A frame's kept values go back while its record is the version they
  // were typed against. If the record changed meanwhile (another person's
  // save, or this person's own autosave landing late), nothing is applied
  // on its own: the form says so and offers the edits back (the panel,
  // 2026-11-26: codex, zai, grok — a reconnect must never write a stale
  // draft over a newer save by itself; a per-field guard could not tell).
  function replayFrame(hook, dialog, saved, kept, version, lang) {
    var form = dialog.querySelector(TYPED_FORM);
    if (isNewer(form, version)) {
      offerKept(hook, dialog, form, saved, kept, lang, true);
      return;
    }
    applyKept(hook, dialog, saved, kept, false, lang);
  }

  function ownChange(el) {
    return typeof el.getAttribute === "function" && el.getAttribute("phx-change") != null;
  }

  function versionOf(form) {
    return form && typeof form.getAttribute === "function" ? form.getAttribute("data-pkp-version") : null;
  }

  function isNewer(form, version) {
    var now = versionOf(form);
    return !!version && !!now && version !== now;
  }

  function placesOf(form, field) {
    if (field.part) {
      var dialog = form.closest("dialog[data-frame-ref]");
      var small = dialog && dialog.querySelectorAll('form[data-pkp-part="' + field.part.replace(/"/g, '\\"') + '"]')[0];
      return small ? Array.prototype.filter.call(small.elements, function (el) { return el.name === field.name; }) : [];
    }
    var els = form.querySelectorAll('[name="' + field.name.replace(/"/g, '\\"') + '"]');
    return Array.prototype.filter.call(els, function (el) {
      return el.type !== "hidden" && !ownChange(el);
    });
  }

  function keptDiffers(form, saved, kept) {
    if (kept.length > 0) return true;
    return saved.some(function (field) {
      var els = placesOf(form, field);
      if (els.length === 0) return field.own === true;
      return els.some(function (el) {
        if (field.checked !== null) return el.value === field.value && el.checked !== field.checked;
        return el.value !== field.value;
      });
    });
  }

  // `newer`: somebody has saved the record meanwhile. A field known by its
  // place in a list may be another one there by now: no button for it.
  function offerKept(hook, dialog, form, saved, kept, lang, newer) {
    saved = saved.filter(function (field) { return field.own !== false; });
    if (!form || !keptDiffers(form, saved, kept)) return;
    var note = dialog.querySelector("[data-pkp-kept-note]");
    if (!note) return;
    var words = note.querySelector("[data-pkp-kept-words]");
    note.hidden = false;
    if (words) words.hidden = false;
    var button = note.querySelector("[data-pkp-apply-kept]");
    var sure = saved.filter(function (field) { return !newer || !field.loose; });
    if (button) {
      button.hidden = sure.length === 0 && kept.length === 0;
      button.onclick = function () {
        var all = sure.length === saved.length;
        var line = note.querySelector("[data-pkp-not-saved]");
        if (words) words.hidden = all;
        note.hidden = all && !(line && !line.hidden);
        button.hidden = true;
        applyKept(hook, dialog, sure, kept, true, lang);
      };
    }
  }

  // The note's line "nothing is saved yet". A Save held back for the values
  // (`later.save`) is not sent when the waiting ends early: the form may lack
  // some of them, or stand over a newer record. The person is told instead, and
  // the line goes with the next Save.
  function notSaved(root, on) {
    var note = root && typeof root.querySelector === "function" && root.querySelector("[data-pkp-kept-note]");
    var line = note && note.querySelector("[data-pkp-not-saved]");
    if (!line || line.hidden === !on) return;
    var words = note.querySelector("[data-pkp-kept-words]");
    var button = note.querySelector("[data-pkp-apply-kept]");
    if (on && note.hidden) {
      // Nothing to put back: the line alone.
      if (words) words.hidden = true;
      if (button) button.hidden = true;
      note.hidden = false;
    }
    if (!on && words && words.hidden) note.hidden = true;
    line.hidden = !on;
  }

  // Puts the kept values back, in steps: what has a place now; then what the
  // server draws in answer (the number and unit of a repeat of one's own) and
  // what stands on another language tab, which is opened for it, the person's
  // own tab last. For five seconds without progress, or until the person
  // touches the form or the record is a newer one: the rest goes to the note.
  // A window closed or replaced meanwhile gets nothing.
  function applyKept(hook, dialog, saved, kept, force, lang) {
    if (saved.length === 0 && kept.length === 0) return;
    var form = dialog.querySelector(TYPED_FORM);
    var version = versionOf(form);
    var shown = shownLang(dialog);
    var asked = null;
    var tries = 0;
    var later = { saved: saved, rich: kept, lang: lang, sent: {} };
    var ended = false;
    function end() {
      ended = true;
      if (form && waiting) waiting.delete(form);
    }
    later.end = end;
    later.stop = function (chosen, newer) {
      if (ended) return;
      end();
      var offer = saved.filter(function (field) {
        return later.saved.indexOf(field) >= 0 || (field.own && touchKey(field.name, field.part) === chosen);
      });
      offerKept(hook, dialog, form, offer, later.rich, lang, newer);
      if (later.save) notSaved(dialog, true);
    };
    function step() {
      if (ended || hook.gone) return;
      if (dialog.isConnected === false || dialog.querySelector(TYPED_FORM) !== form) return end();
      if (versionOf(form) !== version) return later.stop(null, true);
      var now = shownLang(dialog);
      // Another tab than the one asked for: the person has pressed it.
      if (now !== shown && now !== asked) return later.stop();
      var before = later.saved.length + later.rich.length;
      replaying = true;
      try {
        putBack(dialog, form, later, now, force);
      } finally {
        replaying = false;
      }
      var rest = later.saved.concat(later.rich);
      if (now !== shown || rest.length < before) tries = 0;
      shown = now;
      var langs = rest.map(function (item) { return item.lang; }).filter(Boolean);
      var want = null;
      if (langs.indexOf(now) < 0) {
        want = langs.filter(function (l) { return l !== lang; })[0] || langs[0] || (now && lang && lang !== now ? lang : null);
      }
      if (!form || (rest.length === 0 && !want)) {
        end();
        var save = later.save;
        if (save) form.requestSubmit(save.by && save.by.form === form ? save.by : null);
        return;
      }
      if (tries++ >= 25) return later.stop();
      if (waiting) waiting.set(form, later);
      if (want && want !== asked) {
        asked = want;
        leaveTab(dialog);
        hook.pushEventTo(form, "switch_language", { lang: want });
      }
      setTimeout(step, 200);
    }
    step();
  }

  // One step of it. What has no place yet stays in `later`: only fields the
  // person changed, and editors not drawn yet.
  function putBack(dialog, form, later, lang, force) {
    var ready = later.rich.filter(function (e) { return (!e.lang || e.lang === lang) && richReady(dialog, [e]); });
    var last = restoreRich(dialog, ready, force);
    later.rich = later.rich.filter(function (e) { return ready.indexOf(e) < 0; });
    if (!form) return;
    // The input event goes out from a field the FORM's `phx-change`
    // answers: LiveView sends an element's own `phx-change` in place of the
    // form's, so announcing on the "Add dependency" select sent that event
    // and the server never heard the restored values.
    later.saved = later.saved.filter(function (field) {
      if (field.picked) return true;
      var els = placesOf(form, field);
      if (els.length === 0) return field.own === true;
      if (field.own && touched) touch(form, field.name, field.lang, field.value, field.part);
      if (field.part) {
        // Its own form, so its own event.
        els[0].value = field.value;
        announce(els[0]);
        return false;
      }
      els.forEach(function (el) {
        if (field.checked !== null && (el.type === "checkbox" || el.type === "radio")) {
          if (el.value === field.value) el.checked = field.checked;
        } else if (el.type !== "checkbox" && el.type !== "radio") {
          el.value = field.value;
        }
        last = el;
      });
      return false;
    });
    if (last) announce(last);
    later.saved = later.saved.filter(function (field) { return !field.picked || putPicked(form, field, later); });
  }

  // A debounced field sends on blur, at once: before its tab is left, and
  // before the server's answer to another field draws its old value again.
  function announce(el) {
    el.dispatchEvent(new Event("input", { bubbles: true }));
    if (el.getAttribute && el.getAttribute("phx-debounce")) el.dispatchEvent(new Event("blur"));
  }

  // ── PkpListDrag: the card list's drag, levels included ─────────────
  //
  // Max and the panel (codex, zai, grok), 2026-11-25: a card could only be
  // dragged among its own siblings, so a task could not be dragged under
  // another one nor a subtask out to the top. Now, as in an outliner:
  //   * a straight drag up or down keeps the level;
  //   * moving sideways by about one indent (2rem) changes it, snapped to
  //     whole levels: right goes deeper (at most one below the row above),
  //     left comes out (never shallower than the row below, which would
  //     leave that row's place in the plan behind);
  //   * the dragged card's subtasks go with it (lifted out of the list
  //     while it moves), the card shows the level it will land at, and the
  //     task it will sit under is outlined;
  //   * a sub-project's row is never a parent; into a folded task, a row
  //     lands as its last subtask and the page unfolds it.
  // A filtered list (rows hidden) keeps the old sibling-only reorder: the
  // row above on screen is not necessarily the row above in the plan.
  // The server does the move (`list_drop` → `Outline.move/3`) and redraws
  // the list. The drop is optimistic: the cards stay where they were
  // dropped, at their new levels, which is what the server draws, so its
  // patch moves nothing (a reset to the old place first made the card jump
  // back and forth — Max, 2026-11-25). A refused move answers
  // `pkp-list:revert` and the cards go back where they were.
  var LIST_STYLE_ID = "pkp-list-drag-style";
  var LIST_CSS = [
    ".pkp-list-lifted{display:none!important}",
    ".pkp-list-ghost{opacity:.55}",
    ".pkp-list-ghost .card{outline:2px dashed var(--color-primary,#4f46e5);outline-offset:-2px}",
    ".pkp-list-parent .card{box-shadow:inset 3px 0 0 var(--color-primary,#4f46e5)}",
    ".pkp-list-dragging .pk-drag-handle{cursor:grabbing}",
    // While a card is dragged nothing else on the page answers the pointer
    // (Max, 2026-11-26: "Add task" above and below the list lit up and
    // showed a hand, as if a drop there would do something). The drag finds
    // its rows through what is under the pointer; a control with pointer
    // events off lets that fall through to its row.
    "html.pkp-dragging :is(a,button,[role=button],label,summary,input,select,textarea){pointer-events:none}",
    "html.pkp-dragging, html.pkp-dragging *{cursor:grabbing!important}",
    // The row a link named (`?task=`) is ringed for a moment, then the ring
    // fades: it used to stay for good (Max, 2026-11-27).
    ".pkp-focus-ring{animation:pkp-focus-fade 4s ease-out forwards}",
    "@keyframes pkp-focus-fade{0%,55%{box-shadow:0 0 0 2px var(--color-primary,#4f46e5)}100%{box-shadow:0 0 0 2px transparent}}",
    // Reduced motion: the ring is there, then gone, without fading (vibe:
    // `animation:none` left no ring at all, it lives in the animation).
    "@media (prefers-reduced-motion:reduce){.pkp-focus-ring{animation-timing-function:step-end}}"
  ].join("\n");

  // Where a dropped row lands. `rows`: the list as it stands after the drop,
  // the moved branch's other rows left out — `[{id, depth, sub, folded}]`;
  // `idx`: the moved row's index; `startDepth`: its level before; `dx`: how
  // far the pointer went sideways (px); `indent`: one level (px). Answers
  // `{depth, parent, after}`: the parent's id or null (top level), and the
  // sibling it goes after, null (first) or "last" (a folded parent).
  function listDropTarget(rows, idx, startDepth, dx, indent, threshold) {
    var above = idx > 0 ? rows[idx - 1] : null;
    var next = idx + 1 < rows.length ? rows[idx + 1] : null;
    threshold = threshold == null ? indent / 2 : threshold;
    var raw = Math.abs(dx) < threshold ? startDepth : startDepth + Math.round(dx / indent);
    var max = above ? above.depth + (above.sub ? 0 : 1) : 0;
    var min = next ? Math.min(next.depth, max) : 0;
    var depth = Math.max(min, Math.min(max, raw));

    function parentAt(d) {
      if (d <= 0) return null;
      for (var i = idx - 1; i >= 0; i--) {
        if (rows[i].depth === d - 1) return rows[i];
        if (rows[i].depth < d - 1) return null;
      }
      return null;
    }

    var parent = parentAt(depth);
    // Never under a sub-project's row (it holds no task rows).
    while (depth > 0 && (!parent || parent.sub)) {
      depth -= 1;
      parent = parentAt(depth);
    }

    var after = null;
    for (var j = idx - 1; j >= 0; j--) {
      if (rows[j].depth === depth) { after = rows[j].id; break; }
      if (rows[j].depth < depth) break;
    }
    if (parent && parent.folded) after = "last";
    return { depth: depth, parent: parent ? parent.id : null, after: after };
  }

  function listRows(container, skip) {
    return Array.prototype.filter.call(
      container.querySelectorAll(":scope > .sortable-item[data-id]"),
      function (el) { return !el.classList.contains("pkp-list-lifted") && el !== skip; }
    );
  }

  function rowInfo(el) {
    return {
      id: el.dataset.id,
      depth: parseInt(el.dataset.depth || "0", 10) || 0,
      sub: el.dataset.sub === "true",
      folded: el.dataset.folded === "true",
      el: el
    };
  }

  // The card of a list row (the element the server gives `pkp-row-card` at
  // the top level).
  function rowCard(item) {
    return item && item.querySelector(":scope > .card, :scope > [data-pkp-card]");
  }

  // A row's level as the server draws it: its indent, `data-depth`, and the
  // top-level card's reach into the arrows' gutter (`pkp-row-card`).
  function saveRowLevel(row) {
    var card = rowCard(row);
    return {
      el: row, margin: row.style.marginLeft, depth: row.dataset.depth,
      card: card, rowCard: !!(card && card.classList.contains("pkp-row-card"))
    };
  }

  function restoreRowLevel(st) {
    st.el.style.marginLeft = st.margin;
    if (st.depth == null) delete st.el.dataset.depth;
    else st.el.dataset.depth = st.depth;
    if (st.card) st.card.classList.toggle("pkp-row-card", st.rowCard);
  }

  function setRowLevel(row, depth) {
    row.style.marginLeft = (depth * 2) + "rem";
    row.dataset.depth = String(depth);
    // Every level carries the gutter (`pkp-row-card`), so the class no
    // longer changes with the level.
  }

  // The optimistic landing of a drop that moves: the card at its new
  // level, the subtasks it carried right under it, each shifted by as many
  // levels as the card. Answers each row's level as it was, for a refusal.
  function landListMove(d, target) {
    var shift = target.depth - d.start.depth;
    var saved = [d.savedItem].concat(d.lifted.map(saveRowLevel));
    setRowLevel(d.item, target.depth);
    var ref = d.item;
    d.lifted.forEach(function (n) {
      ref.after(n);
      ref = n;
      n.classList.remove("pkp-list-lifted");
      setRowLevel(n, (parseInt(n.dataset.depth || "0", 10) || 0) + shift);
    });
    return saved;
  }

  // A refused drop: the card back where it was picked up (next to the row it
  // sat beside, so a row another session added keeps its place), the branch
  // it carried back under it, every row at its old level.
  function revertListMove(container, last) {
    var item = last.item;
    if (!item || !item.isConnected) return;
    var moving = (last.saved || []).map(function (st) { return st.el; });
    var anchored = function (n) { return n && n.isConnected && n !== item && moving.indexOf(n) < 0; };
    // Redrawn: the other rows are no longer the ones, in the order, they
    // were when the drag began, so the refusal's reload has drawn the list
    // as the server has it (another session's change included) and that
    // is where the card already is. Only the levels go back; moving it
    // next to an old neighbour jumped over the new rows (grok, 2026-11-26).
    if (last.others) {
      var now = Array.prototype.filter.call(container.children, function (n) {
        return n !== item && moving.indexOf(n) < 0 && !(n.matches && !n.matches(".sortable-item"));
      });
      var same = now.length === last.others.length &&
        now.every(function (n, i) { return n === last.others[i]; });
      if (!same) {
        (last.saved || []).forEach(function (st) { if (st.el.isConnected) restoreRowLevel(st); });
        return;
      }
    }
    if (anchored(last.next)) container.insertBefore(item, last.next);
    else if (anchored(last.prev)) last.prev.after(item);
    else container.insertBefore(item, container.children[last.index] || null);
    var ref = item;
    (last.saved || []).forEach(function (st) {
      if (!st.el.isConnected) return;
      if (st.el !== item) { ref.after(st.el); ref = st.el; }
      restoreRowLevel(st);
    });
  }

  var ListDrag = {
    mounted: function () {
      var self = this;
      this.gone = false;
      if (!document.getElementById(LIST_STYLE_ID)) {
        var style = adoptStyle(document.createElement("style"));
        style.id = LIST_STYLE_ID;
        style.textContent = LIST_CSS;
        document.head.appendChild(style);
      }
      // A refused drop: only the moved card goes back where it was picked
      // up (next to the row it sat before), so a row another session added
      // meanwhile keeps its place.
      this.handleEvent("pkp-list:revert", function (payload) {
        var last = self.lastMove;
        if (!payload || !last || last.id !== payload.uuid) return;
        self.lastMove = null;
        revertListMove(self.el, last);
      });
      loadSortable().then(function () {
        if (!self.gone) self.init();
      }, function () {});
    },

    indentPx: function () {
      var rem = parseFloat(getComputedStyle(document.documentElement).fontSize) || 16;
      return 2 * rem;
    },

    init: function () {
      var self = this;
      var el = this.el;
      var pointerX = 0;
      var downX = 0;
      var xOf = function (e) {
        var t = (e.touches && e.touches[0]) || (e.changedTouches && e.changedTouches[0]);
        return t ? t.clientX : e.clientX;
      };
      var track = function (e) {
        pointerX = xOf(e);
        if (self.dragging) self.preview();
      };
      this.track = track;
      // The press itself is the origin of the sideways distance: SortableJS
      // starts a drag from inside its own move handler, so a listener added
      // in onStart never saw where the pointer began (every first drag read
      // as hundreds of pixels sideways — the panel, 2026-11-25).
      this.onDown = function (e) {
        downX = xOf(e);
        pointerX = downX;
      };
      el.addEventListener("pointerdown", this.onDown, true);
      el.addEventListener("touchstart", this.onDown, true);

      this.sortable = window.Sortable.create(el, {
        draggable: ".sortable-item",
        handle: ".pk-drag-handle",
        forceFallback: true,
        fallbackOnBody: true,
        fallbackTolerance: 4,
        delay: 180,
        delayOnTouchOnly: true,
        touchStartThreshold: 6,
        animation: 150,
        ghostClass: "pkp-list-ghost",
        onStart: function (evt) {
          var item = evt.item;
          var nest = el.dataset.nest === "true";
          var start = rowInfo(item);
          // The branch moves together: its rows leave the list meanwhile.
          // The list keeps its height while they are out (Max, 2026-11-25:
          // a drop "scrolls to the top of the task list" — lifting a long
          // branch shortened the page, the browser pulled the scroll up to
          // fit, and it stayed there when the rows came back).
          var lifted = [];
          el.style.minHeight = el.offsetHeight + "px";
          if (nest) {
            var n = item.nextElementSibling;
            while (n && n.matches(".sortable-item") && rowInfo(n).depth > start.depth) {
              n.classList.add("pkp-list-lifted");
              lifted.push(n);
              n = n.nextElementSibling;
            }
          }
          // Where it stands now, to tell a real move from a drop in place,
          // and its neighbours, to put it back on a refusal.
          var startRows = listRows(el).map(rowInfo);
          var startIdx = startRows.findIndex(function (r) { return r.id === start.id; });
          // The row after its whole branch: the branch moves with the card
          // now, so its first subtask is no anchor to come back to.
          var after = lifted.length ? lifted[lifted.length - 1].nextElementSibling : item.nextElementSibling;
          self.lastMove = {
            id: start.id, item: item,
            prev: item.previousElementSibling, next: after,
            index: Array.prototype.indexOf.call(el.children, item),
            // The other rows as they stand, to tell a redraw on a refusal.
            others: Array.prototype.filter.call(el.children, function (n) {
              return n !== item && lifted.indexOf(n) < 0 && n.matches(".sortable-item");
            })
          };
          self.dragging = {
            item: item, nest: nest, start: start, lifted: lifted,
            startX: downX, margin: item.style.marginLeft,
            // A top-level card reaches into the arrows' gutter
            // (`pkp-row-card`, -2rem) and a subtask's does not: the
            // preview gives the card the class its landing level will
            // have, or the indent was cancelled ("not deep enough", Max).
            card: rowCard(item), rowCard: !!(rowCard(item) && rowCard(item).classList.contains("pkp-row-card")),
            savedItem: saveRowLevel(item),
            from: startIdx >= 0 ? listDropTarget(startRows, startIdx, start.depth, 0, self.indentPx()) : null
          };
          el.classList.add("pkp-list-dragging");
          document.documentElement.classList.add("pkp-dragging");
          document.addEventListener("pointermove", track, true);
          document.addEventListener("touchmove", track, true);
        },
        onChange: function () { self.preview(); },
        onEnd: function (evt) {
          var d = self.dragging;
          self.dragging = null;
          document.removeEventListener("pointermove", track, true);
          document.removeEventListener("touchmove", track, true);
          el.classList.remove("pkp-list-dragging");
          document.documentElement.classList.remove("pkp-dragging");
          self.clearParentMark();
          // Released once the branch is back (below, in this same task), so
          // the page never gets shorter than it was.
          var releaseHeight = function () { el.style.minHeight = ""; };
          if (!d) { releaseHeight(); return; }
          var id = d.start.id;
          // Measured while the branch's subtasks are still out of the list,
          // as the preview was (unhiding them first put the row below back
          // and undid the level the card had shown).
          var target = d.nest ? self.target(d) : null;
          var moves = d.nest && target && !(d.from && d.from.parent === target.parent && d.from.after === target.after);

          if (moves) {
            // Optimistic (Max, 2026-11-25: the card "in its old place for a
            // bit, then the new place" — a stutter): the card stays where it
            // was dropped, at its new level, with its subtasks right under
            // it, each moved by as many levels as the card. That is what the
            // server draws next, so its patch changes nothing on screen. A
            // refusal (`pkp-list:revert`) puts every row back as saved.
            var saved = landListMove(d, target);
            if (self.lastMove && self.lastMove.id === d.start.id) self.lastMove.saved = saved;
          } else {
            d.lifted.forEach(function (n) { n.classList.remove("pkp-list-lifted"); });
            d.item.style.marginLeft = d.margin;
            if (d.card) d.card.classList.toggle("pkp-row-card", d.rowCard);
          }
          releaseHeight();

          if (!d.nest) {
            if (evt.oldIndex === evt.newIndex) return;
            var ids = listRows(el).map(function (n) { return n.dataset.id; });
            self.pushEvent(el.dataset.sortableEvent || "reorder_assignments", { ordered_ids: ids, moved_id: id });
            return;
          }

          // The row vanished under the drag (a patch replaced it): no guess.
          if (!moves) return;
          self.pushEvent(el.dataset.dropEvent || "list_drop", {
            id: id, parent: target.parent, after: target.after
          });
        }
      });

      this.target = function (d) {
        var rows = listRows(el).map(rowInfo);
        var idx = rows.findIndex(function (r) { return r.id === d.start.id; });
        if (idx < 0) return null;
        return listDropTarget(rows, idx, d.start.depth, pointerX - d.startX, self.indentPx());
      };
    },

    // While dragging: the card at the level it will land at, its future
    // parent outlined.
    preview: function () {
      var d = this.dragging;
      if (!d || !d.nest) return;
      var t = this.target(d);
      if (!t) return;
      d.item.style.marginLeft = (t.depth * 2) + "rem";
      this.clearParentMark();
      if (t.parent) {
        var p = this.el.querySelector(':scope > .sortable-item[data-id="' + window.CSS.escape(t.parent) + '"]');
        if (p) p.classList.add("pkp-list-parent");
      }
    },

    clearParentMark: function () {
      Array.prototype.forEach.call(this.el.querySelectorAll(".pkp-list-parent"), function (n) {
        n.classList.remove("pkp-list-parent");
      });
    },

    destroyed: function () {
      this.gone = true;
      if (this.onDown) {
        this.el.removeEventListener("pointerdown", this.onDown, true);
        this.el.removeEventListener("touchstart", this.onDown, true);
      }
      // Gone mid-drag (a patch or a page change): Sortable's destroy runs no
      // `onEnd`, so the lifted branch, the held height and the drag's
      // listeners would stay behind (grok, 2026-11-26).
      var d = this.dragging;
      this.dragging = null;
      if (d) {
        d.lifted.forEach(function (n) { n.classList.remove("pkp-list-lifted"); });
        this.el.style.minHeight = "";
        this.el.classList.remove("pkp-list-dragging");
        document.documentElement.classList.remove("pkp-dragging");
        // What only Sortable's own drop removes: the floating copy on the
        // body and the classes on the card (grok's re-review).
        d.item.classList.remove("pkp-list-ghost", "sortable-chosen", "sortable-ghost");
        Array.prototype.forEach.call(document.querySelectorAll("body > .sortable-fallback"), function (n) {
          n.parentNode.removeChild(n);
        });
        this.clearParentMark();
        if (this.track) {
          document.removeEventListener("pointermove", this.track, true);
          document.removeEventListener("touchmove", this.track, true);
        }
      }
      if (this.sortable) { this.sortable.destroy(); this.sortable = null; }
    }
  };

  window.PhoenixKitProjectsInternals = window.PhoenixKitProjectsInternals || {};
  window.PhoenixKitProjectsInternals.listDropTarget = listDropTarget;
  window.PhoenixKitProjectsInternals.landListMove = landListMove;
  window.PhoenixKitProjectsInternals.revertListMove = revertListMove;
  window.PhoenixKitProjectsInternals.saveRowLevel = saveRowLevel;
  window.PhoenixKitProjectsInternals.keepRich = keepRich;
  window.PhoenixKitProjectsInternals.restoreRich = restoreRich;
  window.PhoenixKitProjectsInternals.noteServer = noteServer;
  window.PhoenixKitProjectsInternals.noteTouch = noteTouch;
  window.PhoenixKitProjectsInternals.keepStackReplay = function (values, rich, versions) {
    var hook = Object.create(KeepStack);
    hook.dialogs = function () {
      return Array.prototype.slice.call(document.querySelectorAll("dialog[data-frame-ref]"));
    };
    hook.replay({ values: values, rich: rich, versions: versions, frames: hook.frames }, 50);
  };

  // ── A task's ID copies; a task's card opens it ─────────────────────
  //
  // Max, 2026-11-26: "clicking on the id of a task anywhere copies its id",
  // and "the whole task should be clickable to open the task popup". One
  // listener on the document for both (the chips and the cards come and go
  // with every patch), installed once however often the bundle loads.
  //
  //   [data-pkp-copy]       a click, Enter or Space copies its value; the
  //                         pill says its `data-copied` word for a moment
  //   [data-pkp-card-open]  a click on the card opens it, by clicking the
  //                         card's own `[data-pkp-open]` (its title), so
  //                         it opens exactly as the title does
  //
  // A card's own controls keep their click (buttons, links, menus, fields,
  // a person chip, the drag handle, the ID), and nothing opens after a
  // text selection or a drag. Ctrl/Cmd/Shift on a real link opens a tab.
  var CARD_CONTROLS =
    "a, button, input, textarea, select, summary, label, details, [contenteditable='true'], " +
    "[role='button'], [role='menuitem'], [popover], [phx-click], [data-pkp-copy], " +
    "[data-mention-user], .pk-drag-handle, [data-pkp-no-open]";

  function copyRef(el) {
    var text = el.getAttribute("data-pkp-copy");
    if (!text) return;
    var done = function () {
      var word = el.getAttribute("data-copied");
      if (!word || el.__pkpCopied) return;
      el.__pkpCopied = el.textContent;
      el.textContent = word;
      setTimeout(function () {
        if (el.isConnected) el.textContent = el.__pkpCopied;
        el.__pkpCopied = null;
      }, 1200);
    };
    if (window.navigator && navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(done, function () {});
    } else if (legacyCopy(text)) {
      // No clipboard API off a secure origin (plain http on a LAN address):
      // the old way, a selected field and `copy` (vibe, 2026-11-27).
      done();
    }
  }

  function legacyCopy(text) {
    try {
      var field = document.createElement("textarea");
      field.value = text;
      field.setAttribute("readonly", "");
      field.style.position = "fixed";
      field.style.opacity = "0";
      document.body.appendChild(field);
      field.select();
      var ok = document.execCommand && document.execCommand("copy");
      field.remove();
      return !!ok;
    } catch (_e) {
      return false;
    }
  }

  // Did this click begin as a drag or end a text selection? Then it is not
  // a click on the card.
  var cardPress = null;

  function cardClickOpens(e, card) {
    var control = e.target.closest ? e.target.closest(CARD_CONTROLS) : null;
    if (control && card.contains(control)) return false;
    if (cardPress && (Math.abs(e.clientX - cardPress.x) > 5 || Math.abs(e.clientY - cardPress.y) > 5)) return false;
    var sel = window.getSelection ? window.getSelection() : null;
    if (sel && String(sel).trim() !== "") return false;
    return true;
  }

  function openCard(e, card) {
    var opener = card.querySelector("[data-pkp-open]");
    if (!opener) return;
    var url = opener.href || opener.getAttribute("data-pkp-open-url");
    if ((e.ctrlKey || e.metaKey || e.shiftKey) && url) {
      window.open(url, "_blank", "noopener");
      return;
    }
    opener.click();
  }

  if (!window.__pkpCardClicks && typeof document !== "undefined" && document.addEventListener) {
    window.__pkpCardClicks = true;
    // Popup titles are buttons. Intercept a modified click before LiveView
    // dispatches open_embed, and use the same URL as the navigable title.
    document.addEventListener("click", function (e) {
      if (!(e.ctrlKey || e.metaKey || e.shiftKey) || e.button !== 0) return;
      var title = e.target.closest && e.target.closest("button[data-pkp-open-url]");
      if (!title) return;
      e.preventDefault();
      e.stopPropagation();
      window.open(title.getAttribute("data-pkp-open-url"), "_blank", "noopener");
    }, true);
    document.addEventListener("pointerdown", function (e) {
      cardPress = { x: e.clientX, y: e.clientY };
    }, true);
    document.addEventListener("click", function (e) {
      if (e.button !== undefined && e.button !== 0) return;
      var t = e.target;
      if (!t || !t.closest) return;
      var chip = t.closest("[data-pkp-copy]");
      if (chip) {
        e.preventDefault();
        e.stopPropagation();
        copyRef(chip);
        return;
      }
      var card = t.closest("[data-pkp-card-open]");
      if (card && cardClickOpens(e, card)) openCard(e, card);
    });
  }

  window.PhoenixKitProjectsInternals.cardClickOpens = cardClickOpens;
  window.PhoenixKitProjectsInternals.copyRef = copyRef;

  window.PhoenixKitProjectsHooks = {
    PkpWide: Wide,
    PkpPop: Pop,
    PkpQuickTop: QuickTop,
    PkpOutline: Outline,
    PkpTitle: Title,
    PkpLinks: Links,
    PkpBoard: Board,
    PkpListDrag: ListDrag,
    PkpTabScroll: TabScroll,
    PkpTabStay: TabStay,
    PkpDrawerUrl: DrawerUrl,
    PkpUrlMirror: UrlMirror,
    PkpCalendarWorkday: CalendarWorkday,
    PkpZone: Zone,
    PkpFrameClose: FrameClose,
    PkpKeepStack: KeepStack,
    PkpCheckBoxes: CheckBoxes
  };
})();
