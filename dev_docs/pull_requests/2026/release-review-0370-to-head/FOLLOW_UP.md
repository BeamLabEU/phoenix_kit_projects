# Release review 0.37.0 → head: follow-up

Not a PR folder. This records how the findings in `CLAUDE_REVIEW.md` beside
it were resolved.

Findings 1–7 were fixed in the release commit for 0.38.0, together with the
core floor raise to `>= 3.12.0 and < 4.0.0`.

## Tests

- **`description_editor_test.exs`**: the editor renders
  `data-leaf-slash-menu="false"` and `data-leaf-table-controls="true"`.
- **`consistency_walkthrough_test.exs`**: the language-tab tests run on
  core's naming (there is no other now), and a value that is not a list of
  tabs is left alone.
- **`language_names_test.exs`**: removed with the module. Its stand-in
  cores tested a choice the floor no longer leaves open.
- **`assignee_admission_test.exs`**: the quote block is asserted without
  the `quotes?/0` branch.
- **`assignment_form_defaults_test.exs`**: `copy/1` ignores `<style>` and
  `<script>` elements.
- **`core_pin_conformance_test.exs`**: admits 3.12.0 and later 3.x, and
  rejects 3.11.0 and 3.11.9 with everything older.
- **`core_ui_api_conformance_test.exs`**: core's `app_layout/1` declares
  `page_heading` and `page_heading_path`.

## Gate

- **Suite, first run** (the changes above without finding 6's fix):
  3,048 tests, 1 failure (finding 6), nothing excluded. PostgreSQL, scratch
  database built by the test helper (core V239, this chain V30).
- **Suite, final tree:** 3,048 tests, 0 failures, nothing excluded.
  Same database, same settings.
- **JS tests:** `node --test test/js/*.test.cjs` gives 43 passing.
- **`mix precommit`:** passes. That covers format, compile
  `--warnings-as-errors`, `deps.unlock --check-unused`, `hex.audit`,
  `credo --strict` and dialyzer: 8 errors, all in `.dialyzer_ignore.exs`,
  0 unnecessary skips.
- **Floors:** a scratch copy with each `phoenix_kit*` dep pinned to its
  floor (core 3.12.0, ai 0.28.0, staff 0.11.1, comments 0.5.0, entities
  0.7.0, gantt 0.5.0, calendar 0.3.0; Leaf resolved to 0.15.0) compiles
  with `MIX_ENV=test mix compile --warnings-as-errors`.
- **Staff-less compile:** `WITHOUT_STAFF=1 mix compile --force
  --warnings-as-errors` passes in the same scratch copy, so the real lock
  was left alone.
- **Catalogues:** `mix gettext.extract` and `mix gettext.merge priv/gettext
  --no-fuzzy` changed line references only: 0 new, 0 removed, 0 fuzzy in
  every language. `mix gettext.extract --check-up-to-date` passes.

## Not done

- The admin header and the editor were not looked at in a browser. The
  header's `page_heading` and the tab names are asserted through the test
  layout and core's functions.

## Recheck before publishing (Claude, 2026-12-13)

`CODEX_REVIEW.md` beside this file added six findings on top of the ones
above, all fixed in `ee669a3`. That commit was read change by change and
the gate was run again on it:

- **Suite:** 3,054 tests, 0 failures, nothing excluded, with
  `--warnings-as-errors`. PostgreSQL, a fresh scratch database.
- **JS tests:** 43 passing.
- **`mix precommit`:** passes (dialyzer: 8 errors, all ignored, 0
  unnecessary skips). `mix gettext.extract --check-up-to-date` passes.
- **Floors and staff-less compile:** both pass with `--force` in a scratch
  copy pinned to the floors.

The changelog entry is dated 2026-12-13, the day of the release.
