# PR 71 follow-up

Fixed the routed HTTP-response assertion, the adjacent-attribute check and the month-boundary fixture. The embedding guide now covers Leaf's use of both nonces in a nested form.

All 3,033 Elixir tests passed against PostgreSQL with seed 136397 and one concurrent case. The first run with 32 concurrent cases timed out writing the shared settings fixture. All 43 JavaScript tests and the warnings-as-errors compile with Staff excluded passed.

A Chromium smoke test loaded the rendered description editor under separate nonce-based script and style policies. Leaf's bundle-check script ran, the loading stylesheet exposed its CSS rules, and the browser emitted zero CSP violations.

The full `mix precommit` gate passed, including Hex audit, strict Credo and Dialyzer.

## Vibe's post-merge pass (2026-12-01)

Reviewed the head merge against the producing code (`VIBE_REVIEW.md`). One
gap fixed: the Leaf-render guard in `csp_inline_tags_test.exs` now tolerates
whitespace in `module = { Leaf }` and in spaced attribute syntax, so a
reformatted render cannot slip past the nonce check; pattern tests pin the
spaced forms. Everything else in the PR verified as written (the `|| ""` on
`script_nonce`, the single render site, the nested-session nonce chain, the
month-boundary fixture).

Gate after Vibe's guard fix: `mix precommit` passed (format, compile
--warnings-as-errors, deps.unlock --check-unused, hex.audit, credo --strict,
dialyzer — 8 errors all in `.dialyzer_ignore.exs`, 0 unnecessary skips).
Full `mix test`: 3033 tests, 7 failures, all reproduced green in isolation
(six `query_canceled` under full-suite load in files the change does not
touch, one slider-audit coalescing timing in `projects_settings_live_test.exs`)
— load flakes, not regressions. The touched files: `csp_inline_tags_test.exs`
12/12, `leaf_csp_test.exs` 5/5 (none skipped), `overview_live_test.exs` 35/35,
`node --test test/js/*.test.cjs` 43/43.
