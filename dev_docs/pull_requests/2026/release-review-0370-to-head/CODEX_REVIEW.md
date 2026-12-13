# 0.38.0 release recheck

This release review covers PR #72, the dependency upgrades since
`v0.37.0`, and the pending 0.38.0 changes on top of `7dae672`.

| Severity | Finding | Fix and verification |
|---|---|---|
| BUG - MEDIUM | The edit heading of a nested template used its project key and opened the Projects route. | `Paths.project/1` sends a template record to its template URL. The breadcrumb tests cover both kinds of child, plus a translated project heading. |
| BUG - MEDIUM | Leaf saved column alignment correctly, but the page forced every table header to the left. | `RichText` now applies the default only to headers without an alignment. Checked the rendered component in Chromium with Tailwind 4.3.3. Centered and right-aligned headers now match their cells. |
| IMPROVEMENT - MEDIUM | With the settings cache offline, five regional tabs caused ten SQL statements each time the form validated. | LiveView tracks the tab labels separately from field changes. The region preference is read once per list. In the isolated LiveView, editing a field took zero statements with two or five tabs. |
| IMPROVEMENT - MEDIUM | The widget catalog loaded the same project list three times. | All three selectors share the field for one catalog build. `BatchedReadsTest` compares the catalog's query count with a single options lookup and checks the choices. |
| NITPICK | A name with surrounding spaces kept them in the edit titles. | `Values.presence/1` trims the display name and preserves the translated blank-name fallback. |
| NITPICK | The suite emitted 15 Elixir compiler warnings. | Removed unused bindings, aliases, a module attribute and unused defaults from test helpers. |

## Remaining limit

Core 3.12 checks the enabled languages for each regional name when region
collapsing is on. With the settings cache unavailable, the initial render
of five regional tabs still made six reads in the test environment.
Eliminating those reads while keeping core's naming rules would require
core to accept the enabled languages as a batch.

## Release checks

- All 3,054 tests passed across six PostgreSQL partitions with compiler
  warnings treated as errors. All 43 JavaScript tests passed.
- The production build reported 0.38.0 and migration V30. All four
  JavaScript sources resolved. A stale PhoenixKit build in the scratch
  copy cleared after `MIX_ENV=prod mix deps.compile phoenix_kit`.
- The minimum dependency versions compiled and passed 113 focused tests.
  The separate `WITHOUT_STAFF=1` compile passed.
- Chromium showed the expected link, accessible name and tab title in
  an isolated render of core's admin layout with project edit assigns.
- `mix precommit` passed, including Hex audit and Dialyzer with the eight
  existing exclusions. ExDoc built with warnings as errors. Gettext
  extraction changed source references only in all seven locales.
- Hex metadata listed 220 tracked files, including both Projects bundles.
  No files from the runtime storage bucket appeared.
