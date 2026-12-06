# Release review: 0.36.0 → head (Claude)

Not a PR folder. This reviews everything merged since the last Hex release,
`v0.36.0..5f1ced0`: PR #71 (the Leaf editor's CSP nonces), which already has
two reviews of its own (`71-leaf-csp-nonces/`), and two lock upgrades
(`99f1a2f`, `5f1ced0`). The lock moved to core 3.11.0, Leaf 0.14.1, MDEx 0.15,
Ecto 3.15, staff 0.12.0, comments 0.8.0, entities 0.9.0 and ai 0.32.0. The
release also raises the core floor from 3.7.0 to 3.11.0, as Max asked, so the
review covers what that floor makes available and what it makes obsolete.

The lib change in #71 is two attributes and a moduledoc, and it was checked
again here. Most of this review is about the dependencies: what each release
between the old and new lock changes for this module. Before any change, the
full suite ran on the new lock against PostgreSQL in a scratch database:
3,033 tests, 0 failures, nothing excluded.

## Findings

| # | Severity | Where | Finding | Resolution |
|---|---|---|---|---|
| 1 | BUG - MEDIUM | `web/components/rich_text.ex` | Leaf 0.14 stores what its toolbar writes: `~~struck~~` (0.13 escaped it), tables, and an empty line as one extra newline (Leaf #17, #18). Its changelog warns that another renderer shows none of this. `RichText` rendered with plain MDEx, so a description showed a strike as literal tildes, a table as a paragraph of pipes, and lost every empty line the writer made. The editor showed all three, so the page and the editor disagreed. | It renders through `Leaf.Markdown.to_html/2` with the same options: hard breaks, `unsafe`, and the sanitiser with `class`/`style` stripped. The plain-text fast path now refuses `\n\n\n`, so an empty line goes to Leaf. Tables get borders and scroll sideways when wide. Tests in `rich_text_render_test.exs` cover strike, a lone tilde, tables, empty lines and the sanitiser. `description_editor_test.exs`'s parity test now compares against Leaf. |
| 2 | IMPROVEMENT - MEDIUM | `lib/phoenix_kit_projects.ex` `settings_tabs/0`, `web/projects_settings_live.ex` | Core 3.11 opens Settings on an overview with a search, fed by each settings tab's `metadata`. Without metadata, Projects appeared with only its permission's description ("Reach the Projects module…"), and none of its six tabs could be found by search. | The tab carries `description`, `keywords` and one `search` group per page tab. Every label is a msgid the page already shows, so all seven catalogues have it. `ProjectsSettingsLive` reads `?tab=` once at mount (it is embeddable, so it has no `handle_params/3`), so a search result opens that tab. An unknown id opens the first tab. `settings_tab_metadata_test.exs` pins both rules, and `projects_settings_live_test.exs` tests `?tab=`. |
| 3 | IMPROVEMENT - MEDIUM | `web/csp.ex` | `PhoenixKitWeb.CSP` shipped in core 3.10.0, inside the new floor, but every call still went through `Code.ensure_loaded?` + `function_exported?` + `apply/3`. That hid the calls from the compiler and dialyzer for no reason. | Each function is a plain call into core. The module stays as the one door the templates use, and the lint test looks for it. Its test no longer branches on core's support. |
| 4 | IMPROVEMENT - LOW | `web/components/assignee_faces.ex` | The fallback for a core without `<.person_chip>` (core 3.10.0) was dead code under the new floor. | Removed. Core's chip carries the same `pk-person-chip` class, so `assignee_chip_test.exs` still holds. |
| 5 | IMPROVEMENT - LOW | `test/.../leaf_csp_test.exs`, AGENTS.md | The Leaf nonce test skipped itself where core lacked `PhoenixKitWeb.CSP` or Leaf lacked `style_nonce`. Core 3.11 requires Leaf `~> 0.14`, so neither can be missing, and a skip there could only hide a regression. AGENTS.md still said this module "requires no Leaf version, so an older Leaf ignores the assign". | The skip is gone, and a test asserts that the installed Leaf declares both nonce attributes. AGENTS.md's CSP section, its Depends-on line and the editor's comment now describe the 3.11 floor. The `data-pk-*` note no longer claims that core has no listener for that prefix: it has one, without a print action. |

## Checked and fine

- **Core's paste-to-upload (3.11).** It uploads clipboard files into any
  visible `phx-drop-target`. The task form's files zone is one, so a
  screenshot pasted in the form outside the editor now attaches to the task.
  That is the intended behaviour. A paste into the Leaf editor stays in the
  editor (contenteditable is skipped), and the outline, quick-add and title
  inputs are text fields or contenteditable, so their own paste handlers are
  untouched. Core picks no zone while two inputs compete, and in a dialog it
  only picks zones inside the dialog.
- **Ecto 3.15's `validate_length/3`** counts code points by default. Every
  `max:` in the schemas bounds a `varchar`/`text` column, which Postgres
  counts in code points too, so the change brings the two into agreement.
  The `min: 1` checks are unaffected.
- **Comments 0.8.0.** `on_comment_published/3` now fires on a comment's
  first publication by any path. `CommentNotices` delegates it to
  `on_comment_created/3`, which is what the new contract wants. DOM ids now
  come from the component id, not its CID, which fixes a clash between the
  page's thread and a popup's. No call here uses `update_comment/3`.
- **AI 0.32.0** needs its V7 migration before the new code runs. That is the
  host's `mix phoenix_kit.update` (the requirement here stays `~> 0.28`), and
  the CHANGELOG says so for hosts that move the lock with this release.
- **Staff 0.12.0** needs core 3.11.0, which the new floor matches. The staff
  floor stays 0.11.1, and `WITHOUT_STAFF=1` compiles.
- **Entities 0.9.0** (migration V3, field indexes) changes nothing this
  module calls.
- **PR #71** as merged: the `|| ""` on `script_nonce` (Leaf's attr is a
  string), the single render site, the nested-session chain, and the
  month-boundary fixture in `overview_live_test.exs`.

## Gate

See `FOLLOW_UP.md`.
