# PR #72 review (Claude): Name edit pages by their record, and use core's language display names in the tabs

**Author:** Max Don (`mdon`). **Reviewed:** 2026-12-11, at `ca7c1f1`, merged onto `main` (`ac2c4a9`). The PR was open.

The PR moves the project, template, library-task and assignment edit pages to
the header convention of core PR #1105 (`page_heading` in the bar, "Edit
<name>" in the tab). It also asks core's `Languages.native_display_name/2` for
language names where core has it. #1105 is open too: neither `page_heading`
nor `native_display_name/2` is in core 3.11.0, the floor and the latest
release. Both were read in #1105's diff.

## Findings

| # | Severity | Where | Finding | Resolution |
|---|---|---|---|---|
| 1 | BUG - MEDIUM | `test/phoenix_kit_projects/web/breadcrumbs_test.exs` | The suite fails. `AssignmentFormLive` links the heading to the task's view page (`Paths.view_assignment/2`), and the test asserts that there is no link ("an assignment has no page of its own"). The PR says its integration tests did not run. | The code is right: the view page exists (`AssignmentViewLive`). The test now asserts that link. |
| 2 | IMPROVEMENT - MEDIUM | `dev_docs/guides/project-page.md`, `AGENTS.md` | The breadcrumb table and rules describe the old shape, and say `breadcrumbs_test.exs` pins every row. | Table, rules and the architecture list updated. |
| 3 | NITPICK | `web/crumbs.ex` `under_project/3` | Its `extra` crumbs argument lost its last two callers in this PR. | Removed; it is `under_project/2`. |

## Left as they are, on record

- **On core 3.11.0 the project and template edit pages lose a link.** The bar
  shows "Edit Kitchen" as plain text, and the crumb that led back to the
  project is gone. It returns, as the linked heading, with the core that
  ships #1105. Core's guide accepts this and says not to feature-detect.
- **`PhoenixKitProjects.LanguageNames` is temporary.** When the core floor
  reaches the release with `native_display_name/2`, it can go, with the
  fallback rule in `FormParts` (`native_tab/2`, `strip_region/1`).

## Checked and fine

- `native_display_name/2` takes what `native_tabs/2` passes: a tab map with
  `:code` and `:name`, and the tabs themselves as `:alongside`. It returns
  the plain name on a known code and the tab's own name on an unknown one.
- The runtime check goes through `apply/3`, so the 3.11.0 build has no
  "undefined function" warning.
- Core's reset of `page_heading` runs on every `handle_params` after the
  first. These forms set it in `mount/3` and never patch, so it stays.
- An embedded form clears `page_heading` and `page_heading_path` along with
  `page_title`, and `AssignmentFormLive` calls it again when it starts its
  next task.
- A sub-project row whose child is gone now reads "Untitled" instead of
  "Edit ".
- Catalogues: the 15,000-line diff is line references. The only message
  change is `Edit %{title}` dropped, and nothing uses it. No fuzzy entries.

## Gate

On the merge with the fixes, against the lock (core 3.11.0):

- `mix precommit` passes.
- `mix test` on PostgreSQL: 3,052 tests, 0 failures, nothing excluded.
- `mix gettext.extract --check-up-to-date` passes.

Against core #1105 at `7c85ca2` (through `PHOENIX_KIT_PATH`): the PR's three
test files pass, and a throwaway test of `native_tabs/1` on core's own naming
gave "English" alone, "English (US)" beside "English (UK)", "English (US)"
with "Always show the language region" on, and "Eesti". The admin header
itself was not looked at in a browser.

