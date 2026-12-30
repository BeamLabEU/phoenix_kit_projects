# PR #78 review — Vibe (Mistral), post-merge pass

**Reviewer:** Mistral Vibe · **Date:** 2026-12-30
**Scope:** the merge `78f2fa2a` (PR #78 "Fix guide review findings: wording and
the system checks host contract") plus the main-side commit `3f7757c2` (the
API's `project_archived` refusal saying "unarchive"), reviewed against the
producing code at HEAD, not just the diff.

**Scope note.** PRs #73–#77 (merged 2026-12-26…28) are not re-reviewed here:
they were all inside the tree my 0.39.0 release review
(`dev_docs/release_reviews/0.39.0/MISTRAL_REVIEW.md`, 2026-12-28) read in
context, and `b5e6e81c` is the commit of exactly the fixes that review
verified; `eb608736` (the 0.39.0 release prep) was in that review's scope too.
PR #78 is the only merged PR no review of mine covered — confirmed with the
maintainer. The `elixir:*` thinking skills the pr-review skill asks for are not
installed in this environment; the LiveView/OTP scrutiny was applied directly.

**Verdict:** sound PR; two small findings, both fixed in this pass (below). The
wording unification ("restore" → "unarchive") is consistent everywhere it
should be, the moved host contract is accurate, and the gettext refresh is
clean in all seven locales.

## Findings

### BUG - MEDIUM (fixed): the new hint paragraph's bare DOM id in an embeddable form

`AssignmentFormLive` added `<p :if={@kind == "task" and not @order?}
id="optional-needs-order">` — a bare static id. The LV is in `@embeddable_lvs`
(`Web.Helpers`), and the form's own mount comment states the rule: "This form
can be stacked (`PopupHostLive`, a host's two frames): the ids other elements
point at carry the record, or this mount's own key for a task not saved yet
(`dom_key/1`)" — every other id in the template carries `@dom`
(`assignment-#{@dom}-pane-task`, `assignment-zone-#{@dom}`, …). Two stacked
copies render duplicate `optional-needs-order` ids, and the test selector bound
to the first copy. AGENTS.md lists exactly this class as a landmine ("a static
id silently breaks the dialog hook and label `for=` wiring of the second
copy").

Fixed: `id={"optional-needs-order-#{@dom}"}` (the render clause goes through
`prepare_task_render/1`, which assigns `:dom`), and `optional_step_test.exs`
now asserts `#optional-needs-order-#{a.uuid}` (an edit mount's `@dom` is the
assignment's uuid). No JS hook or other code references the id (grepped `lib/`,
`test/`, `priv/static/`, `dev_docs/`).

### NITPICK (fixed): `unarchive_project/1`'s `@doc` still said "Restores"

`Projects.unarchive_project/1` carried `@doc "Restores an archived project by
clearing `archived_at`."` while the PR unified every user-facing string to
"unarchive" (the menu item, the page refusals, the API's 403). Generated docs
are user-facing for host developers. Fixed: "Unarchives the project by clearing
`archived_at`, reversing `archive_project/1`." Internal identifiers
(`can_write_restored`, `ext_tab_can_write_restored`) are extension-contract
keys and correctly left alone; two internal code comments still say "restored"
(`project_show_live.ex:8287`, `project_events_live.ex:337`) — left, not
user-facing.

## Verified against the producing code (no finding)

- **The moved host contract is accurate.** Every claim in the new
  `CheckCatalog` moduledoc "Host contract" section checks out against the code:
  `@types [:integer]` (the only param type), `@ask_timeout 3_000` and
  `Task.Supervisor.async_nolink(PhoenixKitProjects.AskSupervisor, …)` (3 s per
  batch, in a task of AskSupervisor), `children/0` returning AskSupervisor and
  SignalSupervisor, the hint code `@hint_format ~r/\A[a-z0-9_]+\z/` +
  `@hint_max 64`, and "Settings → Checks appears once at least one is declared"
  matching `ProjectsSettingsLive`'s `checks? = CheckCatalog.declared?()` gate.
- **Gettext is clean.** All six new/changed msgids are in `default.pot` and
  translated in all seven locales (de, es, et, fr, it, pl, ru) — plural forms
  filled, including the three-form pl/ru; zero `#, fuzzy`, zero empty msgstr.
  No old msgid ("Restore it…", "Back on", "Time on the project") is still
  referenced in `lib/`. The German "Noch" countdown wording is dropped (that
  fix was sitting uncommitted in the working tree; see below).
- **Wording unification is complete.** No user-facing "restore" of an archived
  project remains in `lib/`; the API's 403 `project_archived` (json.ex +
  docs.ex, commit `3f7757c2`) says "unarchives", and `llms.txt`/`openapi.json`
  are generated at runtime from `Docs` (`DocsController`), so no checked-in
  artifact needed regenerating. `dev_docs/guides/api.md` and CHANGELOG have no
  stale "restore" for archived projects.
- **`QuickDone.window_ms/0`** reads the same app env as the private `window/0`
  the timer uses; `HeldDone` rounds up (`div(ms + 999, 1000)`) and clamps to
  ≥ 1, so the hint never says 0. Both `held_done` call sites pass namespaced
  ids (`row-held-#{@dom}`, `my-step-held-#{a.uuid}`), so the new `-window`
  suffix id inherits the namespacing.
- **The note and the checkbox are exact complements** (`@kind == "task"` with
  `@order?` / `not @order?`; both assigns pre-date the PR and are set on every
  mount path via `assign_fx/1`), and the forged-box guard at
  `assignment_form_live.ex:4994` drops `optional` from the params where the
  order does not act — pinned by `optional_step_test.exs`.
- **`mix.lock`**: mint 1.12.1 → 1.12.2 (EEF-CVE-2026-155482) and nothing else.

## On record, not changed

- **`window_ms/0`'s `@spec pos_integer()`** vs the env-configurable value: a
  host setting `quick_done_window_ms: 0` would violate the spec (the timer
  would fire at once). Test-only config today; the display clamps. Left —
  tightening it is over-engineering for a knob only the tests turn.
- **The hint gives the whole window, not what is left** (also on record in
  `CLAUDE_REVIEW.md`): a page that learns of a hold four seconds in still says
  "6 seconds to undo", statically. A true remaining-time label needs the due
  time in the `:held` payload plus a tick — over-engineering for a 6 s window;
  a too-late Undo already says so (`HeldDone.too_late_text/2`).
- **`children/0` also returns `DoneSupervisor`**; the moduledoc names only the
  two asking supervisors. Contextually fine (the section is about being asked).
- **Pre-existing bare ids** `assignment-form-header` / `assignment-form-title`
  in the same render predate this PR; out of its scope, noted for the
  maintainer.

## Leftover working-tree changes committed with this pass

The earlier #78 session left three files uncommitted (written at the merge
second, 18:53:52): the `AGENTS.md` menu-item wording sync, the German "Noch"
drop in `de.po`, and an untracked `FOLLOW_UP.md` whose table claimed both fixes
landed "with the merge". Per the maintainer's decision they are committed here
together with this review; the `FOLLOW_UP.md` wording is corrected to say the
fixes landed in this commit, and two rows were added for this pass's findings.

## Gate

- `mix format --check-formatted`: clean.
- `mix test` (PostgreSQL, this repo's test DB): **4758 tests, 0 failures** —
  includes the updated `optional_step_test.exs` asserting the namespaced id.
- `mix precommit`: **passed** — format, `compile --force --warnings-as-errors`,
  `deps.unlock --check-unused`, `mix hex.audit` (green now that the lock carries
  mint 1.12.2), `credo --strict` (603 files), dialyzer (8 errors, all skipped
  via `.dialyzer_ignore.exs`, 0 unnecessary skips).
- JS tests not run: this pass touches no JS and PR #78 touched none.
