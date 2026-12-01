# PR 71 review — Vibe (Mistral), post-merge pass

Scope: the head merge `fea12a8` (PR #71 "Fix the Leaf editor rendering without
the page's CSP nonce" + the `daaf09f` follow-up): `DescriptionEditor`'s
`script_nonce` / `style_nonce`, `Web.CSP`'s moduledoc, the source guard in
`csp_inline_tags_test.exs`, the runtime proof in `leaf_csp_test.exs`, the
month-boundary fix in `overview_live_test.exs`, and the AGENTS.md / embedding.md
wording. Codex's own review (`CODEX_REVIEW.md`) and its follow-up are not
repeated here.

## What I verified against the producing code (no finding)

- **The `|| ""` asymmetry on `script_nonce` is safe.** Leaf 0.13.7's
  `bundle_check_script_tag/1` html-escapes the nonce and `Phoenix.HTML.html_escape(nil)`
  answers `{:safe, ""}`, the loading `<style>` uses `@style_nonce || @script_nonce`,
  and `strict_styles` treats `nil` and `""` alike — so on a core without CSP
  support both tags render `nonce=""` and the editor keeps its inline `style`
  attributes, which the "without a nonce" test pins, while a nonced page gets
  each nonce on its own tag plus `data-leaf-style`, which the four "with the
  host's nonces" tests pin (first render, routed dead + connected, popup root
  view, stacked frame). Left as written.
- **One Leaf render site.** `grep` finds exactly `description_editor.ex:301`;
  every description / reopen reason / event text goes through it. The
  `<.live_component module={Leaf}>` form is the right one: LiveComponent
  assigns are not validated, so an older Leaf takes `style_nonce` through
  silently, while the function-component form warns under
  `--warnings-as-errors` — as AGENTS.md says.
- **The nonce chain holds.** Core keeps nonces in the process dictionary;
  the dead render gets them from the live-session key via `on_mount` (the test
  inits the session by hand because the test router has none of core's
  pipeline), nested views get them through `nested_session/1` at each
  `live_render` (`popup_host_live.ex:945/952`), and the stacked-frame test
  proves the last hop. `Web.CSP`'s feature detection (`function_exported?`
  against the published core floor) matches how the rest of the module calls
  newer core APIs.
- **The month-boundary fix is deterministic.**
  `Date.beginning_of_month(today) |> Date.add(-3)` always lands in the previous
  month, which is exactly where the single "Previous month" click looks.

## Findings

- **IMPROVEMENT - MEDIUM (fixed).** The Leaf-render guard was blind to
  whitespace: `leaf_renders` filtered on `~r/\smodule=\{Leaf\}/` and
  `leaf_mentions` counted `module=\{Leaf\}` exactly, so a future render written
  `module = { Leaf }` would be counted as neither — 0 mentions, 0 renders, the
  `mentions == length(renders)` assertion still green — and could ship without
  either nonce. Both patterns are now whitespace-tolerant
  (`module\s*=\s*\{\s*Leaf\s*\}`), `both_nonces?` accepts spaced attribute syntax
  (`script_nonce = {…}`), and the pattern tests cover the spaced render
  (read as a render, flagged when nonceless, accepted when nonced) so the
  guard cannot be bypassed by reformatting alone.

- **NITPICK (not fixed).** `leaf_csp_test.exs` keys on Leaf's hook name
  (`[phx-hook='Leaf']`) and introspects `Leaf.__components__()` for the skip;
  a Leaf upgrade that renames either fails loudly rather than silently, which
  is the acceptable direction. Left alone.

## Gate

Targeted: `csp_inline_tags_test.exs` (12), `leaf_csp_test.exs` (5, none skipped
— the locked core has `PhoenixKitWeb.CSP`, Leaf 0.13.7 has `style_nonce`),
`overview_live_test.exs` (35), `node --test test/js/*.test.cjs` (43) — all green
before and after the guard fix. Full `mix test` and `mix precommit` results are
in `FOLLOW_UP.md`.
