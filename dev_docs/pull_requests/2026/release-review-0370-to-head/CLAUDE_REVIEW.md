# Release review: 0.37.0 → head (Claude)

Not a PR folder. This reviews everything merged since the last Hex release,
`v0.37.0..7dae672`: PR #72 (edit pages named by their record, core's language
names in the tabs), which has a review of its own (`72-edit-page-headings/`),
and two lock upgrades (`ac2c4a9`, `7dae672`). The lock moved to core 3.12.0,
Leaf 0.15.0, comments 0.9.0, ai 0.33.0 and LiveView 1.2.16. The release also
raises the core floor from 3.11.0 to 3.12.0, as Dmitri asked, so the review
covers what that floor makes available and what it makes obsolete.

#72 was written against a core that was not released yet, so it asked for
both new pieces at run time. Core 3.12.0 shipped them on 2026-12-12. Most of
this review is that change of footing, plus what the libraries in the new
lock change for this module.

## Findings

| # | Severity | Where | Finding | Resolution |
|---|---|---|---|---|
| 1 | BUG - MEDIUM | `web/components/description_editor.ex` | Leaf 0.15 opens a slash menu on `/` in every editor by default (`chrome={:minimal}` excepted). In a description it offers Task list, Callout, Video, and by search superscript, subscript and spoiler. `RichText`, which draws a description on the page, draws none of them: a task list reads as bullets with a literal `[ ]`, a callout as a quote starting `[!NOTE]`, a video as a broken image, the rest as their marks. 0.37.0 was the release that made the page show what the editor wrote; this would have undone it for the menu's own entries. | `slash_menu={false}` on the one Leaf render. The editor is as it was on Leaf 0.14. Leaf's new table controls stay on: `RichText` draws tables. A test asserts both attributes. |
| 2 | IMPROVEMENT - MEDIUM | `language_names.ex`, `web/components/form_parts.ex` | `PhoenixKitProjects.LanguageNames` asked for `Languages.native_display_name/2` through `function_exported?` + `apply/3`, and `FormParts.native_tabs/2` kept a naming rule of its own for a core without it. Under the 3.12.0 floor both are dead, and the `apply/3` hid the call from the compiler and dialyzer. #72's review said the module was temporary. | The module and its test are gone. `native_tabs/1` calls core directly, and the fallback rule (`native_tab/2`, `base_code/1`, `strip_region/1`, `native_name/1`) is removed. The walk-through tests that name the tabs run on core's rule. |
| 3 | IMPROVEMENT - LOW | `notices.ex` | `Notices.quotes?/0` asked whether core draws a notification's quote block (`Notifications.Render.quote/1`). Core has had it since 3.7.0, two floors ago, and the tests still branched on it. | Removed. `with_quote/4` always writes the block, and the tests assert it. |
| 4 | IMPROVEMENT - LOW | `lib/phoenix_kit_projects.ex` | `js_sources/0` carried a note that core's behaviour does not declare the callback, and no `@impl`. Core declares it, and has since before this floor. The `notification_types/0` comment allowed for a core that does not know `gettext_backend:`. | `@impl PhoenixKit.Module` added, both notes removed, AGENTS.md updated. |
| 5 | IMPROVEMENT - LOW | `test/core_ui_api_conformance_test.exs` | An edit page's `page_heading` is an assign the admin layout reads. A core without it shows nothing and warns nowhere, which is the kind of gap this test exists for. | The test now asserts that core's `app_layout/1` declares `page_heading` and `page_heading_path`. |
| 6 | BUG - MEDIUM | `test/phoenix_kit_projects/web/assignment_form_defaults_test.exs` | The suite failed on the lock as it stood at `7dae672`: "no user-facing copy calls a task a template" found the word in the add-task form. It was `grid-template-columns`, in the inline `<style>` Leaf 0.15 renders: the test's `copy/1` took everything between tags as copy, a stylesheet included. No page wording changed. | `copy/1` drops `<style>` and `<script>` elements before it reads the text. |
| 7 | NITPICK | `mix.exs`, AGENTS.md, README.md, `web/csp.ex`, `description_editor.ex`, `leaf_csp_test.exs`, `dev_docs/guides/project-page.md` | Comments and docs named 3.11.0 as the floor, Leaf 0.14 as the oldest Leaf, and described the header "on a core without `page_heading`". | Updated to 3.12.0 and Leaf 0.15. The README's install line says `~> 0.38` (it said `~> 0.33`) and names the core requirement. |

## Checked and fine

- **The floors resolve together.** A scratch copy with every `phoenix_kit*`
  dep pinned to its floor resolved to core 3.12.0, Leaf 0.15.0, ai 0.28.0,
  staff 0.11.1, comments 0.5.0, entities 0.7.0, gantt 0.5.0 and calendar
  0.3.0, and compiled with `--warnings-as-errors`. So no floor of a sibling
  package excludes core 3.12.
- **Core's reset of `page_heading`.** Core clears it on every
  `handle_params` after the first. The four edit forms set it in `mount/3`
  and never patch (they have no `handle_params/3`, by the embedding rule),
  so it stays. #72's review reached the same answer from core's diff; it
  holds in the released code.
- **`native_display_name/2` and a tab map.** A tab has `:code` and `:name`
  and no `:native`, so core takes the native name from its catalogue, and
  the tab's own name for a code it does not know. The other tabs go in
  `alongside:`, so two variants on screen keep their regions.
- **Core's `data-confirm` dialog (3.12).** A plain `data-confirm` now opens
  core's dialog. Nothing in `lib/` or the JS uses `data-confirm`; the
  module's questions go through `ConfirmAction`.
- **Core's `datetime_input` / `time_input` (3.12).** They are new functions
  in a component module core imports into every LiveView. The module's own
  `TimeInput` does not clash: the tree compiles with warnings as errors.
- **`confirm_modal`'s default prompt line** is still in core 3.12, so
  `ConfirmAction`'s `prompt=""` is still needed.
- **Leaf 0.15's other changes.** The HTML tab is opt-in now; the editor
  renders `mode={:visual}` with the simple preset, which shows no mode
  switcher and no "⋮" menu. The hooks and events the module uses
  (`leaf_toolbar_action`, `upload_handler: :host`, `emit_events`,
  `data-leaf-sync-input`, `suggestions`, both nonces) are unchanged.
- **comments 0.9.0, ai 0.33.0.** Neither has a migration. ai 0.33 requires
  core 3.12, which a host on this release has. Both draw their own pages;
  nothing here calls what they removed.
- **Sessions (core 3.12, V239).** A session now expires 60 days after its
  last use. An embedded page rebuilds its viewer from
  `session["current_user_uuid"]`, never from a token, so nothing changes
  for it.

## Left as they are, on record

- **`Crumbs.edit_titles/2` keeps its own "Edit %{name}" and "Untitled".**
  Core has `PhoenixKitWeb.PageHeading.assign_edit/3` with the same words in
  core's catalogue. The module's are in its own backend, translated in its
  seven languages, and the drawer's `heading` needs the same string. Core's
  helper also takes a socket, and `edit_titles/2` returns assigns.
- **The slash menu could come back** once `RichText` draws task lists and
  callouts and the editor denies video. That is a feature of its own.
