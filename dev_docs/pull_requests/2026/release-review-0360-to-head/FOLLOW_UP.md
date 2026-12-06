# Release review 0.36.0 → head: follow-up

Not a PR folder. This records how the findings in `CLAUDE_REVIEW.md` beside
it were resolved.

Findings 1–5 were fixed in the release commit for 0.37.0, together with the
core floor raise to `>= 3.11.0 and < 4.0.0`.

## Tests

- **`rich_text_render_test.exs`** (new): strike, a lone tilde, a table with
  column alignment, empty lines against a plain blank line, the plain fast
  path, and the sanitiser in front of Leaf's renderer.
- **`description_editor_test.exs`**: the plain fast path is compared with
  `Leaf.Markdown.to_html/2`. Empty lines, strikes and tables are on the
  "goes through the renderer" list.
- **`settings_tab_metadata_test.exs`** (new): every overview label and the
  description are msgids in `default.pot`, and every `:tab` is a tab the page
  has.
- **`projects_settings_live_test.exs`**: `?tab=timeline` opens the Timeline
  tab, and an unknown or missing `?tab=` opens the first.
- **`leaf_csp_test.exs`**: never skipped. A new test asserts that the
  installed Leaf declares `style_nonce` and `script_nonce`.
- **`csp_inline_tags_test.exs`**: the nonce test runs unconditionally.
- **`core_pin_conformance_test.exs`**: admits 3.11.0 and later 3.x, and
  rejects 3.7.0, 3.10.0 and 3.10.9.

## Gate

- **Suite, before the changes** (HEAD `5f1ced0`, lock at core 3.11.0): 3,033
  tests, 0 failures, nothing excluded. PostgreSQL, scratch database.
- **Suite, after the changes:** 3,043 tests, 0 failures, nothing excluded
  (the 10 new tests above). Same database, same settings.
- **JS tests:** `node --test test/js/*.test.cjs` gives 43 passing.
- **`mix precommit`:** passes. That covers format, compile
  `--warnings-as-errors`, `deps.unlock --check-unused`, `hex.audit`,
  `credo --strict` and dialyzer: 8 errors, all in `.dialyzer_ignore.exs`,
  0 unnecessary skips.
- **Staff-less compile:** `WITHOUT_STAFF=1 mix compile --warnings-as-errors`
  passes in a scratch copy, so the real lock was left alone.
- **Dependency floors:** a scratch copy pinned to core 3.11.0, ai 0.28.0,
  staff 0.11.1, comments 0.5.0, entities 0.7.0, gantt 0.5.0 and calendar
  0.3.0 compiled with `--warnings-as-errors`. Leaf resolved to 0.14.1, the
  first published 0.14. On those floors, the touched test files ran 66 tests
  with 0 failures.
