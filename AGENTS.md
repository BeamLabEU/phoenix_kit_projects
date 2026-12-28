# AGENTS.md

Guidance for AI agents working on `phoenix_kit_projects`.

## Overview

A PhoenixKit plugin module for project and task management. It implements the
`PhoenixKit.Module` behaviour and provides a reusable task library, projects
that pull tasks in as assignments (with team/department/person assignees),
dependency chains within a project, sub-projects, workflow statuses, a
per-project extension hub (files, whiteboards, events, discussions, a public
portal), dashboard widgets and a public issue portal.

- **Depends on:** `phoenix_kit` `>= 3.14.1 and < 4.0.0` (Hex — floor 3.14.1,
  the core this module is built and tested against. It carries the admin
  header's `page_heading` (`Web.Crumbs.edit_titles/2`),
  `Languages.native_display_name/2` (the language tabs) and Leaf 0.15 (3.12.0; 0.17 since 3.14), `PeoplePicker`
  (3.7.0), `PhoenixKitWeb.CSP` and `<.person_chip>` (3.10.0), the Settings
  overview reading `settings_tabs/0`'s `metadata` and `Leaf.Markdown.to_html/2`
  (3.11.0), all called with no fallback. Never set a floor below the version
  that ships what the code calls; the compound form keeps the ceiling open across later 3.x
  minors and `core_pin_conformance_test.exs` guards it),
  `phoenix_kit_ai` `~> 0.28` (hard — the AI-translation pipeline),
  `phoenix_kit_comments` `~> 0.5` (hard — `ProjectShowLive` does
  `use PhoenixKitComments.Embed`), `phoenix_kit_staff` `>= 0.11.1 and < 1.0.0` (hard since the module-table-ownership
  work — this chain's foreign keys point at staff's tables, so staff's chain
  must run first; 0.11.1 is the release whose `up/1` never lowers its marker,
  which a host's older staff migration file would otherwise do after this
  chain has run; code still reads staff data only through
  `PhoenixKitProjects.People`), `phoenix_kit_entities` `~> 0.7` (hard for the
  same reason — the workflow-status catalog; `Statuses.available?/0` still
  gates every call), plus `phoenix_live_gantt` `~> 0.5`
  (Timeline; 0.5 for the `style_nonce` attr) and `phoenix_live_calendar` `~> 0.3` (Calendar).
- **Consumed by:** `phoenix_kit_dashboards` discovers `phoenix_kit_widgets/0`
  duck-typed (one-way — projects has no dependency on it). `phoenix_kit_ai`
  calls `handle_ai_usage/1` the same way. Core consumes `resource_links/0`,
  `notification_types/0`, `before_user_delete/1`, `migrate_legacy/0`,
  `css_sources/0` and `js_sources/0`.
- **Admin surface:** one `Projects` tab whose **landing page is the project
  list** (`/admin/projects`), with subtabs Projects, Templates, Tasks and
  Overview (last), plus hidden subtabs for every project/task/template/
  assignment page. A settings tab at `/admin/settings/projects`
  (`settings_tabs/0`; its `metadata` lists the page's tabs for core's Settings
  overview and search, each label a msgid the page shows, each `:tab` an id
  `ProjectsSettingsLive` reads from `?tab=` at mount —
  `settings_tab_metadata_test.exs` pins both), a user-dashboard tab `My Projects` at
  `/dashboard/projects` (`user_dashboard_tabs/0`, membership-gated, no admin
  permission), and the public portal at `/portal/:slug` (`route_module/0`).
- **Module key** `"projects"`; settings prefix `projects_`.

## What this module does NOT do

- **No tenant scoping on PubSub topics** — `projects:all` / `projects:tasks` /
  `projects:templates` fan out to every subscriber. Per-tenant scoping is a
  framework-wide gap (no other feature module partitions PubSub by tenant
  either); the right shape is to thread an org/tenant key through every topic
  when core grows that capability. The per-project topic
  (`projects:project:<uuid>`) is already safe — you need the UUID to subscribe.
- **No `handle_params/3` on `ProjectShowLive`** — initial DB reads happen at
  the tail of `mount/3`. LiveView refuses to mount any LV exporting
  `handle_params/3` outside a router live route, which blocks embedding via
  `live_render`. The same constraint applies to any sibling LV that must be
  embeddable: drop `handle_params/3` and move its body into the mount tail.
- **No event-debounce / minimal-delta on `OverviewLive`'s `handle_info`** —
  every `{:projects, _, _}` broadcast triggers a full dashboard reload.
  `TimeLive` is the same, and also reloads on its minute tick while the
  range holds today (about twenty reads per viewer per minute); the tick
  could recompute the live bars in memory instead.
- **No status-helper extraction** — `status_color/1` / `status_badge_class/1` /
  `status_label/1` are duplicated between `OverviewLive` and `ProjectShowLive`.
  Cosmetic; extract when a third call site appears.
- **No HTTP boundary** — the context calls only PostgreSQL via Ecto and reads
  core's settings; no `Req.get` / `:httpc.request` / external service. So no
  SSRF guard and no `Req.Test`-via-app-config stub pattern.
- **No HTTP backend for translations** — they live in this repo's
  `priv/gettext/` and in core's for the shared strings (see Conventions →
  Gettext).
- **No Errors module for HTTP error shapes** — `Errors.message/1` covers
  the context's own reasons (a record not found, why a block cannot be
  inserted, …) plus a generic fallback. Add a branch when a context function introduces a new
  `{:error, atom}` shape.
- **No direct `PhoenixKitStaff.*` calls** — the People doorway is the only
  sanctioned path (see Conventions).
- **No plain-POST fallback for the public portal** — `/portal/:slug/report` is
  a `live` route, so submitting needs JS. A real no-JS fallback means a
  controller action doing its own honeypot / fill-time / rate-limit pass, i.e.
  a second abuse-exposed entry point; build it deliberately or not at all.

## Commands

```bash
mix deps.get
createdb phoenix_kit_projects_test          # once; DB-backed tests are tagged :integration and auto-skip without it
mix test
mix precommit                # compile --warnings-as-errors + format + credo --strict + dialyzer; run before every commit
```

`phoenix_kit*` deps resolve from Hex. To run against a local checkout, export
`<APP>_PATH` (the dep's app name upper-cased plus `_PATH`); `pk_dep/3` in
`mix.exs` swaps the Hex pin for a `path:` dep at resolve time. Unset means the
Hex pin, so `mix hex.publish` is unaffected. Run `mix deps.get` with the var
exported before the first `mix test` (a stale lock aborts on the optional
`igniter` dep), and never commit a hand-edited `path:` tuple.

```bash
PHOENIX_KIT_PATH=../phoenix_kit mix deps.get && PHOENIX_KIT_PATH=../phoenix_kit mix test
PHOENIX_KIT_AI_PATH=../phoenix_kit_ai mix test
PHOENIX_KIT_STAFF_PATH=../phoenix_kit_staff mix test
PHOENIX_KIT_COMMENTS_PATH=../phoenix_kit_comments mix test
PHOENIX_KIT_ENTITIES_PATH=../phoenix_kit_entities mix test
PHOENIX_LIVE_GANTT_PATH=../phoenix_live_gantt mix test
PHOENIX_LIVE_CALENDAR_PATH=../phoenix_live_calendar mix test
```

Staff is a hard dependency now, but the code keeps the People seam, and its compile gate must stay green:

```bash
WITHOUT_STAFF=1 mix deps.get && WITHOUT_STAFF=1 mix compile --warnings-as-errors
```

`WITHOUT_STAFF=1` makes `pk_dep/3` drop the dep entirely, so a stray
`PhoenixKitStaff.*` reference fails the compile. `optional: true` governs a
consumer's dependency closure only — it does not remove the dep from this
package's own build, which is how two direct references to staff schemas once
got in and broke group grants on staff-less installs. The contract and
functional proofs live in
`test/phoenix_kit_projects/integration/people_seam_test.exs`.

Repo-local aliases:

- `mix quality` — `format` + `credo --strict` + `dialyzer` (applies formatting).
- `mix quality.ci` — `format --check-formatted` + `credo --strict` + `dialyzer`: it CHECKS formatting rather than applying it, so run `mix format` first.
- `mix test.reset` — drops the test database and recreates it.
- `mix test.setup` — `ecto.create` on the test repo, the alias equivalent of `createdb`.

## Conventions

- **Module key / tab ids / URL segments.** Module key `"projects"`; tab ids are
  `:admin_projects*`, `:dashboard_projects`, `:admin_settings_projects`;
  settings keys are prefixed `projects_`. URL segments are lowercase words;
  a multi-word segment uses hyphens.
- **Paths**: `PhoenixKitProjects.Paths.*` only — never hardcode an admin path.
- **Routing**: admin, user-dashboard and settings routes are auto-generated
  from `admin_tabs/0` / `user_dashboard_tabs/0` / `settings_tabs/0` via each
  tab's `live_view:`. `route_module/0` (`Web.Routes.generate/1`) adds ONLY the
  public portal, spliced at router top level before the `/:locale` public
  surface, so its path uses a literal first segment (`/portal/...`) and carries
  no locale segment. Never hand-register a plugin route in a host router.
  **Declaration order is route order**: literal siblings and the legacy
  redirects come before `projects/:id`, `new` before `:id`, and the
  `projects/:id/:tab` extension catch-all is declared LAST; `landing_test.exs`
  pins it.
- **LiveView layout**: `use PhoenixKitWeb, :live_view` (from
  `phoenix_kit_web.ex`) injects `layout: PhoenixKit.LayoutConfig.get_layout()`
  automatically. Do NOT wrap templates in
  `<PhoenixKitWeb.Components.LayoutWrapper.app_layout>` — that wrapper is for
  LiveViews served outside the admin live_session, and no LV here uses it.
- **JS hooks** ship as prebuilt bundles declared by `js_sources/0` under a
  namespaced global (`PhoenixLiveGanttHooks`, `PhoenixLiveCalendarHooks`),
  which core's `:phoenix_kit_js_sources` compiler wires into the host. Never
  register a hook from an inline `<script>` — morphdom does not execute
  inserted script tags, so the hook vanishes on LiveView navigation.
  `js_sources/0` is a callback of core's behaviour and carries
  `@impl PhoenixKit.Module`.
  `css_sources/0` names `:phoenix_live_gantt` and `:phoenix_live_calendar` too,
  so the host's Tailwind scans their classes with no manual `@source`.
- **`enabled?/0` rescues and catches `:exit`, returning `false`**, so missing
  settings tables can't crash module discovery.
- **Activity logging** goes through the `PhoenixKitProjects.Activity` wrapper
  and happens at the **LiveView layer**, never inside `PhoenixKitProjects.Projects`.
  LiveViews read the actor with `Activity.actor_uuid/1` (core's
  `PhoenixKitWeb.Actor`: the scope first, then the bare current user) and
  know the user's intent; contexts stay pure, returning
  `{:ok, record} | {:error, changeset}`. Core's `PhoenixKit.Activity.log/3`
  never raises — logging never crashes a mutation.
  Activity metadata captures the **primary** column value
  (`metadata.name = project.name`), not the localized one: audit trails are
  locale-agnostic.
  - In an embedded (`:not_mounted_at_router`) mount core's
    `:phoenix_kit_ensure_admin` `on_mount` never runs, so the actor comes from
    `WebHelpers.assign_embed_user/2` reconstructing it from
    `session["current_user_uuid"]`. Without that key embedded mutations log
    `actor_uuid: nil` by design; `Activity.actor_uuid/1` tolerates a missing
    assign.
  - **Sugar helpers don't log on their own:** `complete_assignment/2` and
    `reopen_assignment/1` delegate to the server-trusted
    `update_assignment_status/2`, emit the same PubSub broadcast, and log
    nothing. A caller wanting `projects.assignment_completed` /
    `_reopened` recorded must log it explicitly.
  - The two `_display_changed` actions are **coalesced per field**: a slider
    drag emits a debounced `phx-change` per step but only ONE audit row — the
    settled value — flushes after ~1s of quiet (`@display_log_flush_ms`; a
    reset supersedes still-queued change rows, and `terminate/2`
    best-effort-flushes on navigation). Discrete controls log immediately.
- **Mass-assignment guard**: `Assignment.changeset/2` (used by
  `create_assignment/1` and `update_assignment_form/2`) does NOT cast
  `completed_by_uuid` or `completed_at` — those are server-owned and reachable
  only through `Assignment.status_changeset/2` via `update_assignment_status/2`.
  The `_form` suffix on the public function is a deliberate smell: reaching for
  it from non-form code should trigger a second look. `current_status_slug` is
  server-owned the same way (`Project.current_status_changeset/2` only).
  The changesets still cast the row's `project_uuid`, `task_uuid`,
  `child_project_uuid`, `position` and progress for the context's own
  callers, so the FORMS filter what they post: the task form drops them
  (`strip_server_owned/2` — a new row's library task is the picker's own
  tick, its assignees the picker's server-held list, and a status change
  needs `:update_status` and one of the offered choices), and the
  sub-project short editor writes only the fields it draws
  (`@subproject_fields`; archiving, the template flag, the key and a start
  stamp are the project form's, under owner rights). `add_dependency/3`
  refuses a pair from two projects.
  A posted assignee set is the forms' to vet, never the changeset's: the task
  form and the sub-project editor replace it with the picker's own list, the
  project and library-task forms cut it to people who still exist and are not
  trashed (`AssigneePicker.vet_posted/2`) — a `kind:uuid` naming nobody
  otherwise fails on a foreign key inside the save.
- **Cross-module people lookups**: NEVER call `PhoenixKitStaff.*` directly
  — go through `PhoenixKitProjects.People`, read-only shadow schemas over
  staff's tables, trashed-excluded by default,
  staff-parity label semantics. The doorway's reads rescue to safe defaults;
  the sanctioned staff references are its guarded `apply/3` probes —
  `People.staff_admin_available?/0` (gates admin-UI affordances only),
  `People.staff_page_path/2` (a person's/team's/department's staff page, nil
  while staff is off: the name then renders without a link) and
  `People.ensure_person_for_user/2`'s create. `WITHOUT_STAFF=1` compiles
  prove nothing else slipped in.
- **Soft-hide is a timestamp, not a status enum.** `projects.archived_at`
  follows the workspace `trashed_at` convention: null = visible, non-null =
  hidden + audit-friendly. Public API `Projects.archive_project/1` /
  `unarchive_project/1`; dashboard buckets and `list_projects/1` filter on
  `is_nil(archived_at)`, and `list_projects/1` takes an `:archived` opt —
  `false` (default), `true` (archived only), `:all`. `Project.derived_status/2`
  returns `:archived` as the highest-priority bucket, so an archived project is
  always labeled archived regardless of its other timestamps.
- **The legacy `status` string column is kept and unused.** Still in
  `phoenix_kit_projects`, no longer cast by the changeset, never read, surfaced
  nowhere; the archive migration backfilled `archived_at = updated_at` for rows
  that were `status = 'archived'`. Preserved deliberately so a future string
  lifecycle state (`"paused"`, `"blocked"`, `"on_hold"`) can reuse the slot
  without a migration. Wiring that means: re-introduce `status` to
  `Project.@optional` + `Project.changeset/2`; add a fresh
  `validate_inclusion(:status, …)`; update `Project.derived_status/2`'s
  priority order if the new state should outrank the existing buckets; decide
  whether to backfill existing rows.
- **Duration units and conversion** are centralized in `Schemas.Task`
  (`to_hours/3`, `format_duration/2`).
- **Gettext is a hybrid over two backends.**
  - **Module-domain strings** (project / task / template / assignment /
    dependency UI — the bulk) live in `PhoenixKitProjects.Gettext` with `.po`
    files in `priv/gettext/` (de, es, et, fr, it, pl, ru). Files declare
    `use Gettext, backend: PhoenixKitProjects.Gettext` and call `gettext/1` /
    `ngettext/3` normally. Refresh with
    `mix gettext.extract && mix gettext.merge priv/gettext --no-fuzzy` from
    this repo.
  - **Common/generic strings** (date/month formatting in
    `PhoenixKitProjects.L10n` — the one file left on it) stay on core's
    `PhoenixKitWeb.Gettext` backend. Their msgids ship in core's
    `lib/phoenix_kit_web/projects_gettext_manifest.ex` (extraction target,
    never called at runtime), mirroring the `legal_gettext_manifest.ex`
    pattern. `Web.GettextManifest` in this repo does the same job for the
    static `%Tab{}` labels and `permission_metadata/0` strings, which core's
    dashboard renderer translates at display time through
    `gettext_backend: PhoenixKitProjects.Gettext`. Add or rename a Tab label
    and you must update that manifest, or the sidebar renders raw English.
  - Both backends share the same locale via `Gettext.put_locale/1`
    (process-global), so a `/ru/...` URL prefix translates both surfaces.
  - See `dev_docs/i18n_triage.md` for the per-file bucket assignments.
  - **Catalog DATA is translated at render, and registered where it is
    declared.** Extension names/descriptions and flag labels
    (`phoenix_kit_project_extensions/0`), category labels
    (`Extensions.Registry`), the form's flag groups and the starting-point
    cards (`Archetypes`) are plain strings in maps — the `gettext/1` macro
    cannot see them, so each literal is wrapped in `gettext_noop/1` (registers
    the msgid, returns it unchanged) and every render site goes through
    `Web.Helpers.translate_catalog/1` (the runtime `Gettext.gettext/2`).
    Without the noop the string exists in NO catalogue and every locale shows
    English while every count says "complete". A sibling module's contributed
    strings pass through unless it registers them in THIS backend.
  - **Completeness is a code-vs-catalogue diff, never a count.** After every
    extract/merge, diff the new msgids against the pre-merge `.po` and fill
    them in every locale; review each `fuzzy` the merge produced — its guesses
    have been wrong every time ("Off — no task list" → "no late marker").
- **Translated content: the primary language stays in its column, the rest in
  `translations`** (`%{lang => %{field => value}}`), on Project, Task, Assignment
  and ProjectStatus, and on staff's Team and Department through `People`.
  - Reads pass `L10n.current_content_lang/0`: the request's dialect, never the
    Gettext locale, which is downgraded to a base code. `L10n.language_entry/2`
    is the one key lookup (exact, then base, then a same-base dialect, the last
    never for a primary-language viewer), because codes differ per language:
    core registers `et` but `es-ES`.
  - Forms fold their tabs through `Web.Helpers.merge_translations_attrs/3`,
    always from the in-flight record (`in_flight_record/3`), which is the only
    place what was typed on another tab lives until the save: a blank value
    removes its override, and a save from the primary tab, which renders no
    translation inputs, keeps the rest. Cast against the mounted record, an
    untouched map is no change, so such a save leaves a newer translation alone.
  - A one-off task's description lives on the task, so the assignment form
    writes it there (`write_task_words/2`) and a blanked language goes with it.
- **No per-item reads on a hot path.** A page mount, a PubSub re-render, a
  dashboard widget's refresh tick — anything that runs per viewer and again on
  every change — must not map a list through a function that queries per
  element. The grouped forms to reach for, each with a
  `test/phoenix_kit_projects/batched_*_test.exs` pinning "the count does not
  grow with the input" through `PhoenixKitProjects.QueryCounter`:
  `Projects.assignments_by_project/1` (a whole sub-project forest, one read per
  depth level; feeds `project_tree_summaries/1` and `ScheduleLayout.trees/1`),
  `Projects.list_all_dependencies/1` on a LIST, `Extensions.enabled_map/1` +
  `Features.gates/1` / `flags/1` (one context read), `Portal.review_details_for/1`,
  `Attachments.download_urls/1`, `Assignees.recent_for_viewer/4` (the
  picker's Recent chips, one read per kind), `Grants.subject_reaches/1`, `ListMetrics.load/3`
  (the projects list's columns, one family of reads per column group) and
  `Extensions.project_columns/2`. Ecto preloads are
  statements too, so assert N-independence, never an exact count. Known and
  left (low weight, one-off or a handful of rows): `Web.Crumbs`' per-ancestor
  `Authz.can?` for non-admins, `PortalLinks`' per-slug `Portal.resolve/2` in
  comment rendering.
- **Embedding: identity ≠ authorization.** The `permission: "projects"` gate
  lives in core's `:phoenix_kit_ensure_admin` `on_mount`, which runs only for
  router-mounted admin pages — never for an off-router `live_render`. So every
  embeddable page asks its own rights (`Authz`) of the viewer it rebuilds from
  `session["current_user_uuid"]`, at mount and at its events, and an embed
  without the uuid is refused what needs one. A page that shows a project and
  reloads on its messages asks `:view` again first
  (`WebHelpers.while_viewable/3`; the task view in its own `load/3`) and
  renders `refused_frame/1` while refused. One question is several reads: fold
  a burst before it, as the project page does. A comment box on such a page is
  named in `WebHelpers.comment_boxes/2`: the browser keeps its component for a
  moment, and it would go on answering. Those checks trust the uuid: the
  **host** must source it from its own trusted server-side scope, never request
  params. Pass a string UUID, never a `%User{}`
  struct — a struct serializes the password hash into the client-readable
  signed session.
- **Client-supplied embed sessions are sanitized.** `phx-value-session` on an
  `open_embed` button is client-editable; `sanitize_session_overrides/1` drops
  the host-owned keys (`current_user_uuid`, `mode`, `pubsub_topic`,
  `frame_ref`) at both ends — the emitter's handler and `PopupHostLive` before
  it stamps a frame's session — so a crafted payload cannot open a form as
  another user or re-route its events. Never `put_new` an identity key from a
  wire session.
- **Reorder strategy whitelist (load-bearing).** Consumer LVs MUST map
  `apply_reorder`'s strategy string to an atom through a hardcoded
  `%{"name_asc" => :name_asc, …}` map, never `String.to_existing_atom/1` on the
  param — a crafted payload otherwise either raises or leaks the BEAM atom slot.
- **`captured_uuids` collapse rule.** `open_reorder_modal` collapses
  0–1-element selection lists to `:all` (single-row reorder is a no-op, and the
  toolbar reads "Reorder all"). Apply the same rule in any new bulk-action
  handler.
- **Web components.** LVs `use PhoenixKitProjects.Web.Components` to pull in
  every reusable component in one line; components live in
  `web/components/*.ex` as individual `Phoenix.Component` modules and the
  aggregator only `import`s them, so adding one is "add file → add import".
  They are deliberately scoped to this module's namespace, not core's
  `PhoenixKitWeb.Components.*`; promoting one to core is mechanical (copy,
  rename, drop the import, let the consumer fall through). Use the CORE
  component where one exists — `<.input>`, `<.select>`, `<.textarea>`,
  `<.checkbox>`, `<.icon>`, `<.multilang_tabs>`, `<.translatable_field>`,
  `<.stat_card>` (core's takes title + subtitle + icon; for a minimal
  "label + value" tile use this module's `<.stat_tile>`) — and core's whole
  list-LV toolkit (see core's AGENTS.md → "Core List-UI Components").
  `ProjectsLive` / `TasksLive` / `TemplatesLive` are the canonical consumers —
  never re-roll a list LV without reading them first.
- **Create buttons sit in the list's toolbar, never the admin header.** A list
  page's primary action goes in the bulk toolbar's `:primary` slot (core
  `bulk_actions_toolbar`), the far-right corner beside the selection actions;
  `page_action` stays unset on list pages.
- **Embeddable pages namespace their DOM ids.** Every LV in `@embeddable_lvs`
  can render twice on one page (a `PopupHostLive` stack, a host embedding two
  frames), so a dialog, form or field id carries the record it belongs to —
  `id={"project-health-#{@project.uuid}"}`, never a bare string. A static id
  silently breaks the dialog hook and label `for=` wiring of the second copy.
- **A dialog's close event is never feature-gated.** Closing changes nothing;
  gating it in `@gated_events` means a feature switched off in another
  session while its dialog is open traps the dialog (Cancel, Escape and the
  backdrop all refused). Gate the open and the write, not the close.

### Landmines

- **An LV that exports `handle_params/3` cannot be embedded.** LiveView refuses
  to mount it outside a router live route, so `live_render` blows up. Symptom:
  a new LV works in admin and crashes in a host embed. Fix: move the body into
  the mount tail.
- **Native form validation gates `phx-submit`.** `step` / `min` / `max` on an
  input block Enter until the value is valid, and `LiveViewTest` cannot see it
  (the test passes, the browser does nothing). Use `novalidate` where the
  server owns clamping.
- **Admin tabs match independently — there is no longest-prefix arbitration.**
  A plain `match: :prefix` on `projects` lights the Projects subtab on
  `tasks`/`templates`/`hours`/`overview` too. The subtab uses a `{:regex, …}`
  matcher that excludes the literal siblings; keep it in sync when a sibling is
  added.
- **Route declaration order is match order.** `projects/:id/:tab` is the
  extension catch-all and must stay LAST — after `templates/*`, whose first
  segment would otherwise read as an id. Extension tab keys must not reuse a
  literal sibling (`edit`, `files`, `members`, `modules`, `activity`, `board`,
  `gantt`, `calendar`, `tasks`, `comments`, `history`).
- **Tests that drive the project page's drawer need a REAL user in the page
  scope** — `fake_scope(user_uuid: embed_user_uuid!())`. The sheet's form
  mounts off-router and rebuilds identity from the page's
  `current_user_uuid`; a synthetic uuid degrades it to anonymous and the sheet
  closes itself.
- **A host that adds this module's tabs can hold a stale router.** If new
  admin routes 404 after deploying, the route table was not regenerated:
  `mix compile --force`.

### Content-Security-Policy

The module works under a host's nonce policy (`script-src 'self' 'nonce-…'`;
core's `guides/content-security-policy.md`). Templates read the nonce through
`PhoenixKitProjects.Web.CSP`, a thin door onto core's `PhoenixKitWeb.CSP`
(inside the floor since 3.10.0) that the lint test looks for:

- **Inline `<style>` / `<script>`** take the nonce from
  `PhoenixKitProjects.Web.CSP` (`nil` / `""` on a page with no nonce
  policy): `<style nonce={PhoenixKitProjects.Web.CSP.nonce(:style)}>` in HEEx,
  `"<style#{PhoenixKitProjects.Web.CSP.attr(:style)}>"` in a string.
- **No inline event handlers** (`onclick=` …): no nonce covers an attribute.
  Use a `phx-` binding, a hook, or a `data-pkp-*` attribute with a delegated
  listener in `priv/static/assets/phoenix_kit_projects.js` (`data-pkp-print`
  is the report's Print button). Not core's `data-pk-*`: that prefix is
  core's listener's (copy, blur, image errors …), which has no print action.
- **A `<style>` the JS creates** is wrapped in the file's `adoptStyle(…)`
  before it joins the document.
- **Leaf renders an inline `<script>` and `<style>` of its own.** The one
  render is `Web.Components.DescriptionEditor` (every description, reopen
  reason and event text), and it passes
  `script_nonce={PhoenixKitProjects.Web.CSP.nonce(:script) || ""}` and
  `style_nonce={PhoenixKitProjects.Web.CSP.nonce(:style)}`; a new render does
  the same. `style_nonce` is Leaf 0.13.5; this module requires no Leaf
  version of its own, but its core floor (3.14.1) admits only Leaf 0.17,
  so both attributes are always there (`leaf_csp_test.exs` asserts
  it). With a style nonce Leaf hands its `style`
  attributes to the hook as `data-leaf-style`, so the `leaf.js` the page
  serves must be as new as the package. The comments composer's editor is
  `phoenix_kit_comments`' own render.
- **A nested LiveView** gets its session through
  `PhoenixKitProjects.Web.CSP.nested_session/1` at the `live_render/3` call;
  a child on bare `Phoenix.LiveView` (`PopupHostLive`, `PortalLive`) adds
  `on_mount(PhoenixKitProjects.Web.CSP)`.

`test/phoenix_kit_projects/web/csp_inline_tags_test.exs` fails on a tag
without the nonce, a Leaf render without both nonces, an inline handler in
`lib/` or the JS, and an unstamped `<style>`;
`test/phoenix_kit_projects/web/leaf_csp_test.exs` renders the editor with two
different nonces (first render, connected page, popup frame; never
skipped: both pieces are inside the floors); `test/js/csp.test.cjs` runs the print
listener and the stamp.
Inline `style="…"` attributes are not covered (the host keeps
`style-src-attr 'unsafe-inline'`).

## Architecture

```
lib/phoenix_kit_projects.ex        # PhoenixKit.Module: tabs, permissions, extensions
                                   # catalog, notification types, js/css sources
lib/phoenix_kit_projects/
├── projects.ex              # THE context: tasks, projects, assignments, deps, schedule, cloning
├── people.ex + people/*.ex  # THE doorway to staff data + read-only shadow schemas
├── authz.ex                 # Authorization vocabulary + the single resolver
├── extensions.ex + extensions/*.ex, features.ex, archetypes.ex, list_controls.ex
│                            # Per-project capabilities, flags, starting points, list controls
├── members.ex, grants.ex, health.ex, labels.ex, ledger.ex, invoicing.ex,
│   project_events.ex, whiteboards.ex, attachments.ex, portal.ex, portal_links.ex
│                            # The hub's per-project surfaces
├── hours.ex + hours/*.ex    # The ledger READ back: filters, grouped summaries, the
│                            # timesheet; Period, Format, Report (pure)
├── statuses.ex              # Workflow statuses (entities-backed, cement-at-start)
├── schedule_layout.ex, running_tiers.ex, assignees.ex, assignee_set.ex
│                            # Durations→dates walk, tiering, effective-assignee resolution,
│                            # the assignee SET of a task / project / library task
├── calendar_display.ex, gantt_display.ex   # The two display-settings customizers
├── refs.ex, project_move.ex # Short names (key / `KEY-42`); moving a project in the tree
├── gate.ex, checks.ex, order.ex   # What holds a step back: its conditions, the strict order
├── check_catalog.ex, system_checks.ex   # Conditions the application answers
├── handoffs.ex, quick_done.ex     # Whose turn it is; a Done held for a few seconds
├── assignee_access.ex       # What being on a task gives (`assignee_access`)
├── open_steps.ex, my_steps.ex     # What can be worked now, in many projects / for one person
├── schedule.ex, work_amount.ex    # A project against its plan; hours and days added up
├── activity.ex, pub_sub.ex, resource_links.ex, errors.ex, paths.ex
├── gettext.ex, l10n.ex      # Own backend + content-locale helpers
├── ai_translatable.ex, ai_translate_binding.ex, dashboard_widgets.ex
│                            # Duck-typed seams to phoenix_kit_ai / phoenix_kit_dashboards
├── migrations/schema.ex     # The module-owned versioned chain
├── schemas/                 # See the table map below
└── web/
    ├── components.ex + components/*.ex  # `use` aggregator + one module per component
    ├── crumbs.ex        # page_section / page_crumbs / page_title / page_heading
    ├── helpers.ex       # embed identity, translate_catalog/1, smart-link glue
    ├── list_ui.ex       # column visibility, search coercion, client haystacks
    ├── project_list_columns.ex  # the projects list's columns as data: families, sorts, filters
    ├── check_draft.ex   # the conditions a form holds until it is saved
    ├── gate_hints.ex    # why a step is held back, said before the press
    ├── insert_block.ex  # "Insert a block": who may, which templates, the window
    ├── view_guard.ex    # `:view` asked again while a page is open (`assignee_access`)
    ├── routes.ex        # the public portal routes (route_module/0)
    ├── *_live.ex        # the LiveViews (below)
    └── widgets/*.ex     # the dashboards LiveComponents
```

**LiveViews** (all under `PhoenixKitProjects.Web.*`): `OverviewLive`;
`ProjectsLive`, `ProjectFormLive`, `ProjectShowLive`; `TasksLive`,
`TaskFormLive`; `TemplatesLive`, `TemplateFormLive`; `AssignmentFormLive`;
`ProjectGanttLive` / `ProjectCalendarLive` (the show page's Timeline /
Calendar tabs, read-only, nested via `live_render`); the project chrome pages
`ProjectFilesLive`, `ProjectMembersLive`, `ProjectModulesLive`,
`ProjectActivityLive`, `ProjectWhiteboardsLive`, `ProjectEventsLive`;
`ProjectHoursLive` (a project's Hours tab AND the site-wide
`/admin/projects/hours` page);
`PopupHostLive` (the emit-mode dialog stack); `MemberProjectsLive` (the user
dashboard); `PortalLive` (public); `ProjectsSettingsLive`; `ListRedirectLive`
(legacy `projects/list/…`).

### Concepts

- **Task** — a reusable library entry (title, description, estimated duration
  with unit, optional default assignee, optional default dependencies on other
  tasks). A one-off (`ad_hoc`) task is one minted for a single project.
- **Project** — a container for assignments. Has a start mode (`immediate` or
  `scheduled`), an optional `counts_weekends` flag, an `is_template` flag
  (templates are cloned into real projects) and completion tracking
  (`completed_at`).
- **Assignment** — a task instance within a project. Copies
  description/duration from the library entry at creation, but is independently
  editable. Optionally assigned to a Department/Team/Person. An assignment
  pointing at a child project instead of a task is a **sub-project**.
- **Dependency** — "assignment A must finish before B", scoped to one project.
- **TaskDependency** — a default dependency between two library tasks,
  auto-applied when both are in the same project, whichever was added first;
  a row already `in_progress` or `done` never comes to wait on one added after it.
- **Extension / feature flag** — a per-project capability (`tasks`, `files`,
  `whiteboards`, `events`, `discussions`, `portal`) and the flags inside it.
  Declared in `phoenix_kit_project_extensions/0`; resolved through
  `Extensions.enabled?/3` and `Features.on?/2`. A flag is dead while any of
  its `requires` is off.

### Data model

| Schema | Table |
|---|---|
| `Schemas.Project` | `phoenix_kit_projects` |
| `Schemas.Task` | `phoenix_kit_project_tasks` |
| `Schemas.Assignment` | `phoenix_kit_project_assignments` |
| `Schemas.Dependency` | `phoenix_kit_project_dependencies` |
| `Schemas.TaskDependency` | `phoenix_kit_project_task_dependencies` |
| `Schemas.ProjectStatus` | `phoenix_kit_project_statuses` |
| `Schemas.ProjectModule` | `phoenix_kit_project_modules` |
| `Schemas.ProjectMember` | `phoenix_kit_project_members` |
| `Schemas.ProjectSubjectGrant` | `phoenix_kit_project_subject_grants` |
| `Schemas.WorkEntry` | `phoenix_kit_project_work_entries` |
| `Schemas.Whiteboard` | `phoenix_kit_project_whiteboards` |
| `Schemas.ProjectEvent` | `phoenix_kit_project_events` |
| `Schemas.Label` | `phoenix_kit_project_labels` |
| `Schemas.Portal` | `phoenix_kit_project_portals` |
| `Schemas.PortalSubmission` | `phoenix_kit_project_portal_submissions` |
| `Schemas.ApiKey` | `phoenix_kit_project_api_keys` (V17 — the credentials of `Web.Api`; since V24 `project_uuid` is the key's HOME project, nullable, `ON DELETE SET NULL`) |
| `Schemas.ApiKeyGrant` | `phoenix_kit_project_api_key_grants` (V24 — what a key may do in one project: scopes, role cap, `inherit`; see "API keys across projects") |
| `Schemas.ApiKeyUsage` | `phoenix_kit_project_api_key_usage` (V25 — requests, errors and refusals per key, project and UTC day; see "API key usage") |
| `Schemas.ApiIdempotency` | `phoenix_kit_project_api_idempotency` (V17 — stored API responses, by key + `Idempotency-Key`; a status-0 row is a reservation; who holds it is a Postgres session advisory lock pinned for the request, so a live holder is 409 `in_progress` and a dead one's row is taken over — see `ApiKeys.idempotent/3`) |
| `Schemas.ProjectKey` | `phoenix_kit_project_keys` (V22 — every key a project has had; trigger-maintained, read-only schema) |
| `Schemas.AssignmentFile` | `phoenix_kit_project_assignment_files` (V27 — which task holds which Storage file; `inline` for a description picture) |
| `Schemas.AssignmentAssignee` | `phoenix_kit_project_assignment_assignees` (V29 — a task's assignees, one person/team/department each; written only through `Assignment.changeset/2`, under the task row's lock) |
| `Schemas.AssignmentCheck` | `phoenix_kit_project_assignment_checks` (V33 — a task's conditions, before it starts / before it is closed: who ticks each and who ticked it; written only through `Checks`) |
| `Schemas.ProjectAssignee` | `phoenix_kit_project_assignees` (V30 — a project's assignees, a sub-project's too; same shape as the task's, written only through `Project.changeset/2`, under the project row's lock) |
| `Schemas.TaskDefaultAssignee` | `phoenix_kit_project_task_assignees` (V30 — a library task's default assignees; written only through `Task.changeset/2`, under the task row's lock) |
| (no schema module) | `phoenix_kit_project_task_counters` (V22 — the last task number handed out per project) |
| (join table, no schema module) | `phoenix_kit_project_task_interactions` (V20 — task ↔ CRM interaction link, written by `Projects.link_interaction/4`) |
| `People.{Person,Team,Department,TeamMembership}` | `phoenix_kit_staff_*` (read-only shadows over staff's tables) |

UUIDv7 PKs except the registry's string `key`; every table-backed schema applies `use PhoenixKit.SchemaPrefix`
(`schema_prefix_conformance_test.exs` pins it).

Schema-level invariants: `Assignment` enforces the task-XOR-child-project
rule; the assignees of a task, a project and a library task are SETS (any
number of people, teams and departments, all equal — `AssigneeSet`), each row
holding exactly one subject (DB CHECK) and no subject twice (unique indexes);
the holder's own `assigned_*` / `default_assigned_*` columns are only the
one-assignee mirror (the assignee while there is exactly one, else empty), and
a reader goes through `AssigneeSet.keys/1`, never the columns; `Dependency` rejects a self-reference;
`TaskDependency` is the library-level default pair.
`Projects.create_project_from_template/2` clones inside one
`Ecto.Repo.transaction`, and `project_summaries/1` is the batch query that
keeps the dashboard off an N+1 per project.

### PubSub topics

Messages are `{:projects, event_atom, payload_map}` tuples.

| Topic | Scope |
|---|---|
| `projects:all` | any project/template/task/assignment mutation |
| `projects:tasks` | task-library mutations |
| `projects:templates` | template-project mutations |
| `projects:project:<uuid>` | one project (safe against cross-tenant fan-out — you need the uuid) |
| `projects:popup:<socket id>` | one router-mounted project page's private frame topic; UI-intent verbs only, never content verbs |
| `projects:done:<user uuid>` | one person's held Dones (`quick_done`, `QuickDone`): `:held`, `:undone`, `:written` with its outcome |

`{:projects, :assignment_status_changed, %{uuid, project_uuid, from, to}}` goes
to `projects:all` and the project's topic from every path that changes an
assignment's status, and only when the status really moved:
`update_assignment_status/2`, `update_assignment_form/3`, a sub-project row's
rollup, and the rows the completion rules tick or reopen (`Outline.settle/3`,
`settle_tree/3`). `from` is the status the ROW had for the two public update
functions: when a write changes the status they read the old one from the row
(locked `FOR NO KEY UPDATE` in the same transaction), so a caller holding a
stale struct never makes up a transition. A sub-project rollup reads its link
row fresh, and the cascade rows carry the status `shape/1` read under the
project lock. Rows born with a
status (a template clone, the typed list's new lines) are creations, not
changes.

- The form paths send it beside `:assignment_updated` and honour
  `broadcast: false` for their own row. The cascade rows are different: they get
  this event (and the page one `:assignment_reordered`), never
  `:assignment_updated`, and `broadcast: false` does not silence them.
- The cascade rows are collected in the process dictionary (key
  `:projects_outline_status_events`, like `RefText`'s writer) by
  `Outline.reopen`/`mark_done` and announced by `Outline.with_project_lock/2`
  after its transaction commits; a rollback or an exception drops them, a lock
  nested in another hands them to the outer one. A caller that wraps the lock in
  its own `Repo.transaction` gets them when the lock returns, before that
  transaction commits. `settle_tree/3` / `settle_placed/1` outside a lock send
  them at once and leave no key behind.
- The module's own LiveViews (projects list, overview, project page, calendar,
  Gantt) ignore it (their reload follows `:assignment_updated`); a cascade of N rows is N+1 messages on `projects:all`.

### Permissions

`permission: "projects"` on every tab; mount guards. The assignment, project
and template forms do not trust their mount check for writes:
`on_mount(PhoenixKitProjects.Web.WriteGate)` re-asks each form's
`write_allowed?/1` (the right its mount needed, against the live scope and the
record as stored now) on every event in its `write_events/0`, and refuses with
"You don't have permission to do that here." (the project form's
`confirm_action_ok` replays an event past the hook, so it is in the list
itself); a write that is not an event — the assignment form's autosave
timer — asks `WriteGate.allowed?/1` itself. `TemplateFormLive` checks the module key at mount itself (an embed
never passes the tab) and edits only a template — the module key alone must
never reach a real project, which takes `:edit_settings`. The base key means **"may enter the module"**; the `projects.admin_all`
sub-permission means **"administer projects you are not a member of"** — before
the split, granting a role the module handed it every project on the site,
because the resolver short-circuited on module access before membership was
consulted. `migrate_legacy/0` carries every pre-split role holding the base key
across, once, behind `projects_admin_all_backfilled`; a repeat on every boot
would fight an Owner's revoke.

Two more sub-keys narrow what the base key used to allow, both checked by
`Authz` from the scope (sub-key and base held). Every sub-key backfill
(`admin_all`, the own-key API rights and these two) goes through
`backfill_sub_keys/3`: it reads the holders with its own query (core's
`get_permissions_for_role/1` rescues an error to `[]`, which would read as
"nobody holds projects"), answers `{:error, :lookup_failed}` on a failed read,
and sets its flag only when every grant succeeded:

- **`projects.manage_library`** (`Authz.manage_library?/1`, which also needs
  the module switched on — these are writes) — the shared task library's
  writes: `TasksLive`'s delete / promote / reorder (read-only list
  without it), `TaskFormLive` at mount and on save / add_dep / remove_dep,
  renaming a LIBRARY task from a project, asked of the live scope at the write
  (the assignment form's title, the card title, the typed list — `Outline.sync/4` leaves library titles alone
  unless `rename_library: true`), and the assignment form's "Add to the task
  library". A library task is used by every project that assigned it, so this
  is site-level, never a project role. The API already refuses library
  content edits. The One-off lens lists only one-off tasks of projects the
  viewer can open (`list_tasks/1` / `count_tasks/1` `:project_uuids`, asked on
  every load). A one-off belongs to its project: deleting one from the library
  page also needs `:delete_tasks` there, promoting one `:view`, and opening or
  saving one in `TaskFormLive` (unticking "One-off" is a promote) `:edit_tasks`
  — on every project using it (`Projects.projects_using_task/1`) — the library right alone does not reach
  into a private project.
- **`projects.settings`** (`Authz.settings?/1`) — `ProjectsSettingsLive` at
  mount (it is embeddable) and every event but the tab switch and the demo
  toggle; the settings tab carries it. The check adds no "module enabled"
  condition of its own; in a host, core's admin mount gate still refuses a
  disabled module's pages, and re-enabling is core's Modules page.

The AI-translate modal's events (`ai_translate_lang` enqueues jobs) are
handled by `phoenix_kit_ai`'s `AITranslate.Embed` hook, which checks no
permission. Every form using it declares
`on_mount(PhoenixKitProjects.Web.AITranslateGate)` BEFORE `use
...AITranslate.Embed` (hooks run in attach order) and exports
`ai_translate_allowed?/1` — the right its own save or mount needs for the
record it holds, read from the live scope; the gate refuses the events when
it answers false, and fails closed when it is missing.

These gates are checked against the embed's reconstructed scope too, so an
embed of `TasksLive` (writes), `TaskFormLive` or `ProjectsSettingsLive` must
pass a `current_user_uuid` holding the sub-key. `TemplatesLive`, the list of
`TasksLive` and the new-project form ask the module key: without it they show
the refusal and read no template and no library task, and `OverviewLive` counts
0 on its Task Library and Templates tiles.

Comment moderation (`phoenix_kit_comments`' `moderatable_resources/2`, on
`ResourceLinks` and `CommentNotices`, answered by `CommentModeration`):
`admin_all` → `:all`; otherwise the projects the viewer holds `:owner` or
`:manager` on, directly or by group grant (`Authz.managed_project_uuids/1`),
and for `assignment` / `project_task_notes` those projects' assignment uuids.
Manager, not an `Authz` action: the container actions floor at owner and the
work actions at viewer. A fixed number of reads however many projects.

**An "everyone" project's open viewer seat needs the module key.** Visibility
`"everyone"` hands a viewer seat to anyone who can enter Projects
(`Authz.module_reacher?/1`: the base key or `"*"`), never to every account:
the user dashboard admits members without the key, and under the open
default floors a seat handed to any account (a shop customer) could edit the
project. `Authz.effective_role/2` and `Members.accessible_projects/1` /
`accessible_project_uuids/1` ask the same condition, so a list never shows a
project its page refuses. Direct members and group grants need no module key,
by design.

`Authz.can?/5` resolves `site permission ∧ project role ∧ relationship grant`;
extension/flag gating composes at the call site (`Extensions.enabled?/3` +
`Features.on?/2` answer "is this capability present on this project", which is
orthogonal to "may this caller use it"). Roles are ordered
`:owner > :manager > :member > :viewer`. Actions: `:view`, `:create_tasks`,
`:edit_tasks`, `:delete_tasks`, `:assign_tasks`, `:update_status`, `:log_time`,
`:comment`, `:upload_files`, `:manage_members`, `:manage_modules`,
`:edit_settings`, `:set_health`, `:archive_project`, `:delete_project`, plus
whatever an extension declares in `permission_actions`. Unknown actions resolve
fail-closed for non-admin callers. An archived project's tasks are read-only:
`:create_tasks`, `:edit_tasks`, `:delete_tasks`, `:assign_tasks`,
`:update_status` and `:set_health` are false for everyone, the admin override
included, on the project's own `archived_at` only (`archived_read_only?/2`;
`can_role?/3` asks it too, context functions do not). `opts[:context]` is `:admin` (default) or
`:public`; the admin override does NOT apply under `:public` — a site admin
browsing the public portal is a visitor.

### Settings keys

- `projects_enabled` — boolean, read by `PhoenixKitProjects.enabled?/0`,
  toggled via **Admin > Modules**.
- `projects_cal_*` — the Overview-calendar customizer
  (`/admin/settings/projects`): grid appearance (`show_weekends`,
  `show_week_numbers`, `fixed_weeks`, `max_events`, `max_multiday`) and the
  overdue/late markers (`overdue_*`, `late_marker`). Every read and write goes
  through `CalendarDisplay.read/0` + `put/2` + `put_flag/2`, which validate and
  clamp on both ends — that module is the authority on ranges and defaults.
  The first weekday is NOT here: the calendars honour core's site-wide
  `week_start_day`.
- `projects_gantt_*` — the Timeline-chart customizer (`GanttDisplay`), same page.
- `projects_list_columns` / `projects_tasks_columns` /
  `projects_templates_columns` — RETIRED: the list pages' visible columns
  were one comma-joined site-wide row each; they are now each viewer's own
  choice in core's `ViewPrefs` (keys `projects.list` / `projects.tasks` /
  `projects.templates`, via `PhoenixKitWeb.TableColumns`). The rows are no
  longer read or written; an install that still has them can delete them.
- `projects_list_controls_mode` / `projects_list_controls_threshold` — when the
  task list's lens + sort render (`auto` | `always` | `never`; default
  threshold 10).
- `projects_default_status_entity_uuid` — the global default status list.
- `projects_use_status_translations` — global default for showing translated
  status titles (per-project tri-state override in the project's `settings`).
- `projects_default_preset`, `projects_new_form_top_blocks` — new-project form
  defaults.
- `projects_feature_default_<flag>` — the site's default for a project
  feature declared `site_default: true` (`Features.site_flags/0`: today
  `project_time`, `billable`, `subproject_auto`, `project_comments`,
  `all_comments`), set on Settings → "Project Features"
  (`Features.set_site_default/2`, only those keys). Resolution order for one
  project: its own `settings["features"][key]` → this row (`"true"` /
  `"false"`) → the flag's catalog `default`. Absent means the catalog
  default, so an install that never saved the tab reads what it read
  before. Read in one cached batch (`Settings.get_settings_cached/1`) per
  `Features` context, never per row.
- `projects_check_enabled:<key>` — whether the site switched on a check the
  application declares (`CheckCatalog.set_enabled/2`: on only for a key the
  catalog holds, off for any key; off unless set). Read through `Settings`,
  `module: "projects"`. The function checks no right and writes no history:
  the caller checks `Authz.settings?/1` and logs the change.
- `projects_admin_all_backfilled`, `projects_api_keys_permissions_backfilled`,
  `projects_manage_library_backfilled`, `projects_settings_backfilled`,
  `projects_checklist_flags_backfilled` — one-time `migrate_legacy/0` flags. One-way and one-time on purpose:
  re-deciding on every boot would hand back a revoked permission or re-disable
  a feature the Owner turned on.

### Activity actions

`projects.<resource>_<verb>`:

- `projects.project_created/updated/deleted/started/completed/reopened`
- `projects.project_archived/unarchived`
- `projects.template_created/updated/deleted`, `projects.project_created_from_template`
- `projects.task_created/updated/deleted`, `projects.task_promoted`
- `projects.api_key_created/rotated/revoked`, `projects.api_key_access_set/removed` (resource: the project); `projects.project_status_changed`
  (the workflow status set over the API). Every entry the API writes carries
  `metadata.via = "api"`, `metadata.api_key` and `metadata.api_key_name`, with the
  key's minter as `actor_uuid`.
- `projects.task_dependency_added/removed`, `projects.dependency_added/removed`
- `projects.assignment_created/updated/started/completed/reopened/removed/skipped`
- `projects.assignment_made_ready` / `projects.assignment_made_idle` (a person moved a
  task between `waiting` and `todo`), `projects.assignment_ready` (the
  notice that a task can start, written by `Handoffs`)
- `projects.assignment_progress_updated`, `projects.assignment_duration_changed`,
  `projects.assignment_tracking_toggled`
- `projects.subproject_created/linked/detached`
- `projects.project_status_changed` (show page)
- `projects.gantt_display_changed/reset`, `projects.calendar_display_changed/reset`
  (settings page; `resource_type: "projects_settings"`)
- `projects.status_entity_provisioned` (`metadata.scope` = `"shared"` |
  `"global_default"`), `projects.default_status_entity_set`,
  `projects.status_translations_toggled`
- `projects.assignment_made_subproject` / `projects.assignment_made_task`
  (`TaskConversion`, the row ⋮; `metadata.child_project_uuid`, `moved`; the
  task named in its primary language)
- `projects.task_file_added` / `projects.task_file_removed` (a task's own
  files, V27; `resource_uuid` the task)
- `projects.invoice_generated` / `projects.invoice_released` (the ledger→invoice
  bridge, `Invoicing`; a release's metadata carries `invoice_uuid`,
  `entry_uuids`, `minutes`, `reason` `voided` | `missing`, `via` `page` |
  `billing`)
- `projects.feature_default_set` (Settings → Project Features;
  `resource_type: "projects_settings"`, `metadata.flag` / `enabled`)
- `projects.system_check_set` (Settings → Checks, a check switched on or off;
  `resource_type: "projects_settings"`, `metadata.check_key` / `enabled`)
- a repeating task's next occurrence is a `projects.assignment_created` with
  `metadata.repeat_of` (the finished task) and `auto: true`, under the actor
  whose write finished it (`Repeats.next/2`, called from `Handoffs`)
- `projects.staff_person_created` (a staff record made from the assignee
  picker), `projects.project_access_updated`
- `projects.member_added/role_changed/removed`, `projects.health_updated`,
  `projects.event_created/updated/cancelled/restored/deleted` — the four notification sub-types
  fan out through core's activity→notification bridge whenever their entries
  carry a `target_uuid` (the affected user).

## Database & migrations

Owns a versioned chain: `PhoenixKitProjects.Migrations.Schema` via
`migration_module/0`, marker `pkp_schema:<N>` as a `COMMENT ON TABLE` on
`phoenix_kit_projects`, currently **V33** (V27: `phoenix_kit_project_assignment_files`,
a task's own files — `assignment_uuid` / `file_uuid` both `ON DELETE CASCADE`,
`inline` for an image placed in the description; V28: `repeat_rule JSONB` on
assignments; V29: `phoenix_kit_project_assignment_assignees`, several
assignees per task — the task's `assigned_*` columns stay as a one-assignee
mirror, and `down` refuses while a task has several; V30:
`phoenix_kit_project_assignees` and `phoenix_kit_project_task_assignees`, the
same for a project — a sub-project is one — and a library task's defaults,
backfilled from the single columns for a holder with exactly one and none
otherwise; `down` rebuilds the mirror and refuses while a holder has several;
V31: `cancelled_at TIMESTAMPTZ` on `phoenix_kit_project_events`, an event
called off; V32: `request_hash VARCHAR(64)` on
`phoenix_kit_project_api_idempotency`, the request an Idempotency-Key was
first used for; V33:
`phoenix_kit_project_assignment_checks`, the conditions of a task, with `mode` /
`check_key` / `params` and the system's tick and hint for those the application
answers, `tasks.checks JSONB`, a library task's defaults copied into the tasks
made from it, and `optional` / `skipped` on assignments, a step that may not be
needed and one closed that way — `down` refuses rather than lose what people
entered).
⚠️ `ExpectedSchema` was extended by hand for V27–V33: core's
generator cannot build this chain without the staff/entities prerequisites —
regenerate it with core when that is possible. `mix phoenix_kit.update` applies it
in hosts by comparing `current_version/0` against
`migrated_version_runtime/1`; tests run it through
`PhoenixKitProjects.Test.SchemaMigration`, keyed on
`Schema.current_version()` so a chain bump re-runs automatically.

The chain is **adoptive**. Core's chain created the project tables through
2.x; since 3.0 no core version creates or changes them. An install that came
through 2.x keeps those tables and this chain takes over from that composed
shape (core's own rule: a host below core V225 passes through 2.65.0 first); on
a fresh install this chain builds them:

- **V1 is a baseline**: an idempotent (`IF NOT EXISTS`) restatement of the
  exact table shape core's chain produced. On an install that came through 2.x
  every statement no-ops and the marker is simply stamped.
  `migrated_version_runtime/1` treats a marker-less-but-present
  `phoenix_kit_projects` table as already at V1, so existing installs never
  regenerate a pointless migration. **Never edit V1** — a shape change is V2+,
  and one that touches a core-created table needs core's `ExpectedSchema`
  exclusion first.
- **V2+** hold the hub-rework tables (extension enablement, members, work
  entries, whiteboards, events, priorities/labels, portal, grants, …) and never
  ship through core.

Every statement in every version guards itself, so `up/1` always runs the whole
chain start-to-finish and re-running is safe — which is also how the baseline's
idempotency is proved on every test boot. "Guards itself" means against TODAY's
data, not the shape the version was written for: a backfill runs only on the
pass that adds its column, a CHECK is added only when absent (looked up by
`conrelid = '<prefix>.<table>'::regclass`, never by name alone or
`current_schema()`, which miss a named-schema install) and a later version
widens it. V14 broke both rules until this audit — a replay sent accepted
portal requests back to review and failed on held tasks;
`test/integration/migration_replay_test.exs` replays the chain over real rows
in a named schema. Before its own versions `up/1` runs
staff's and entities' chains (passed as module values and called only when
loaded, so the `WITHOUT_STAFF=1` gate holds): this chain's foreign keys point at their tables, core 3.x no longer
creates them, and a host's migration files written under core 2.x run this
chain before theirs. After its own versions it adds
`phoenix_kit_doc_documents_project_uuid_fkey` when document_creator's table is
there and the key is not, in that chain's exact definition: document_creator
does not depend on this package and skips the key while `phoenix_kit_projects`
is missing, so whichever of the two installs second creates it. Links to
projects deleted while the key was missing are set to NULL first (with a
NOTICE), as the key's `ON DELETE SET NULL` would have done; otherwise its
check would fail the whole migration. A full `down/1` takes that key off again
first, or it would stop the drop of `phoenix_kit_projects`; document_creator's
table and column stay. `down/1` exists for protocol
completeness only: on installs whose tables core created, a module-level down
is NOT supported (core's marker still claims the tables); it drops data and is
meant for scratch schemas.

Add a new version as the next `vNN_*` step in `up/1` plus its
`if target < NN` block in `down/1`. UUIDv7 PKs throughout; every table-backed
schema uses `PhoenixKit.SchemaPrefix`.

A schema change that must live in core (a column on a core-owned table) still
ships as a core migration first, then a core release, then a pin bump here.
While iterating ahead of that, develop and test via
`PHOENIX_KIT_PATH=../phoenix_kit`.

## Testing

Test DB `phoenix_kit_projects_test` plus `MIX_TEST_PARTITION` (override with
`PGDATABASE` — a value exported for other work redirects the suite too, and
partitions then share that one database). Three levels:

- **Unit tests** in `test/phoenix_kit_projects/` — schemas, changesets, pure
  helpers (duration math, the `Errors` atom dispatcher). Always run.
- **Integration tests** in `test/phoenix_kit_projects/integration/` — a real
  PostgreSQL via the Ecto sandbox, through `PhoenixKitProjects.DataCase`
  (which tags them `:integration`).
- **LiveView smoke tests** in `test/phoenix_kit_projects/web/` — drive LVs via
  `Phoenix.LiveViewTest.live/2` against the test Endpoint + Router, through
  `PhoenixKitProjects.LiveCase`.

Integration tests are auto-excluded when the DB is unreachable; `mix test`
never hard-fails on a missing DB. Unit tests run regardless
(`mix test --exclude integration` forces that).

`test_helper.exs` builds the schema the way a host does: it starts the repo,
runs core's versioned migrations via
`PhoenixKit.Migration.ensure_current(TestRepo, log: false)` — **not** the
`Ecto.Migrator.run(TestRepo, [{0, PhoenixKit.Migration}], …)` pattern, which
goes silently stale — then runs the module's own chain through
`Ecto.Migrator.run/4` keyed on `Schema.current_version()`. It also starts
`PhoenixKit.PubSub.Manager`, `PhoenixKit.Users.RateLimiter.Backend` (staff
placeholder registration reaches core's Hammer-backed limiter), pins the URL
prefix to `/` (so `Paths.*` matches the test router's `/en/admin/projects`
scope), and starts `PhoenixKitProjects.Test.Endpoint` (`server: false`).

Support modules in `test/support/`:

| Module | What it is |
|---|---|
| `Test.Repo` | the test repo |
| `Test.Endpoint` | minimal `Phoenix.Endpoint` for LV tests; no port opened |
| `Test.Router` | minimal router whose paths match `Paths.*` (base scope `/en/admin/projects`) |
| `Test.Layouts` | root + app layouts; `app/1` renders `#flash-info` / `#flash-error` / `#flash-warning` so smoke tests can assert flash via `render(view) =~ "Saved."`, and renders `page_crumbs` as `data-crumb` anchors |
| `Test.Hooks` | `:assign_scope` `on_mount` reading `"phoenix_kit_test_scope"` from the session |
| `Test.SchemaMigration` | wraps the module chain for `Ecto.Migrator` |
| `DataCase` | `:integration` tag + SQL Sandbox; switches the module on (`projects_enabled`: the API, the portal and library writes refuse while it is off — a test of the off state switches it off itself); hosts `fixture_task/1`, `fixture_project/1`, `fixture_template/1`, `errors_on/1` |
| `LiveCase` | `fake_scope/1` + `put_test_scope/2` for a real `%PhoenixKit.Users.Auth.Scope{}` — by default a site admin holding every sub-key (`admin_all`, the API key rights, `manage_library`, `settings`); pass `permissions: ["projects"]` for a plain module-reacher. Its setup switches the module on (`projects_enabled`), which library writes require; reuses `DataCase` fixtures |
| `ActivityLogAssertions` | `assert_activity_logged/2`, `refute_activity_logged/2` |
| `QueryCounter` | statement counting for the batched-read tests |
| `StatusFixtures` | workflow-status catalog fixtures |

Env vars honoured: `PGUSER` / `PGPASSWORD` / `PGHOST` / `PGDATABASE` /
`PGPOOL` (a positive integer; the default `schedulers_online() * 2` opens
dozens of connections). On a Mac whose Postgres role is not `postgres`, run
`PGUSER=<role> mix test` — the default is `postgres` and a missing role
surfaces as a pool timeout that reads like flakiness.
`config :phoenix_kit_projects, :display_log_flush_ms, 30` shrinks the
slider-audit coalescing window (runtime default 1s) so tests can wait it out.

## Feature notes

### The JSON API (`/api/projects/v1`)

The surface an outside agent drives projects with — `dev_docs/guides/api.md`
is the full account. In short: API keys (`ApiKeys`, made on Projects → API
keys; one key can reach several projects, each through its own grant — see
"API keys across projects (V24)") are their own principal — per project a
role of their own, never owner, plus scopes — authorised by `Authz.can_role?/3` (the project's floors
and overrides, nothing else) and the project's feature gates; `Web.Api.Auth`
is the bearer plug, `Web.Api.Json` the shared checks and shapes, the
controllers call the same context functions the LiveViews do. The agent-facing
contract is generated from `Web.Api.Docs.endpoints/0` as `llms.txt` and
`openapi.json`; **never add an endpoint the table does not list**. Ledger
appends require an `Idempotency-Key` (`ApiKeys.idempotent/3`); an agent's
minutes are `kind: "time"` by an `ai_agent` actor, never billable, summed as
`ai_minutes`, and both appends take an optional `occurred_at` (stored as the
entry's `ended_at`; `inserted_at` stays the receipt time). Every key has a
rate limit (`Web.Api.RateLimit`, a bucket per key on core's Hammer backend,
`config :phoenix_kit_projects, :api_rate_limit, limit: 300, window_ms: 60_000`;
`limit: nil` turns it off) applied in the auth plug, so a 429 is never stored
as an idempotent reply. The module switched off (Admin › Modules) closes the
API too: every call answers 503 `module_disabled` (`Web.Api.Auth`), and every
portal with it (`Portal.resolve/1`). An `Idempotency-Key` that is sent but
cannot be kept (empty, over 128 bytes, sent twice) is a 422
`idempotency_key_invalid`, never a run without one. A note's `usage.minutes`
are time rows, so they need `time:write` as well as `usage:write`, and on a
project note the `project_time` flag. The routes come from `Web.Routes.generate/1` and are
mirrored in `test/support/test_router.ex`; the test endpoint parses JSON for
them.

### API key usage (V25, 2026-10-19)

Max, 2026-10-19: "some kind of usage stats and graph" on the API keys page.

- **Requests.** `Web.Api.Auth` registers a `before_send` on every
  authenticated call that bumps `phoenix_kit_project_api_key_usage` (one
  row per key, project, UTC day: `requests`, `errors` for ≥ 400, `denied`
  for 403) through `ApiUsage.record/3` — an upsert, never a request log, and
  it never raises. The project is the one the call ended up acting in
  (`pk_project`), else the home; rate-limited calls count as errors.
- **Work.** The AI time, tokens and cost a key reported are the ledger's
  `actor_kind: "ai_agent"` rows with `actor_uuid` = the key, summed per day
  of the work (`ended_at`, else `inserted_at` — the Hours tab's rule).
- **`ApiUsage.rows/2`** merges both into `%{key, project, day, requests,
  errors, denied, minutes, tokens, cost_cents}`; `totals/1`, `by_project/1`
  and `days/3` (every day present, for the chart) shape it.
- **The page** (`ApiKeysLive`) is a sidebar section with two subtabs
  (Max, 2026-10-19: "use the Phoenix kit admin sidebar subtabs"), shaped
  like core's Settings › Integrations: the parent `:admin_projects_api_keys`
  has no LiveView and `redirect_to_first_subtab`; **Keys**
  (`projects/api-keys`, `:index`, each key with one line of its last 30
  days and a link) and **Usage** (`projects/api-keys/usage`, `:usage`).
  Their labels are `gettext_noop` so they stay in the catalogue. Usage is drawn by
  `Web.ApiKeysUsage` from one map `ApiKeysLive.load_usage/1` builds:
  period 7 / 30 / 90 days against the period before, one key or all
  (`?key=` is honoured only for a key the page shows), the figure per day
  stacked by key (or by project for one key), failures per day with the
  refused apart, per key, per project, and the tasks the reported work
  went to (`ApiUsage.by_task/3`). Colours (`Components.VizPalette`, shared
  with the Hours tab) follow the busiest series by requests, so they hold
  when the figure is switched. Core's chart draws empty bars for all zeros,
  so the page shows a line instead.
- **Core's look and components** (Max, 2026-10-19): no page heading or
  intro — the admin layout shows the title; cards are `card bg-base-100
  shadow-sm` with `card-title` headings; controls are core's `<.select>`,
  `<.checkbox variant="toggle">`, `<.button>`, `<.table_default>`,
  `<.nav_tabs>` (the figure switch), `<.stat_card>` (the figures) and
  `<.empty_state>`. **Who sees what** (Max, 2026-10-19): administrators
  every key, always (no switch); anyone else their own keys plus the keys
  reaching a project they own (`:manage_modules`) — only those projects'
  rows and usage, which they may change or remove, never rotate, revoke,
  add projects or set the default. Every save is confirmed with a flash.
- **Permissions** (Max, 2026-10-19: "make sure it's all configurable via
  permissions… you grant someone an API key and you want them to be able to
  rotate it. But you don't want them to create any extra keys"). Sub-keys
  of `projects`, checked by `Authz.api_keys?/2`: `api_keys_create` (make
  keys that act for you), `api_keys_edit` (change your keys' projects and
  access), `api_keys_rotate`, `api_keys_revoke` (your keys), and
  `api_keys_manage` (every key: see, make for anyone or shared, change,
  rotate, revoke — this is the page's "admin", NOT `admin_all`). The base
  key alone shows your own keys and their usage. `migrate_legacy/0` grants
  the four own-key rights ONCE to every role holding `projects` (flag
  `projects_api_keys_permissions_backfilled`); core auto-grants the new
  sub-keys to Admin. Project owners keep managing their project's row of
  any key. "Acts for" offers Me / Someone else (core `search_picker` over
  `Auth.search_users/1`) / Nobody (shared) to `api_keys_manage`.
- **A personal key needs its person to hold `projects`** (or "*"):
  `ApiKeys.resolve/2` answers `:account_inactive` (401) otherwise, even
  where the person is still a member. Tests give key holders "*" through a
  role (`Test.Access.grant_projects!/1`) because the projects module is not
  registered in the test environment.
- **Filters on Keys** (`Web.ApiKeysFilters`, Max 2026-10-19): shown only
  above 5 keys; each filter (status, kind, person — admins —, project) only
  when it tells the listed keys apart, offering only values present; search
  by name. Status starts at Active when the bar shows; at or below 5 keys
  every key is listed with revoked and expired last. All in the address
  (`Paths.api_keys_list/1`; `project` there is the filter, the New key
  form's preselect is the bare `?project=` handled first). **Which figures show** (cards, chart switch,
  breakdown lines, each key's line on Keys) and the tasks table's columns
  are each viewer's choice through core's `column_settings_modal/1` +
  `PhoenixKitWeb.TableColumns` (ViewPrefs keys `projects.api_usage.figures`
  / `projects.api_usage.tasks`; specs in `ApiKeysUsage`). Cost is in by
  default (agents paid per call through an API) and one click to hide on a
  subscription — Max: not automatic, customizable. The cards use
  `stat_card`'s full layout (icon on its own row) in an auto-fit grid so the
  row is always full.

### API keys across projects (V24, 2026-10-16)

Max, 2026-10-15/16: keys move out of the single project onto **Projects → API
keys**, and "every setting that we already have in the project should also be
for the api permissions" — per project, per area, none / read / write.

- **Grants.** `phoenix_kit_project_api_key_grants` (`Schemas.ApiKeyGrant`):
  `api_key_uuid`, `project_uuid`, `scopes`, `role` (the cap), `inherit`
  (covers sub-projects); unique on key + project. The key's own
  `project_uuid` is its HOME — where a call without `project` acts
  (`ApiKeys.set_home/2` needs a grant there) — and its FK is now `ON DELETE
  SET NULL`: deleting the home project no longer deletes a key that holds
  other grants.
- **Areas** (`ApiAccess`): `project`, `tasks`, `status` (write only: start /
  complete / reopen / transition), `notes`, `comments`, `time`, `usage`,
  `events` (read), `people` (read), then each extension API provider's pair
  (`interactions:read` / `:write` for the CRM). Write includes read;
  `ApiAccess.grid/1` and `scopes/1` convert, `presets/0` only fills the grid.
  Which scope each endpoint needs is the `scope` column of
  `Web.Api.Docs.endpoints/0` — keep it equal to the controller's
  `require_scope` (the briefing is `tasks:read`, `/subprojects` `tasks:write`).
- **`ApiKeys.access_for/2`** — the NEAREST grant up the project's tree
  decides; a grant above with `inherit: false`, or a nearest grant with empty
  scopes ("no access"), is no access — nothing further up is consulted. The
  role: a shared key gets the grant's cap; a personal key the weakest of the
  cap, the person's role on the GRANT's project (sub-projects usually have no
  members) and manager. A person off that project is `:membership_ended`.
  `list_reaching/1` (a project's pages) and `reachable/1` (`GET /me`'s
  `projects`, with `access` per area and `source`) are built on it.
- **Per-request rescoping.** `Json.rescope/2` swaps `pk_api_key` for
  `ApiKeys.view/2` — the key with THAT project's role and scopes — whenever a
  request moves to another project (`scope_project/2` for `project=`,
  `TasksController.fetch/2` for a task ref). `Json.require_scope/2` records
  each scope in `pk_required`, and `Json.still_allowed/1` re-checks them all
  after the move. **The order rule:** select the project first
  (`scope_project` / `fetch`), THEN `require_scope` — checked the other way
  round, the home project's access would authorise a call in another
  project. `still_allowed` is the backstop, not the plan.
- **Idempotency is per project**: the stored key is sha256 of
  `project_uuid:Idempotency-Key`, so the same header in two projects is two
  requests. A stored answer is replayed for 72 hours
  (`ApiKeys.retention_hours/0`): each idempotent call drops its API key's
  stored rows past that, so the same header later runs as new. Pending
  (status 0) rows are never pruned there; one taken over restarts its window.
  A header is bound to its first request (V32 `request_hash`,
  `Json.request_hash/1`): the same header with a different request answers
  409 `idempotency_key_reused` and runs nothing; rows from before V32 replay
  as before.
- **Leaving a project** deletes only that project's grant
  (`ApiKeys.revoke_for_user/3` → `delete_grant/3`); the key and its other
  grants live on.
- **The migration** gave every existing key exactly the grant it had, with
  its old scopes translated so every token works as before: `tasks:read` →
  also `project/notes/time/usage/events/people:read`; `tasks:write` → also
  `status:write`, `notes:write`; `time:write` → `time:read`; `usage:write` →
  `usage:read`; `project:write` → `project:read`.
- **Pages.** Keys are made, rotated, revoked and granted only on Projects →
  API keys (`Web.ApiKeysLive`). A project's "Your API key" page
  (`Web.ProjectApiLive`) is a read-only list of the viewer's own keys that
  reach it; Modules & Features' "API access" is a read-only list of every
  key that does. Both link to the API keys page (`?project=<uuid>`
  preselects the project). `ApiKeyPanel.setup_prompt/3` names the home
  project and tells the agent to start with `GET /me` and pass `project=`.
- **Comments over the API** (`CommentsController`): `GET` / `POST
  /tasks/{id}/comments`, `comments:read` / `comments:write`, the `:view` /
  `:comment` floors and the comments module switched on; a post needs an
  `Idempotency-Key` and `content` (optional `parent`), and is written as the
  person the key acts for (else its maker), labelled with the key's name.

### What the first agent on the API asked for (2026-10-05) — built, as settings

The 3D-editor session's Claude read the guide, ran 27 calls on the host's project
and reviewed the API from the agent's seat. Max: *"go ahead and build
everything that the other AI needs… make sure that everything is
controllable via settings. We want projects to be very flexible."* A
three-seat panel (grok, zai, codex) converged on the shape; chain **V19**
carries the columns. What landed:

- **`completion`** on a project (`settings["completion"]`: `auto` | `manual`,
  `Project.completion/1`, `ongoing?/1`): ongoing work never completes on its
  own — `decide_completion/1` leaves it, every task done is **caught up**
  (`Projects.caught_up?/1`; the rollup row reads 100% but not done, so an
  ongoing child never completes its parent). Copied onto a sub-project at
  creation (`create_subproject/2`, the form, `POST /subprojects completion`).
  The project form's "Ends" select; the sub-project form's too; "Ongoing" /
  "All caught up" badges in the header.
- **`agents` policy** (`settings["agents"]`, `Project.agent_policy/1` with
  defaults): `take_started_task` (false), `edit_foreign_text` (false),
  `delete_tasks` (`none` | `own` | `any`), `amend_own_ledger` (true). The
  project form's "What an AI agent may do here" card; `/me` and `/project`
  carry `agent_policy`. Enforced in the API: 409 `already_started`, 403
  `foreign_text`, 403 `delete_not_allowed`, 403 `amend_not_allowed`.
- **Provenance** on a task: `created_by_uuid` / `created_by_key_uuid`,
  `started_by_uuid` / `started_by_key_uuid` (server-only fields,
  `Projects.stamp_assignment/2`; the form and the API stamp them).
- **`waiting_on`**, **`origin`** (`source` was taken — it means internal vs
  portal); form fields and row badges. *(A `checklist` column lived here
  from V19 to V22; V23 turned every item into a subtask and dropped it —
  see "Tasks under tasks" below.)*
- **Labels by name** on the API (`Labels.ensure_by_names/3`, creates the
  missing ones when the flag is on); `position: "top"` on create
  (`Projects.top_assignment_position/1`); `updated_since` on `GET /tasks`
  (strict, with `now` in the answer; index on `(project_uuid, updated_at)`).
- **Project notes**: `TaskNotes.create_for_project/3`, `list_for_project/2`
  on the comments anchor `project_notes` (registered in `ResourceLinks.types`);
  `POST /notes`, `GET /notes?since=`.
- **`GET /briefing`**: project + policy, open tasks (≤ 50, priority then
  position, `truncated`) with direction / last outcome / latest note / who
  started / waiting / subtask counts (was checklist counts until V23), sub-projects one line each, project
  notes since. **Ledger corrections**: `PATCH /entries/{id}` (minutes),
  `DELETE /entries/{id}`. **`DELETE /tasks/{id}`** under the policy.

Not built, by choice: a fourth lifecycle status (waiting is a badge), typed
file refs, ETags (an
`updated_since` poll is enough), a claim history (the current holder only).

**The second sweep (2026-10-05, same agent, three reports):** `estimated`
echoed on every entry (`Json.entry/1`: actor, note_uuid, model, estimated)
and kept through a note's usage; `GET /entries` and `GET /tasks/{id}/entries`
(the read behind a correction); `/me.features` is the whole gates map;
`subproject` (`{completion, caught_up, completed_at}`) on a nested row;
`GET /events`, `GET /events/{id}` (`Web.Api.EventsController`, needs the
events extension); the briefing carries `client.interactions` (the Client
extension's provider, `since`-narrowed) and `events` (the next five).
**Task ↔ interaction**: first as a mention token appended to the
description, then (V20, below) as a join table with the token kept in step —
`interaction: <uuid>` on `POST`/`PATCH /tasks` (the provider's `get/2`
supplies the label), `tasks: [<uuid>]` on the CRM's interaction create/update
(`ProjectsLink.link_task/3`), `interactions: [uuid]` on a task, `tasks:
[{uuid, title}]` on an interaction. An extension's `api:`
may now be a LIST of providers (`Extension.normalize_api/2`); the CRM adds
`PhoenixKitCRM.CompanyApi` (`/ext/companies`, the client and its people, on
the interactions scopes). The UI: no progress bar on an ongoing project; a
nested ongoing row says Ongoing / All caught up.

**The panel's sweep of all that (2026-10-05, grok + zai on the surface,
codex on the repo) and what changed — chain V20:** wording ownership follows
the LAST human edit, not creation (`words_by_key_uuid`: the key that wrote
the title/description last, nil for a person's; the form's save clears it,
the API's text edits stamp it; `Json.may_edit_text?/3`); the task ↔
interaction link is a table (`phoenix_kit_project_task_interactions`,
`Projects.link_interaction/4`, `unlink_interaction/2`, `interactions_of/1`,
`tasks_for_interaction/1`; `POST`/`DELETE /tasks/{id}/interactions/{uuid}`)
and the token in the text is kept in step with it (`ensure_interaction_tokens/3`
after an API description rewrite; the token lives on the one-off TASK's
description, on the assignment's — with a copy of the library text — for a
shared task); claims hold for every move out of `in_progress` by another
actor, not only the start; every task-level API action rescopes to the
task's project BEFORE its feature and role gates (codex: a child's floors
were checked against the root); a checklist tick was one row-locked update
(gone with the checklist in V23); `ResourceLinks.visible_resource_uuids/2`
climbs the whole ancestry (a grandchild's records were invisible to a root
member); ledger reads say `limit`/`truncated`, task entries are queried by
`assignment_uuid`, amendments name the key in the trace, tokens/cost entries
take `amount` (`Ledger.update_amount/3`), a billable row is never removed
over the API (403 `billable_entry`); `updated_since` is inclusive; the
briefing orders mine → ready → waiting with `counts`, a `resume` pointer
(this key's latest note), `done_today`, `caught_up_since`, and summarises
children in one pass. Not done: a batched "latest note per task" (50 open
tasks = 50 comment reads; acceptable at one briefing per reset).

**Round four (2026-10-05, the agent's third report):** the interaction
lookup for a task in a sub-project walks up the parent chain within the
key's reach to the project that holds the client (`interaction_label/2` in
`TasksController`), and `POST /tasks` checks the interaction BEFORE creating
the task (404, never a 201 without the link); `now` is floored to whole
seconds wherever a poll reads it back (`updated_at` has no microseconds);
`Json.entry/1` says `billable`; the briefing's client lines drop the bodies.
**A deploy trap:** the extension registry is cached — after a provider
change lands on dev, `Extensions.Registry.refresh()` over the node (the
`/ext/companies` rows vanished from the guide until it ran; the CRM extension
declares `api: [ProjectApi, CompanyApi]` and the stale list held one). The
"events" extension was off on that project although it had a planned event —
switched on by hand.

The earlier list, for the record:

- **Sub-items**: a `parent_uuid` on a task or a checklist — a sub-project per
  client question is too heavy (its own workflow status and ledger).
  *(First answered with the checklist; since V23 with real subtasks.)*
- **Project-level notes**: `POST /notes` beside `/time` and `/usage` — half a
  day's report is not about a task (decisions, research, the in-flight block).
- **A briefing read**: `GET /notes?since=` or one call returning the open tasks
  with `direction` and `latest_agent_note` — recovery after a context reset is
  one GET per task today; `last_outcome` and a direction flag on list rows.
- **A waiting state** for a task blocked on someone else (`outcome: blocked`
  on a note is only a claim).
- **Claiming**: `/start` could record the key that started a task and the row
  show it — two sessions can start the same task.
- **Wording protection**: record who created a task; let an agent edit only
  its own titles (the key carries the person's role, so PATCH can reword a
  person's text).
- **Corrections**: a manager's reversing ledger entry (append-only with no
  void leaves a wrong row forever).
- **Polling**: `updated_since` or an ETag on `GET /tasks`; `position` on
  `POST /tasks`; tags and a `source` ("from the client"); file refs beyond
  URLs; no API delete (test rows are cleaned up in the UI).
- **The completion climb**: completing the only task of a test sub-project
  completed the client project (the parent's own rows were all done). The UI
  does the same; whether an API completion should stop at the sub-project, or
  whether a project with no open rows of its own should complete at all, is
  the open question. Documented in the guide for now.

### Tasks under tasks — the API (V23, 2026-10-14)

Max, 2026-10-14: *"let's make proper subtasks because we want flexibility"*.
A task (`Assignment`) may sit under another task of the same project
(`parent_uuid`, any depth; a trigger refuses another project's task and a
loop). `position` stays ONE depth-first order for the project. The V19
checklist is gone: V23 converted every item into a subtask of its task and
dropped the column; its API went with it, no compatibility layer (the
agent guide was rewritten instead). `PhoenixKitProjects.Outline` holds the
shape, the tick rules and the writes; `PhoenixKitProjects.Outline.Api` what
the HTTP layer needs (`info/1` — one read of the shape per list, so
`Json.task/5` can say where each row sits; `batch_create/4`).

- **On every task's JSON**: `parent_task` (the parent's ref or null —
  `parent_ref` keeps its old meaning, a sub-project row's own place),
  `depth`, `subtasks: {done, total}` over the LEAVES of its branch;
  `subtask_refs` (direct children, in order) on the detail.
- **Writes**: `parent` on `POST`/`PATCH /tasks` (a ref or uuid of an
  accepted task row of the same project — never a sub-project row, 409;
  null moves to the top level; through `Outline.move/3`, so the branch moves
  with it); `POST /tasks/{id}/move` `{parent?, after?}` (absent parent =
  stay, null = top; absent after = last, null = first; 409 `cycle`);
  `POST /tasks/batch` `{lines, parent?}` — ≤ 500 lines, strings or
  `{text, depth?, done?}`, one transaction under the project lock, one
  broadcast, an activity row per task; `DELETE /tasks/{id}` answers 409
  `has_subtasks` (with the count) unless `cascade=true`, refuses when a
  sub-project row is under it, and applies the `delete_tasks` policy to
  every row it would take.
- **Reads**: `GET /tasks?parent=none|<ref>`; the briefing lists TOP-LEVEL
  open tasks (each with `subtasks`) plus whatever this key has in hand at
  any depth, so one parent with thirty subtasks cannot fill the cap;
  `open_with_subtasks` counts every open row.
- **Transitions** report `also_changed` — how many OTHER rows the tick rules
  moved (`Outline.Api.statuses/1` before and after; cheap, one select each).

### Tasks under tasks — the model and the typed list (V23, 2026-10-14)

The boss's ask, in Max's words: *"when he creates a simple to-do, he doesn't
even need to go through the add task pop-up… basically a text field that he
can just hit enter… and that would be a new task"*; then *"let's make proper
subtasks because we want flexibility"*. Decided with Max and a codex/zai/grok
panel the same night (answers in Max's review folder, `subtasks-plan-*`).

**The model** (`PhoenixKitProjects.Outline`):

- `parent_uuid` on a task row; same project, never its own ancestor — a
  trigger (`pkp_assignment_parent_check`) holds both, so no insert path can
  skip them. A subtask is a whole task (number, owner, dates, hours).
- `position` stays ONE order per project, written **depth first**: a parent
  is followed by everything under it. Readers that only sort by position
  stay sensible; readers that need the shape call `Outline.walk/1`. Every
  write of the shape goes through `Outline.write_order/2` (it clears changed
  parents before setting them, so a swap never passes through a cycle).
- **Counts count leaves** (`Outline.leaves/1`, `Projects.leaves_only/1` in
  SQL): a task with subtasks is the sum of them, never a unit itself.
- **Tick rules** (`Outline.settle/3`, called from `update_assignment_status/2`
  and `update_assignment_form/3`, so every path gets them): ticking a task
  ticks everything open under it (a sub-project row is left to its project);
  the last subtask ticked ticks its parent unless
  `settings["outline"]["complete_parent"] == false`; reopening a subtask
  reopens every done ancestor (to `in_progress`); unticking a parent touches
  nothing below. After a change of the shape (`settle_tree/3`) only a parent
  whose subtasks that write changed ticks, so one reopened by hand stays open.
  So does one the conditions or the order held, when the write frees it by
  closing another parent: nothing on the row tells the two apart, and a person
  closes it. The page asks first when the tick would close other people's
  subtasks (`complete_or_ask/3`).
- **Held tasks**: `review_status: "removed"`. A line taken out of the typed
  list whose task carries something (`Outline.protected?/2`: hours, notes,
  discussion, description, owner, dates, estimate, dependency, begun, from
  the portal, a library task) is held, out of every list and count like a
  pending request, and shown under the list with Restore / Delete. A plain
  one-off task is deleted outright. A held row whose id comes back in a
  line is revived in place — that is how cut-and-paste MOVES a task.
- Deleting a task deletes what is under it (`Projects.delete_assignment/1`,
  deepest first, so a sub-project row tears its project down and portal
  files go).
- The V19 checklist is gone: V23 converted every item to a subtask.

**The list** (`Web.OutlineList`, hooks in `priv/static/assets/phoenix_kit_projects.js`,
shipped through `js_sources/0` as `PhoenixKitProjectsHooks`):

- **Text face** (`PkpOutline`): the whole list is one contenteditable; every
  line element carries its task's uuid. The browser only edits text INSIDE a
  line — every structural edit (Enter, Backspace at a line start, a deletion
  across lines, paste, cut, Tab, Alt+arrows, undo) is done by the hook on
  the elements, so an id can only move with its line. After a pause the whole
  list goes to the server as `outline_sync` (lines + every id the browser has
  been shown); `Outline.sync/4` creates, renames, revives, deletes or holds,
  and rewrites the order. Only a task the browser KNEW and no longer lists is
  taken as removed. Server pushes (`pkp_outline:lines`) are applied when the
  browser is idle. Cut/copy put plain indented text on the clipboard plus an
  `application/x-pkp-outline` payload with the ids.
- **Cards**: the old rows, nested by depth, foldable, a "3/7" count, titles
  typed in place (`PkpTitle`: Enter adds the next task, Tab nests, Backspace
  on a fresh empty one drops it, a multi-line paste adds a task per line).
- **Which face**: `settings["outline"]["style"]` — `auto` (text while no row
  feature is on — in_progress, assignees, priorities, labels, estimates,
  progress, dependencies, scheduling, ledger — and no sub-project row),
  `text`, `cards`. `settings["outline"]["row"]` keeps chosen features off the
  cards (they stay in the form). A template is always cards.
- The board shows top-level tasks only, each with its subtask count; the
  timeline nests; calendars show a subtask only when it has its own date.
- Feature flag `subtasks` (default on): off, Tab does nothing; existing
  subtasks keep their place.
- **Known limit**: two browsers typing at once — a task deleted in one can
  come back as a NEW task if the other was mid-typing when the delete
  arrived and still has the line (its id is no longer the project's, so the
  line reads as new). Low odds; the alternative (refusing unknown ids)
  breaks undo of a delete.

### Short names: a project's key, a task's ref (V22, 2026-10-10)

The boss, via Max: *"everything uses the UUID, which is very not user
friendly. Ideally, we'd have better internal structures, kind of like Jira
style."* The plan went to codex, grok, zai and gemini first; what they
agreed on is what is built, and where they corrected it is marked.

- **A project has a `key`** (`ACME`, 2–10 of `A-Z0-9` with a letter) and
  **a task a `number`** in its project; `ACME-42` is the task's **ref**
  (`PhoenixKitProjects.Refs`: the shape, the one strict parser — a uuid, a
  key or `KEY-number`, nothing looser — and the key a name suggests). The
  uuid stays the identity of every row and valid everywhere; code that
  STORES a pointer stores the uuid.
- **Refs in text** (`PhoenixKitProjects.RefText`; Max, 2026-10-11: *"in the
  text you would be able to use something like #test-001 instead of
  #555-66-66…"*). The stored form of a link stays core's mention token
  (it points at the uuid, so a renamed key or a moved project breaks
  nothing); what changed is the edit box. `expand/1` turns a typed
  `#KEY-42` / `#KEY` that names a real task or project into its token,
  labelled with the ref only, and runs as a `prepare_changes` of the three
  description changesets (`expand_on_write/2`: `Task`, `Assignment`,
  `Project`, their `translations` too) and on a note's body — on the WRITE,
  never on a form's validate, so the text does not change under the cursor.
  A ref resolves only for a DECLARED writer (`RefText.put_writer/1`, in the
  process dictionary): `Web.Helpers.assign_embed_user/2` declares the
  viewer's scope for every LiveView, `Web.Api.Auth` the key's reach; a
  process that declared nobody (the public portal, a job) expands nothing,
  and tests that write fixtures directly declare `:all`. Without this a
  typed `#SECRET-7` said whether it exists (codex, 2026-10-13).
  `collapse/1` shows project and task tokens as refs again; the forms hold
  the record collapsed (`collapse_fields/2`), so an untouched description
  is no change. `Web.Mentions` replaces `use PhoenixKit.Mentions.Live` in
  the two forms: the same typeahead, but a picked project or task inserts
  `#KEY-42`. Neither direction asks who is looking — see the moduledoc for
  why that leaks nothing. The comments module's box does the same through
  its `text_transform` attr (comments ≥ the release carrying it; an older
  one ignores the attr: a picked ref keeps the long token and a typed `#ACME-42` stays plain text): every thread this module
  embeds, except the public portal's, passes `&RefText.comment_text/2`
  (`:write` expands, `:edit` collapses the edit box and a `#` picked in the
  rich editor; a pick in the plain textarea still inserts the token, which is
  stored as is). The reopen reason and the hand-off notes the page writes
  through `create_comment/4` (and the API's reopen reason) are expanded
  where they are written.
- **One key per project, sub-projects included** (all four seats): a
  sub-project can be moved out or under another project, and its refs must
  not change when it does. A sub-project's row on the parent's list is
  called by the CHILD's key (`Assignment.ref/1`); its own place in that
  list is `row_ref/1` (grok: an agent handed the row's number would log
  work against the linking row).
- **The database owns both rules** (codex, grok, gemini: the next insert
  path will not call the context function). `phoenix_kit_project_keys` is
  every key any project has had; a trigger on the projects table registers
  a key when it is set and refuses another project's, raising the
  registry's primary-key name so `Project.changeset/2` reports it as a
  unique violation. A row outlives its project: a renamed-from key keeps
  resolving (`Projects.project_by_key/1`, `former_keys/1`) and neither it
  nor a deleted project's key is ever handed on. A second trigger numbers
  every new assignment from `phoenix_kit_project_task_counters` — its own
  table (grok), so numbering never locks the project row a form is saving.
  Numbers are never reused.
- **Where a key comes from.** `Projects.create_project/2` suggests one from
  the name for a real project (`ACME Manager` → `ACME`, `3D editor` →
  `3DE`, `PhoenixKit` → `PK`, `Kitchen` → `KIT`, a taken one → `KIT2`); the
  form shows the suggestion and takes a typed one; a project inserted with
  none gets a placeholder from a sequence (`P7`, and `TPL7` for a template,
  which therefore never squats a key a project would want — the panel's
  answer to "should templates have keys"). An emptied key field never
  renames a keyed project (`keep_key_when_blank/1`).
- **Lookups take either.** `Projects.get_project/1` and `get_assignment/1`
  answer for a uuid or a ref and `nil` for anything else (they used to
  raise on a non-uuid), so every page's `:id` segment and every API path
  param resolves both. Resolve first, then authorize: a foreign ref is the
  same not-found as an unknown one.
- **Where it shows.** `Paths.*` take a project struct and then spell the
  key (`/admin/projects/ACME/tasks?task=ACME-42`); the project page mirrors
  that address into the bar; `<.ref_chip>` on task rows, board cards, the
  sub-project row, the page header and the task drawer; the `#` search
  finds a typed ref; a link to a task carries it. The API answers `key`,
  `ref`, `number`, `parent_ref` and its guide has a "Short names" section.
- **Is a key free?** `Projects.key_taken?/1` — true for a key a live project
  holds or the registry remembers (renamed away from, or its project
  deleted); normalised like `Refs.normalize_key/1`. A host that builds keys of
  its own checks it before `create_project/2`; check-then-create is still a
  race, and the changeset's `constraint: :unique` error stays the authority.
- **Tests that create projects by name are not async.** Two sandboxed
  transactions inserting the same suggested key wait on each other at the
  registry and deadlock once each creates a second project;
  `fixture_project/1` passes a key of its own (`DataCase.unique_key/0`).
- **Not built, on purpose:** a ref for anything but projects and tasks
  (the panel: notes, ledger rows and events are quoted as their task);
  moving a task between projects (when it comes: a new number in the
  destination and the old ref kept as an alias, never a renumber);
  releasing a key on archive.

### Moving a project in the tree (2026-10-10)

Max could not find how to take the "3D editor" sub-project out of its
parent: the only way was "Make standalone" in the row menu of the PARENT's
task list, and it left the project with no members, none of the parent's
modules and its agent's key behind.

- `Projects.move_project/2` — to the top level or under another project,
  in one transaction under the sub-project link lock (from one parent to
  another in one step; a refusal rolls the old link back).
- `PhoenixKitProjects.ProjectMove` — `preview/2` says what the old parent
  has that the project does not (members, module rows, the live keys of
  its ancestors, which reach it only while it is nested there) and where
  it could go; `run/4` checks the mover (`:edit_settings` on the project,
  `:edit_tasks` on a new parent) and carries what was ticked, each thing
  only where the mover may grant it. `ApiKeys.carry_grant/4` gives a key
  the moved project's grant and keeps its token. `preview.links` counts the task ↔
  interaction links that point at an interaction logged OUTSIDE the
  project (the interactions provider's optional `projects_of/1` says
  where); the dialog says they keep opening while the project has the same
  client, and warns when it would be left with none. The CRM side of that
  rule: a project reads what other projects logged with its client company
  (`Interactions.list_for_project/2` `client:`), and writes only its own.
- `Web.Components.MoveProject` — the dialog, in `ConfirmAction`'s shape
  (one modal, one event clause per page): on the project's own ⋮ menu, on
  a sub-project's row ("Move out…") and on a row of the projects list.

- **Host move lock.** `config :phoenix_kit_projects, move_lock: {Mod, :fun}`;
  `Mod.fun/1` gets a LIST of `%Project{}` and returns `%{project_uuid => reason}`
  for the ones that must stay where they are (reason: a string shown to the
  user). One call per page load — `PhoenixKitProjects.MoveLock.reasons/1` — and
  the pages keep the answer in a `:move_locks` assign, so the hook can answer
  with one query and HEEX never calls it per row. Unset = nothing locked. A hook
  that raises, exits or returns a non-map fails OPEN (nothing locked,
  `Logger.warning`), like the other host hooks. Enforced in
  `ProjectMove.run/4` (`{:error, {:locked, reason}}`), by `MoveProject`'s
  `move_project_open` (no dialog, a flash with the reason), and by the «Project
  to nest» picker in `AssignmentFormLive` (locked projects are not offered and
  `save_subproject` re-checks), and by the `detach_subproject` event ("Make
  standalone" — no menu entry renders it any more, but the handler is alive). The
  hook runs on every reload of the list and the project page, so it must be fast
  (one query for the whole list). A config value that is not `{Module, :function}`
  is ignored with one warning. The three «Move…» entries render
  `MoveProject.locked_menu_item/1` — a greyed `<li aria-disabled="true">`
  with the reason as `title` and no `phx-click`. `Projects.move_project/2` and
  `link_subproject/2` stay policy-free: the lock is a rule of the screens and of
  `ProjectMove`, not of the context.

### Waiting / ready, deadlines, real times and the Time page (V26, 2026-10-29)

- **Four statuses**: `waiting` (idle — nobody is asked to do it yet; the
  default for a new task), `todo` (shown as "can be started"), `in_progress`,
  `done`. Moving a task between `waiting` and `todo` logs
  `projects.assignment_made_ready` / `_made_idle`; `Handoffs` tells the people
  a task becomes ready for (`projects.assignment_ready`). Completing a task in
  `ProjectShowLive` opens the **next-up** dialog: which tasks it unlocks, who to
  tell, which to keep idle (`Handoffs.would_ready/2`, `with_overrides/2`).
- **V26 columns** — on the assignment: `deadline` (`TIMESTAMPTZ`, "by when";
  the only thing that makes a task overdue, `Assignment.overdue?/2` /
  `deadline_state/2`, indexed `(project_uuid, deadline)`), `started_at` (when
  work really began, beside `completed_at`; NULL for tasks started before
  V26 — never guessed), `start_time` / `end_time` (an optional wall-clock time
  on the planned days, zone-free like the dates). On the project:
  `external_url` / `external_label` — a link out (http(s), or a local path
  checked with `Routes.local_path?/1`). The real times are corrected through
  `Projects.correct_assignment_times/2` (`Assignment.times_changeset/2`).
- **Task view** (`Web.AssignmentViewLive`, `Paths.view_assignment/2`, hidden
  admin tab `…/:project_id/assignments/:id`): read-only view of a task that the
  drawer opens from the list, board and calendar; "Edit" swaps the drawer frame
  to `AssignmentFormLive` (`PopupHostLive` `:swap`). Its next-step buttons are
  sent to the page under the drawer with `WebHelpers.emit_intent/3` — only
  `ProjectShowLive` listens for them, and only for its own viewer's
  (`user_uuid` on the intent): a host topic shared by everyone who has the
  record open reaches every viewer's page.
- **Task form**: tabs, a live header, an assignee search
  (`Assignees.search_assignees/3`, `recent_for_viewer/4`); faces of the
  assignees come from `Assignees.faces/2` (batched, through the `People`
  shadows) and render with core's `user_avatar`.
- **Board**: columns are SortableJS lists driven by the `PkpBoard` hook
  (shipped in `js_sources/0`, Sortable loaded through core's
  `PhoenixKitLibraries.loadVendored`); a drop sends `board_move`, which
  re-checks the rights on the server. Task connections are drawn on hover by
  the `PkpLinks` hook.
- **Time page** (`Web.TimeLive`, admin subtab `projects/time`, `Paths.time/0`):
  per person, for a day or a week, each task's planned span against what
  really happened (`started_at` → `completed_at`), the late part past the
  deadline and the logged time. `TimeBoard.build/4` is pure (tests feed it
  structs), `load/4` reads the projects `Hours.visible_project_uuids/1` lets
  the viewer see. Work hours for walking a deadline back by its estimate are
  08:00–17:00.

### A task's own dates (V21, 2026-10-06)

Max: *"build a start date and an end date."* Until V21 a task's days were
only ever computed — duration plus its place in the order, walked from the
project's start by `ScheduleLayout` — and an ongoing project has no start
to walk from, so nothing there could carry a date.

- **Two optional columns on the assignment**, `start_date` and `end_date`
  (`DATE`: a day, no time and no zone — "by Thursday" is Thursday wherever
  the reader sits). Either may stand alone; a check constraint and
  `Assignment.validate_dates/1` keep the end from preceding the start.
  They are ordinary form fields (cast in `changeset/2`), ungated like
  `waiting_on`: blank costs nothing on the row.
- **`Assignment.overdue?/2`**: since V26 the task's `deadline` has passed
  and the task is not done (the end date alone no longer makes it late). The row's date badge turns red on it; the API answers it as
  `overdue` and counts it in the briefing.
- **The schedule honours them** (`ScheduleLayout.pin_dates/2`): a dated
  task sits on its days instead of where the walk put it — both dates:
  that range; only a start: its computed length from that day, one day at
  least; only an end: that one day. The walk itself is not moved (the
  order still says what follows what), and every ancestor sub-project's
  span is widened to cover it. A pinned span carries `pinned: {from, to}`;
  `CalendarDisplay.task_events/4` draws those days as they are rather than
  converting the instants into the viewer's zone (which added a day east
  of UTC and lost one west of it — the test walks four offsets).
- **API**: `start_date` / `end_date` on create and PATCH (`YYYY-MM-DD`;
  null or empty clears; anything else, or an end before the start, is a
  422 before any write), both plus `overdue` on every task row and in the
  briefing, `counts.overdue` there, and `GET /tasks?due_before=<day>`.
- **Assignee over the API (2026-10-07)**: `Web.Api.Assignee` reads
  (`to_json/1`), sets (`attrs/2` from a request's `assignee`: `me`, a
  person's uuid, `{"team"|"department": uuid}`, null) and filters
  (`filter/3`); `GET /people` lists who a task can be for, names only.
  The feature and the `assign_tasks` action are checked only when the
  field is sent. Nothing is assigned by default.
- **A link to a task opens it (2026-10-07)**: `ResourceLinks` resolves a
  task to `<project>/tasks?task=<uuid>#task-<uuid>`; `ProjectShowLive`
  rings the row (`focus_task/2`, widening the lens if it hid the row) and
  hands `PopupHostLive` an `"open"` session entry, which it sends itself
  as an `:opened` once subscribed (no race with the page's own broadcast).
- **Ongoing on the start bar (2026-10-07)**: the Ongoing / All caught up
  badges sit on the start bar, which for an unstarted ongoing project is
  only the Start button (no "set up tasks, then start"); the header keeps
  them only when the project has no lifecycle. The list's connector rail
  needs two rows: through a lone sub-project it read as a dependency.
- Not done: dates on a sub-project's row (its span is its children's), a
  date on a library task (a template has no calendar), and a "due this
  week" view in the UI — the calendar and the badge are the view for now.

### Task notes: the long record, apart from the discussion (2026-10-05)

Max: an agent "would want to write as much information as possible … but
it becomes something a human would never read"; keep the description the
TLDR, fold the long record away, keep a running token total per task, and
track the handoffs ("the boss says no, that's wrong; the second person
redoes it") so the next worker reads the original reasoning AND the new
direction. `TaskNotes` is that record: comments on the anchor type
`project_task_notes` (the discussion stays on `assignment`), one note
profile validated in the context and nowhere else — `kind` (`agent_note`
via the API, `note` by a person, `redirect` by a person only), a required
one-line `summary` on agent notes and redirects, `outcome` (a claim about
the attempt, never the task's status), `refs` (`{type, id, url?, label?}`
per note — shape-validated, never fetched, free slug type), `next_steps`,
and `usage` whose figures are LEDGER rows written in the same transaction
(`metadata.note_uuid` on the rows, `usage.entries` on the note; totals are
sums over the ledger, never over the note). The note's author is the
key's accountable person with the key's name pinned as display name. The
API: `GET/POST /tasks/:id/notes`; `GET /tasks/:id` leads with `direction`
(the latest redirect), `last_outcome`, `latest_agent_note`,
`display_summary` (description → redirect → agent summary) and `totals`.
On the page: a second drawer button on the task row (cpu-chip icon, note
count, tokens), the comments component on the notes anchor with the
usage / outcome / redirect lines as decorations, a "Change the direction"
form (a redirect) and "Use as description" (adopts the latest summary,
logged as machine-made when it was an agent's). Panel (grok, zai, codex,
2026-10-05) shaped it: summary required, refs per note not per task, a
typed redirect the task surfaces first, usage never stored as a second
total. Known gaps, deliberate: the idempotency record is stored after
the transaction (a crash in between can double-count on retry); a note's
author may edit or delete it through the comments UI (the ledger rows
stay); Summarize through the AI module is not built — `display_summary`
and "Use as description" are the honest TLDR until it is.

### An extension's record on the API (`/ext/:resource`, 2026-10-05)

Max: "make sure that all the stuff is editable via the API because my AI
knows stuff about the meeting". A meeting is the CRM's row, and this
module never names a CRM function — so an extension may put ONE of its
records on this API by declaring `api: Module` in its
`phoenix_kit_project_extensions/0` map; the module follows
`Extensions.ApiProvider` (`resource/0`, `scopes/0`, `action/0`, `list/2`,
`get/2`, `create/2`, `update/3`, `docs/0`). `Web.Api.ExtController` serves
`GET/POST /ext/<resource>` and `GET/PATCH /ext/<resource>/:id` with the
usual three checks first — the provider's scope (its scopes join
`ApiKey.scopes/0`, so the key panel offers them), the extension enabled on
the project (else 403 `feature_disabled` naming the extension key), the
key's role at the provider's action (an action an installed extension
declares in `permission_actions` floors at member — `Authz.floor_for/2`'s
"future refinement", done) — then `apply/3` into the provider with a
`ctx` (project, key, accountable person, agent actor). The provider's
`docs/0` rows join `Docs.endpoints/0`, so `llms.txt` and `openapi.json`
carry the resource. `Extensions.config/3` is what a provider reads to know
the project's client. The CRM's `PhoenixKitCRM.ProjectApi` is the first:
`/ext/interactions`. `test/phoenix_kit_projects/web/api_ext_test.exs`
proves the mechanism with a fake provider registered through
`config :phoenix_kit_projects, :extension_providers`.

### Tasks and `#` mentions

A task's description goes through core's mentions (`<.translatable_field
… mentions>` in the form, `<.mention_text>` on the page) and — since the
CRM's meetings asked (2026-10-05) — is INDEXED too: the assignment form
(`sync_task_mentions/3`) and the API's create/update call
`PhoenixKit.Mentions.sync("project_task", assignment_uuid, description)`,
so a task whose text carries `#[crm_interaction:…|…]` is listed on the
meeting through `Mentions.list_backlinks/3`. Before that only sub-project
and project descriptions were synced; a `#` in a task rendered as a chip
and was never a backlink. `AssignmentFormLive` `:new` takes a
`description` param next to `title` for exactly this (the CRM's "Add task"
pre-fills the chip). The link is the text: edit the chip out and the
backlink goes with it (panel 2:1 against an extra origin field).

Idea, not built (2026-10-05, Max: skip for now): **webhooks** on task events,
so an agent is handed a task instead of polling — the module already
broadcasts every task change on `PhoenixKitProjects.PubSub`, so a webhook
would be a subscriber that POSTs to a URL stored on the key (with a signing
secret, retries with backoff, and a delivery log). Until then an agent polls
`GET /tasks?status=open` no more than once a minute.


| Feature | The constraint that must hold | Guide |
|---|---|---|
| Embedding via `live_render` | Every LV is embeddable and must stay so — an LV that exports `handle_params/3` cannot mount off-router. The host passes identity, the host authorizes. | [`dev_docs/guides/embedding.md`](dev_docs/guides/embedding.md), [`dev_docs/embedding_audit.md`](dev_docs/embedding_audit.md), [`dev_docs/embedding_emit.md`](dev_docs/embedding_emit.md) |
| The project page, list pages, breadcrumbs | Every tab target is validated against the feature map / contributed tab list — a forged `switch_tab` lands on the list, never on a gated tab. Timeline and Calendar render the SAME `ScheduleLayout` walk, so they can never disagree about a date. | [`dev_docs/guides/project-page.md`](dev_docs/guides/project-page.md) |
| Quick-add and the add-task sheet | The write is ONE transaction that locks the project row (`FOR NO KEY UPDATE`, which still excludes other lockers but not an insert's foreign-key check) and does nothing else — broadcasts fire after commit, the activity log stays with the LiveView. The full form calls the same helper, so the two paths cannot drift. | [`dev_docs/guides/quick-add.md`](dev_docs/guides/quick-add.md) |
| Workflow statuses | Statuses cement at `started_at` and the source freezes with them: `save(:edit)` runs `Statuses.lock_status_source/2` server-side, so a crafted submit past the disabled control cannot change a started project's source. | [`dev_docs/guides/workflow-statuses.md`](dev_docs/guides/workflow-statuses.md) |
| Sub-projects | The child project is the source of truth; the parent's linking assignment carries denormalized rollup so every existing read site works unchanged. Exactly one of `task_uuid` / `child_project_uuid` (DB CHECK + changeset), at most one parent (partial unique index), `ON DELETE RESTRICT`. | [`dev_docs/guides/sub-projects.md`](dev_docs/guides/sub-projects.md) |
| Multilang user-input content | Non-translatable fields must be siblings OUTSIDE `<.multilang_fields_wrapper>` — the wrapper keys its id on `@current_lang`, so morphdom re-mounts everything inside on a tab switch and their state is lost. An `:edit` form opens on the viewing language (`mount_multilang(open_on: :viewing_language)`); `:new` opens on the main language, which holds the required fields. | [`dev_docs/guides/multilang-content.md`](dev_docs/guides/multilang-content.md) |
| Whiteboards | A board's shapes are core annotations anchored by `target_type: "projects_whiteboard"` + `target_uuid`; `file_uuid` stays nullable so file-backed boards keep rendering through the file viewer. | [`dev_docs/guides/whiteboards.md`](dev_docs/guides/whiteboards.md) |
| Dashboard widgets | One-way contract: this module never depends on `phoenix_kit_dashboards`. Every widget guards its reads behind `Helpers.available?/0` and `Statuses.available?/0` and renders an empty state rather than crashing the host board; a stateful LiveComponent's `render/1` returns a single static root. | [`dev_docs/guides/dashboard-widgets.md`](dev_docs/guides/dashboard-widgets.md) |
| History, hand-offs and notices | A project's story is READ, never copied: `History.list/2` merges the activity rows of the project and its tasks, the comments and the ledger at read time. Every status change passes `Handoffs.status_changed/2` from the two announce sites (`Projects.broadcast_status_changed/3`, `Outline.announce_status_change/1`) — a new status path must go through one of them. Notices are written per recipient in THEIR language (`Notices`); `Activity.log/2` decorates any entry with a `target_uuid` and writes history actions `permanent`. Times print in the viewer's zone (`L10n`, settled in `assign_embed_user/2`); a typed time is read with `L10n.from_wall/1`. | [`dev_docs/guides/history-and-handoffs.md`](dev_docs/guides/history-and-handoffs.md) |
| Schedule math and completion | Durations normalize to hours through `Task.to_hours/3` only; per-task `counts_weekends` overrides the project setting. Back into days only step by step (`WorkAmount`, `Task.to_days/2`), never a total by one divisor; `WorkAmount.text/2` is the one wording. Where the strict order acts on a started project, `ScheduleLayout` lays the tree out from the facts and `Schedule` says behind only when an open step is past what a person promised for it (`deadline`, own dates), else past the working day its planned end falls on. `recompute_project_completion/1` runs after every assignment status/progress/removal change. | [`dev_docs/guides/schedule-math.md`](dev_docs/guides/schedule-math.md) |

### System checks host contract (conditions the system answers)

A condition has a `mode` (`manual` | `system` | `system_or_manual`) and, for
the last two, a `check_key` the application declares. Nothing here names a
host concept (`host.*` are examples). The declaration, `translate/1`, the
degraded catalog and when the host is asked are in the moduledocs of
`PhoenixKitProjects.CheckCatalog` and `PhoenixKitProjects.SystemChecks`. What
a host has to do:

1. **Declare** `phoenix_kit_project_checks/0` (the shape is in `CheckCatalog`;
   the only param type is `:integer`). A check is off until the site switches
   it on.
2. **Answer**: `answer/1` is **pure** — it gets a batch and reads nothing of the
   calling process. It runs in a task of `PhoenixKitProjects.AskSupervisor`,
   3 s per batch. An API `transition` with an `Idempotency-Key` holds a pool
   connection for the whole question, so do not depend on a second one.

   ```elixir
   # [%{ref: 1, key: "host.paid_at_least", params: %{"percent" => 50},
   #    root_project_uuid: uuid, project_uuid: uuid}, …]
   %{1 => {:ok, true}}   # {:ok, false, "awaiting"} | {:error, term}
   ```

   The hint code (`[a-z0-9_]`, ≤ 64) is all the module stores and the API
   shows; `hint_text/1` words it, in the viewer's process.
3. **Supervisors**: `PhoenixKitProjects.children/0` returns `AskSupervisor` and
   `SignalSupervisor`. A host that does not collect module children starts
   them itself; without them nothing is asked. While the host is not heard
   (also when it is down or slow) a standing tick stays and a never-ticked
   `system` condition stays open: nobody can tick it by hand while its check
   is switched on. Say so in the release notes.
4. **Signal** what a check reads changing:
   `PhoenixKitProjects.SystemChecks.data_changed(project_uuid | [uuid])`,
   **after the commit**.

### What holds a step back: conditions and the strict order

`Gate` is the one place for the rule; every way to start or close a task (the
page, the board, the forms, the typed list, the API, a parent closing with its
subtasks) ends in it, and only a move forward is judged. A new way to change a
status goes through `Projects` / `Outline`, never past them.

- **Conditions** (`Checks`, the `conditions` flag). Off, none can be added; the
  ones a task has are shown, ticked, removed and enforced all the same. A copy
  of a task carries them unticked; a task made from the library takes its
  conditions only where the flag acts (`Checks.from_library/2`). The system
  neither ticks nor asks in an archived project.
- **The strict order** (`strict_order`, `Order`). A task cannot be started or
  closed while a dependency of it, of a task above it or of the block it sits
  in is open. Like `assignee_access`, `turn_passing` and `quick_done` it is off
  by default, not in "Full", and acts on everything below a project that turns
  it on: ask `Order.enabled_map/1`, never `Features.on?/2` of the one project.
  Where it acts, a dependency or a move that would close a circle through a
  parent is refused (`:dependency_cycle`); one nested in the typed list is
  not, and a circle that was there before, or comes with a template, stays.
  The chain is kept across a row that goes: one held out of the list is read
  through (`Order.waits/3`), one deleted or taken out is re-wired
  (`bridge_dependencies/2`), both by `Order.beyond/3`, which counts what the
  tasks above the row waited on and what was under it. The API names a
  blocker only to a key that may read tasks there (`Json.mask_refusals/2`).
- **The turn** (`turn_passing`, `Handoffs`) passes when the last thing a step
  waits on is gone, by a Done or otherwise: a dependency taken off, a step
  before it deleted, held or moved away, a block taken out of the project. A
  new write of that kind reads `Handoffs.held_up/1` before and calls
  `let_go/2` after. It is judged once per write, so several changes that
  belong together go in one `Handoffs.batch/1`. By itself it passes in a
  started project only, and never into an archived block (restored later, its
  first steps are let go by a person); the start opens the first steps
  (`release_first/1`) and tells nobody of them. The people inside a block hear that it is on hold
  and that it goes on, without the name of a task in a project they may not
  open.
- **A step that may not be needed** (`optional`, set on the task's form where
  the strict order acts). "Not needed" closes it: `status` is `done` and
  `skipped` is set, so what waits on it goes on. The order is asked, the
  conditions are not. A reopen takes the mark away.
- **What the page says in advance** (`Web.GateHints`). The page reads the
  conditions, the order and the switches once for all the projects it draws
  (`build_many/3`); keep it so, the reads must not grow with the sub-projects
  that are open. A step held back is `aria-disabled`, not `disabled`: the keys
  reach it, and where the press goes to the server it answers with the reason.
- **The next step as a button on the row** is drawn only where `strict_order` or
  `quick_done` acts; with both off a row is what it was before them. A flag may
  carry a `note`, one line under its name on the project's modules page and on
  the creation form: these two say it there.

### Inserting a block

`Projects.insert_template_copy/3` copies a root template into a project or a
template as a sub-project, its row the last one, with no dependencies. The
rights are the caller's to ask (`Web.InsertBlock.allowed?/2`). The template's
`settings` are cut down to how the block works; who may see or do what is the
new sub-project's default. Every step is copied as waiting, its conditions
unticked, with its description in every language and its priority; files,
deadlines, own dates and the repeat rule stay behind, as in a project made from
a template. Nothing is
released by the insert itself: with `turn_passing` the block's start (or the
end of what it waits on) lets its first steps go, elsewhere a person does. An
ongoing block starts at once. A block without a task is never done by itself and
holds what waits on it; the caption says so.

### Embedding host contract

The three tables a host app depends on. Full prose in
[`dev_docs/guides/embedding.md`](dev_docs/guides/embedding.md).

`live_render` session keys — all optional unless noted:

| Key | Applies to | Meaning |
|---|---|---|
| `"id"` | `ProjectShowLive`, `ProjectGanttLive`, `ProjectCalendarLive`, `ProjectHistoryLive`, form LVs on `:edit` | **Required.** String UUID of the record |
| `"project_id"` | `AssignmentFormLive` (`:new` and `:edit`) | **Required.** Owning project UUID |
| `"live_action"` | form LVs | `"new"` \| `"edit"`; defaults `:new`, resolved via `String.to_existing_atom/1` so unknown values fall back |
| `"template"` | `ProjectFormLive` `:new` | Template UUID that prefills the picker |
| `"view"` | `TasksLive` | `"list"` \| `"groups"`; defaults `"list"` |
| `"headless"` | `ProjectGanttLive`, `ProjectCalendarLive` | Drops the back-link when nested as a tab |
| `"wrapper_class"` | all | Overrides the outermost `<div>` class (default is the standalone-admin class) |
| `"locale"` | all | The page's language, a dialect (`L10n.current_content_lang/0`) or a base code: `maybe_put_locale/1` gives both Gettext backends the catalogue's code and keeps the full one for content reads. Absent is a no-op |
| `"current_user_uuid"` | all | The viewer's UUID **as a string, never a `%User{}`**. Absent/unknown/inactive degrades to anonymous, never crashes |
| `"redirect_to"` | form LVs | Path `push_navigate`d on save / mount-error instead of the admin default |
| `"dom_scope"` | `ProjectGanttLive`, `ProjectCalendarLive`, `ProjectHistoryLive` | A short lowercase word prefixed to the view's DOM ids, for a second copy of it on one page (the project page's side panel passes `"side"`); anything else is ignored |
| `"tab_url_sync"` | `ProjectShowLive` | Real boolean; **defaults `false`** in embeds — an embed must not rewrite the host's address bar |
| `"mode"` | all | `"navigate"` (default) \| `"emit"` \| `"popup"` |
| `"pubsub_topic"` | all | **Required** when `mode` is `"emit"` or `"popup"` |
| `"frame_ref"` | all | Race-safe pop identity, inherited from PopupHost |
| `"close_on"` | all | Subset of `["closed", "saved", "deleted"]`; defaults `["closed"]` |
| (their own session) | contributed extension tabs | Listed once, in `PhoenixKitProjects.Extensions.Extension`'s moduledoc ("Contributed tab LVs …with this session"); `ext_tab_session_test.exs` holds the hub's `live_render` to that list |

Emit-mode event vocabulary (UI-intent verbs, deliberately disjoint from
`PhoenixKitProjects.PubSub`'s content verbs so `handle_info` clauses never
collide):

```elixir
{:projects, :opened,  %{lv, session, frame_ref}}
{:projects, :closed,  %{frame_ref}}
{:projects, :saved,   %{kind, action, record, close, next, frame_ref}}
{:projects, :deleted, %{kind, uuid, close, frame_ref}}
{:projects, :dirty,   %{frame_ref, dirty}}   # unsaved edits ⇒ host makes the frame un-closeable
```

`record` on `:saved` is **`%{uuid: ...}` only**, never the full Ecto struct —
the payload rides a host-supplied topic that may be relayed over the
client-readable wire, and a preloaded record would leak PII. `close:` is
emitter-controlled and `PopupHostLive` pops iff `close: true` AND `frame_ref`
matches the top frame.

`PopupHostLive`'s own session keys:

| Key | Default | Notes |
|---|---|---|
| `"root_view"` | `nil` | The LV rendered as the host's base frame |
| `"placement"` | `"center"` | `"end"` renders every frame as a full-height right-hand sheet |
| `"max_width"` | `6xl` centered, `2xl` as a drawer | any core `max_width` value (`sm` … `7xl`, `full`) |
| `"url_param"` | `nil` (off) | Name of the HOST page's query parameter that carries the open task (e.g. `"task"`, `"pk_task"`; a letter, then letters, digits, `_`, `-`, at most 32). Absent or invalid: the address is neither written nor read |

`PopupHostLive` forwards `current_user_uuid` and `locale` into every child
session, so a popup-host integration passes the viewer's uuid once.
Under a nonce CSP the host wraps its `live_render` session in
`PhoenixKitProjects.Web.CSP.nested_session/1`:
without it the nested process has no nonce after the connect and a
`<style>` a later patch adds is refused.

**The open task in the HOST page's address is opt-in** (`"url_param"`, Max
2026-10-31: off by default, the host names the parameter; boss item 21 asked
for it inside the order page). With it, e.g. `"url_param" => "task"`,
opening a task's view or edit form `pushState`s `?task=KEY-12` (hook
`PkpDrawerUrl`, `data-param`), closing drops it, Back closes the drawer, and
the parameter present when the host mounts opens that task (`"pkp_url_task"`;
who may see it is the view's own check). Only that one parameter is touched.
Without it nothing is written to the address and a `"pkp_url_task"` event is
ignored. The module's own routed project page passes `"url_param" => "task"`
to its drawer, so `/admin/projects/<id>?task=KEY-12` works as before.

#### A project kept on a host record (an order): the `"embedded"` preset

A host that creates one project per record of its own (an order, a case)
passes the `"embedded"` feature preset, the "ongoing" choice and the
immediate start in the same attrs (boss item 16, 2026-10-31):

```elixir
PhoenixKitProjects.Projects.create_project(
  %{
    "name" => "#15-1 — Kitchen",
    "preset" => "embedded",      # any Features.presets/0 key; an unknown key is ignored
    "ongoing" => true,           # settings["completion"] = "manual": ends only when someone ends it
    "start_mode" => "immediate"  # the default; an ongoing immediate project is started at once
  },
  actor_uuid: user_uuid          # the creator's owner seat
)
# => {:ok, %Project{started_at: %DateTime{}, settings: %{"completion" => "manual", "features" => %{…}}}}
```

`create_project_from_template/3` takes the same keys (the preset's flags
and extensions win over the template's). String keys only. The preset's
flags are written into the new row's `settings["features"]` (flags the
caller passes there win); its extensions are set after the insert. **On:**
tasks, assignees, statuses with the in-progress step, dates and deadlines,
dependencies, subtasks, the task library, estimates, scheduling, Timeline,
sub-projects, Board, Calendar, the work ledger (time on tasks), the Files
extension, the All comments tab. **Off:** the project's general comments,
priorities, labels, progress %, time on the project as a whole, billable,
the dead `waiting` flag, whiteboards, events, the portal and its flags.
**Left as it is, else the site's default:** `conditions` (a site that turned
it on by default wants it here too). An existing project takes the preset
with `Features.apply_preset(project, "embedded", actor_uuid: …)` (flags and
extensions) or on its Modules page → Presets.

## Versioning & releases

SemVer. The version is single-sourced in `mix.exs` (`@version`); `version/0`
reads it at compile time and the behaviour test asserts against
`Mix.Project.config()[:version]`, so nothing else needs bumping.

Release procedure (the steps the maintainer runs):

1. Bump `@version` in `mix.exs`; add a `CHANGELOG.md` entry headed `## x.y.z - YYYY-MM-DD`.
2. `mix precommit` clean.
3. Commit (`"Bump version to x.y.z"`) and push; verify the push landed.
4. `mix hex.publish`.
5. Tag, matching the form of the newest existing tag (`git tag --sort=-creatordate | head -1` shows it), and push the tag.
6. GitHub release via `gh release create` if the repo does those (`gh release list` shows whether it does).

Tags are immutable pointers: never tag before the commit is pushed and the
publish has succeeded.

`priv/media/` is RUNTIME OUTPUT — the Storage module's local bucket writes
uploads there and a test run fills it. Hex resolves `files:` against the
working directory, not git, so gitignoring is not enough; `mix.exs` carries an
`exclude_patterns` entry for it. Run the suite before publishing and check.

## Pull requests & commits

- Commit messages start with an action verb (`Add`, `Update`, `Fix`, `Remove`, `Merge`).
- Version bumps and CHANGELOG entries land with the release commit on upstream, not in feature PRs.
- **Review files** (same rule as `phoenix_kit` core). Where a review goes depends on what was reviewed:

  | What was reviewed | Where the review goes |
  |---|---|
  | One pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
  | A release (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
  | Anything else (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in it starts with a real PR number. A review of anything that is not one PR goes to `release_reviews/` or `reviews/`. A review of several PRs at once writes one file per PR there and its summary in `reviews/`.
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by version (`1.2.0`, no `v`), `reviews/` by the day of the review and a topic (`2026-11-05-direct-commits`).
- **A release review is filed under the version it is for**, not under a date. The folder is made when the first review is written, and is used by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `GEMINI_REVIEW.md`, …) and never edits another agent's. A second review of the same thing by the same agent is a new section in its own file, or a file with the date in its name (`CODEX_REVIEW_2026-11-21.md`). `FOLLOW_UP.md` beside the reviews records how each finding was resolved.
- **A review is written to its file, not only said in the chat.** A review that fixed things names the commits.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`, `NITPICK`.

Module-local additions to that convention:

- `{pr_number}` is the bare PR number (`35-public-portal-review-queue`, not
  `projects35-…`) — the path is already scoped to this repo, and a prefix
  breaks the numeric sort. `{slug}` is short, lowercase, hyphenated, and
  describes the change rather than the review.
- Name a review for its author, not its stage: `phase1.md` tells a later reader
  nothing about who wrote it or whether to trust it. Put the phase in the
  document's heading instead. `REVIEW.md` is a review with no agent behind it;
  `AGGREGATED_REVIEW.md` is a synthesis sitting beside the originals rather
  than replacing them; `README.md` is the PR's own summary, not a review.
- Nothing review-shaped belongs at the repo root. Work that never was a PR
  still gets a folder here, keyed to whatever does identify it (a commit sha,
  or a plain name whose first paragraph states that it is not a PR folder).
- Commit the review folder. An uncommitted review is one `git clean` from gone.

### An extension's dated things on the Calendar tab (2026-10-10)

The CRM's plan for a client meeting stopped being a project event (CRM V9:
a plan is an interaction with `status: "planned"`), so it would have left
the project's Calendar tab. An extension declaration may now carry
`calendar: {module, fun}` (`fun.(project_uuid, from, until)` →
`%{items, truncated}`; item shape in `Extensions.Extension`'s moduledoc).
`Extensions.calendar_items/3` collects from the project's ENABLED
extensions, rescued per provider; `ProjectEventsLive` draws the items
beside the project's own events (grid id `"ext:<source>:<id>"`, accent
colour, a cancelled one greyed with ✕), lists the planned ones under
Upcoming, and opens one read-only with a link to the extension's own tab.
Nothing is copied: the tab asks on load, on a month change and when the
extension calls `Extensions.calendar_changed/1`
(`{:projects, :project_calendar_changed, _}` on the project topic). The
briefing gained `client.planned` (the provider's list with
`status=planned`); `GET /events` stays the project's own events.

### The events slice: called off, what happened, "Add to project…" (2026-12-22)

The panel's next slice from 2026-10-05, built:

- **Called off** (V31 `cancelled_at`): `ProjectEvents.cancel/2` / `restore/2`
  keep the row (the day was planned and did not happen) and log
  `projects.event_cancelled` / `_restored` to every member like any event
  change. On the Events tab and the project Calendar a called-off event is
  greyed and marked ✕, and it leaves Upcoming; the briefing's events skip it
  (`list_for_project(…, cancelled: false)`); `GET /events` carries
  `cancelled_at`.
- **Log what happened**: an event that is over (`ProjectEvent.over_at/1`)
  and not called off offers it in its detail, for a viewer with `:log_time`
  on a project that keeps time on itself (`ledger` + `project_time`). The
  form is prefilled with the event's length (an hour without an end) and its
  title; the entry is `Ledger.log_time/3` with `metadata.event_uuid`, dated
  from the event's start (an all-day one at noon of its first day; an end
  never later than now), and the
  detail lists what was logged against the event. Events stay the plan:
  nothing turns an event into a record.
- **"Add to project…"** beside "Add task" on the project page, in place of
  the "Add sub-project" button: Sub-project, every contributed tab that
  declares `add:` (the Events tab's "Event"; see `Extensions.Extension`),
  and "Time on the project". A tab pick re-mounts that tab under a new
  `live_render` id with `"intent" => "add"` in its session.
- **Log time takes a day**: the project page's Log time has a date (the
  viewer's today by default, never later); an earlier day is stamped
  `ended_at` at its noon in the viewer's zone, the Hours page's rule.
- **Legacy timed events** (typed before 0.32.0 read times in the viewer's
  zone, stored as if typed in UTC): never a migration — a site's operator
  runs `mix phoenix_kit_projects.shift_legacy_event_times --tz <zone>
  --before <when the fix went live there>` (dry run; `--apply` to move;
  `--except` for rows made right). `LegacyEventTimes` holds the rules; the
  run is recorded in the setting `projects_legacy_event_times_shifted`, and
  a `--force`d run leaves alone every row a recorded run moved or spared
  (the record keeps the runs before it under `earlier_runs`).

## Hours (2026-10-10)

`Ledger` writes, `Hours` reads. `PhoenixKitProjects.Hours` takes one filter
map (`filters/1`: projects or `:all`, a period, workers, a task, billable, the
viewer's offset) and answers `list/2` (a page of entries with who / task /
project resolved for the page), `summary/2` (totals, by worker / task /
project / day and the worker × day matrix — six grouped reads whatever the
size, pinned in `hours_test.exs` with `QueryCounter`), `timesheet/1`,
`workers/1` and `task_options/2`. Things worth knowing before touching it:

- **An entry counts on the day the work was done**: `ended_at`, else
  `started_at`, else `inserted_at` (`Hours.work_at/1`). The API's `occurred_at`
  is stored as `ended_at`, so a batch reported the morning after lands on its
  own day.
- **One person, one line.** A staff record linked to a user account folds
  into that user (`worker_index/1` answers the CANONICAL key), and a filter
  on either identity finds both (`expand_workers/1`). An agent is named after
  its API key, else the `api_key_name` its entries carry.
- **`minutes` is people's time, `ai_minutes` an agent's** — the split
  `Ledger.totals_for_project/1` makes.
- **Days are cut with ONE offset per read** (`Hours.Period.offset_seconds/2`),
  so a period across a daylight-saving switch has its days an hour off on one
  side; totals are unaffected. Core's per-instant `TimeZone` helpers
  (`date_start/2`, `local_date/2`) are within the core floor and would fix it.
- **Ask `Authz.can?/5` with the project STRUCT.** With a bare uuid the resolver
  cannot read the project's own "who can do what" floors and judges by the
  defaults; `Hours.projects_by_uuid/1` is the batched read the page uses.

`Web.ProjectHoursLive` is ONE LiveView in two places: the project's **Hours
tab** — a tab the Tasks extension contributes with `requires_flag: "ledger"`
(a tab-level key `Extension` keeps and `ProjectShowLive.ext_tabs_for/3`
honours through `Features.on?/2`), mounted with the extension-tab session —
and the admin subtab `projects/hours`, over `Hours.visible_project_uuids/1`
(`:all` for `projects.admin_all`, else memberships / grants / open projects
plus what is nested under them). Filters ride core's `UrlState` in `:history`
mode; only the routed page renders the sync hook, a tab leaving the address
bar to its host. Logging one's own time needs `:log_time`; logging for
somebody else, or changing another person's entry, `:edit_tasks`; an entry
already on an invoice is shown and never changed — not there, nor over the
API: `Ledger.update_time/3`, `update_amount/3` and `delete_entry/2` answer
`{:error, :invoiced}` (the API's 409 `invoiced_entry`), asked through
`Invoicing.invoiced?/1`, which fails CLOSED. An invoice Billing voided gives
its hours back (`Invoicing.release/3`, the project page's ⋮ Invoices dialog,
`:edit_settings`; only void or positively missing in Billing, never a draft in
Billing's trash — restore and void it there — and never when Billing cannot
be read), and Billing's durable `:voided` event does it by itself for a
never-sent effort draft (`billing_invoice_event_handlers/0`,
`Invoicing.BillingEvents`); a sent invoice's void and a refund are a person's
call. Each release logs `projects.invoice_released` with the entry uuids. The chart is server-rendered boxes (no JS, no new hook); its
colours are eight CSS variables on `.pk-hours-viz`. The report replaces the
page's content rather than opening a dialog (a dialog prints as its box):
`Hours.Report` builds the text and the CSV (formula-leading cells written as
text), the print rules hide everything but `.pk-hours-report`. On the API,
`GET /hours` is the same read (`Web.Api.HoursController`).

Not built: a running timer; editing an entry's day, note or person (the
ledger amends minutes and the billable flag only); a saved or scheduled
report; a true PDF file (the browser's print makes one).

## Boss review of 2026-10-30 (branch `feat/boss-review-1030`)

What the branch added, by where it lives — the `@moduledoc` of each is the
reference:

- **Repeating tasks** (`Repeats`, V28 `repeat_rule`): a done repeating task
  stays done and ONE new task (subtasks again, dates moved on) comes for the
  next date. `Repeats.next/2` runs from `Handoffs.run/1`, so every path that
  announces a finish (page, board, popup, form, API, tick rules, rollups)
  repeats; the rule is taken off the finished row in the same transaction
  that makes the next, so two finishes make one. A task made a sub-project
  loses its rule (`TaskConversion`). The control's "Every…" with a number or
  unit it cannot read is refused by the changeset, never read as "does not
  repeat". A repeating SUBTASK's next one goes under the nearest OPEN
  ancestor, right after the done branch (under a done parent the completion
  rules would reopen it). A month rule keeps its first deadline's day
  (`"day"` in the rule: 31 Jan → 28 Feb → 31 Mar). The occurrence is made
  under the project lock and announced after the commit.
- **A sub-project that finishes by itself** (`subproject_auto`) releases
  nothing on its own (Max, 2026-10-31: "go with b"). The page that handled
  the last Done wraps the step in `Projects.collect_finished_subprojects/1`
  (`ProjectShowLive.run_step/3`, every gated event) and opens the usual
  "next up" dialog (mode `:subproject`) for the rows the sub-project
  unlocks — in the parent project even when the Done was on the
  sub-project's own page; each row's release right is checked in its own
  project, Keep idle and the notify ticks work as for a task, Cancel leaves
  them waiting. The API, a job or any other process collects nothing, so
  nothing is released. Under `turn_passing` the turn passes all the same:
  the blocks behind the finished one are entered at once (no dialog lists
  them), and the waiting steps go on wherever no dialog holds them.
- **Access by a task** (`assignee_access`, opt-in, `AssigneeAccess`): someone
  with one task in the tree, by themselves or through a team or a department,
  reads all of it as a viewer does and works their own tasks; a mention of its
  records opens for them too (`ResourceLinks`). It is not a
  role, and the API does not read it. It stays after the task is done; it ends
  when they are taken off the task, when the account or the staff record is
  not active, or when the flag goes off. The flag's `note` says the same to
  whoever switches it on: change both together. The project page and the task
  window ask `:view` again before every click there (`Web.ViewGuard`).
- **"My steps"** (`MySteps`, the top of My Projects): the viewer's open steps
  in `Members.listed_projects/1` and the blocks inside, counted as
  `AssigneeAccess.tasks_among/3` counts them, with the SHOWN status (a step
  the strict order holds waits). Everything is read for all projects at once;
  keep it so, the page reloads on every burst of changes in or above its
  projects (`MySteps.around/1`), and on what can list another one. What is
  under way and what a step reads as is one rule, `OpenSteps` (over `Order.blockers/2`
  and `Handoffs.under_way/1`); a host asks `OpenSteps.by_root/1` for the
  steps that can be worked now in many projects. It checks no rights. A Done
  the viewer holds reads as held there, with Undo, and its outcome is said
  there unless the project page inside says it; a refusal stays until it is
  closed. The words and the button are `Web.HeldDone`, shared with the page.
- **The bell on My Projects** is core's own (`NotificationsBell`), embedded as
  `LayoutWrapper` does it: core draws it in the admin header only.
- **Done without the dialog** (`quick_done`, opt-in, off in every archetype,
  acts on the projects below): a Done is held for six seconds by `QuickDone`,
  one supervised process of the application, and then written by
  `ProjectShowLive.write_held_done/1` — the dialog confirmed untouched, run
  with no page, everything judged again with the person's rights read afresh.
  Never write it from the page or from the page's `terminate/2`: the page may
  be gone or be a nested embed. An application that stops in order has the held
  ones written first; a crash or a kill loses them, and the task stays open. The dialog stays where only a person can answer
  (`Handoffs.asks_someone?/2`: the turn does not pass and something would be
  ready, here or in a project above that this Done finishes), for "Done with a
  comment…" (`"ask" => "1"`) and in the typed list, which has no place for
  "Undo". The question is asked AGAIN at the write: two steps held together, or
  `turn_passing` switched off meanwhile, can leave a row to a person; the step
  is closed, the row stays waiting, and the page asks. The write acts as the
  role the person was acting in (`held.acting`), and refuses when that role is
  gone. A held step is found by its project, not by the rows drawn (folded
  blocks). A new thing the dialog does by default belongs in
  `confirm_next_up/4` / `after_done/3`, which both ways run.
- **Task ⇄ sub-project in place** (`TaskConversion`): needs `:edit_tasks` +
  `:create_tasks` on the project the row sits in (an expanded sub-project's
  task is converted in ITS project), and, back to a task, `:edit_tasks` in
  BOTH the project the row sits in and the sub-project (Max, 2026-10-31:
  "Go with B"). What waited on an open subtask waits on the new sub-project
  where the order is strict or the turn passes (`wait_on_block/3`), and keeps
  waiting on the row on the way back. The sub-project is archived as part of
  the conversion under that rule, not the owner-level `:archive_project`, and
  its tasks move into the list.
- **A task's files** (`Attachments.store_task_file/…`, V27,
  `Web.Components.TaskFiles`, registered in `FileReferences`): stored through
  core Storage in a folder per task; each upload, paste and removal re-checks
  `:upload_files` and the form's `WriteGate`; an add or removal broadcasts
  `:assignment_updated` so an open task view reloads. A picture in the
  description is kept by FILE, `![alt](pkfile:<uuid>)` (`InlineImages`):
  the changeset turns an app file address the editor wrote back into the
  reference, `RichText` resolves it for the reader by the text's HOLDER
  (`holder:`): a file the project holds — any task's own file, or one in
  the project's folder; the task library's folder for a library task — is
  signed for whoever may read the text while it is in Media (where only the
  uploader and an Owner/Admin may read, so the reader's own right showed it
  to nobody else); any other file needs the reader's own
  `Storage.authorized_url/4` (a private library's gets a time-window URL;
  one the reader may not open is left out). A shared API key acts for
  nobody: it gets the project's pictures and public ones, never its
  minter's storage rights. Lists read the pictures once
  (`InlineImages.urls_for/3`, `RichText`'s `urls`). The editor is handed
  the text resolved, with raw HTML shown as text (`DescriptionEditor.safe_content/1`:
  Leaf renders its markdown unsanitised). The reference names the file, not the task, so a
  repeat's copied description still shows it (the file rows stay with
  their occurrence). Removing an inline file takes it out of the text in
  every language; a picture pasted into a task not saved yet is refused
  with "Save the task first to add images" (the editor always intercepts
  pastes, so none lands in the text as a `data:` URL).
- **Project features with a site default** — see "Settings keys". `project_time`
  (time on the project as a whole) is enforced on the project page's Log time,
  on the Hours page (an entry with no task) AND on the API's `POST /time`
  (422 `task_required` while it is off — Max, 2026-10-31: "A"); `billable` on every write,
  and an edit where it is off keeps the entry's mark.
- **Shared form parts**: `TimeInput`, `DurationInput`, `AssigneePicker`
  (recent picks under the user's `custom_fields["projects_recent_assignees"]`,
  written with `Auth.merge_user_custom_fields/3`), `FormParts`,
  `DescriptionEditor` (Leaf) and `RichText` (sanitised markdown; mentions are
  put back after the sanitiser under a per-render nonce).
- **The "From library" picker** (item 27; the add-task form's library tab,
  `AssignmentFormLive.library_picker/1` + `LibrarySearch`): a focused search
  box (`LibrarySearch.filter/3`, diacritic-insensitive — "mootmine" finds
  "Mõõtmine" — titles first, then descriptions; typing replaces the blocks
  with one match list), then **Recent** (this viewer's last adds,
  `custom_fields["projects_recent_library_tasks"]`, written with
  `Auth.merge_user_custom_fields/3` by `LibrarySearch.remember/2`),
  **Often used** (`often_used/2`: library tasks named by the most project
  rows, at least two) and the whole library **A–Z under letter headings**
  (`alphabetical/2`; in Estonian Õ Ä Ö Ü after W). Checkboxes, ticked in
  order; the footer reads "Add N tasks". One tick is the form's own pick
  (its details and pulled-in tasks, as the old select); several are added
  in the order ticked, each with its library defaults. The search and the
  ticks belong to a hidden form of their own (`assignment-library-form-*`),
  so they never post with the task.
- **Hooks** (all through `js_sources/0`): `PkpDraft` (the outline's draft row,
  `phoenix_kit_projects_drafts.js`, global `PhoenixKitProjectsDraftHooks`),
  `PkpTabScroll`, `PkpDrawerUrl`, `PkpUrlMirror` (`phoenix_kit_projects.js`,
  `PhoenixKitProjectsHooks`).

## Boss review of 2026-11-18 (tim-dev, the fourth list)

What it changed, by where it lives — each module's `@moduledoc` is the
reference:

- **The task popup is centred** (`ProjectShowLive`'s `PopupHostLive`:
  `"placement" => "center"`, `"max_width" => "5xl"`), and it is the one
  popup per task: the row's comment button, the ⋮ "AI notes" item and the
  AI-time chip open it on that tab (`AssignmentViewLive` takes `"tab"` in
  its session or `?tab=` — `comments`, `history`, `notes` — and focuses the
  activity section). The notes tab carries "Change the direction" and "Use
  as description" (`save_redirect` / `adopt_summary`, `:edit_tasks` asked
  again at the write). The PROJECT's own thread is the side panel's
  Discussion; the page's old comments popup (`open_comments`) is gone.
- **A task's title opens it.** On the cards, a title is a text box only
  while it is the row being typed (`OutlineList`'s `outline_focus`: after a
  Tab or a split line); `outline_blur` turns it back into the link. Renaming
  is the pencil in the popup (`rename_start` / `rename_save`, the card
  title's rules: a one-off task with `:edit_tasks`, a library task with
  `projects.manage_library` too, and only while the title shown is the
  primary one).
- **Quick add at the top** (`PkpQuickTop` hook, `outline_quick_add`): one
  title, or a pasted list, each a task at the end of the top level; the
  reply's count and last title fill the note under the field, which keeps
  the cursor.
- **Card menus are native popovers** (`card_pop/1` + `PkpPop`): status,
  deadline and who-has-it open in the browser's top layer, so a faded
  card (`opacity-75` done rows, `PkpLinks`' half-opacity fade) can never
  paint over them; `popover="auto"` closes the others, Esc and an outside
  click close it; a `role="menuitem"` or `[data-pop-close]` closes it once
  used. Core's ⋮ `table_row_menu` was already top-layer.
- **The list keeps a readable width** (`max-w-6xl`), a row highlights on
  hover, and on `2xl` screens an optional side panel beside it
  (`side_panel/1`: Discussion, Activity, Timeline, Calendar — the Board is
  the page's own markup and is not offered twice) — collapsed by default,
  each viewer's choice kept in `custom_fields["projects_side_panel"]`
  (`%{"open", "view"}`, written with `Auth.merge_user_custom_fields/3`).
- **Destructive ×'s ask first**: the "depends on" chip (`remove_dependency`)
  and "stop tracking progress" (`toggle_tracking`) go through
  `ConfirmAction`.
- **The step into `todo` is named as the status** ("Can be started";
  `action_label(:allow_start)`).
- **Leaf** for the reopen reason, the redirect's reason and an event's
  description; a page answers `@`/`#` for its own `pkp-dialog-*` editors
  (`{:leaf_suggest, …}` → `DescriptionEditor.suggest/3`).
- **The task form writes nothing before Save** (item 8): waits-on,
  sits-under, the subtasks box and file removals are held (shown as they
  will be, marked "not saved"); a file stored in an unsaved edit is removed
  again on Close, or by `terminate/2` when the host closes the frame (✕,
  Back) — never on a dropped connection (`{:shutdown, :closed}` /
  `:parent_exited`), which `PkpKeepStack` restores the frame after. A held "Sits under", held dependencies and held new subtasks are
  dropped at Save when their feature was switched off meanwhile. Logging
  time and the portal switches stay immediate.
- **Assigning someone admits them** (`Members.admit_assignees/3`, from
  `create_assignment/2`, `create_task_with_assignment/4`,
  `update_assignment_form/3` and an accepted portal request's
  `review_assignment/3`): a person (or a team's / department's people)
  who cannot open the project becomes a `member`, told "you were added".
  The one rule is `Members.admit_users/3` (never a template, a deactivated
  or API-only account, or an existing seat — `add_member(only_new: true)`),
  which the Done / next-up dialogs use too. **Admission writes, logs and
  notifies, so it never runs inside a transaction:** a caller inside one
  (template clone, closure pull, the API's PATCH, the Done / next-up
  dialog's `in_one_write`) passes `admit: false` and admits after
  the commit. `Members.assignee_reach/2` labels people
  `:ok | :cannot_open | :no_login | :inactive` for the dialogs. A
  sub-project's own assignees (`Projects.update_project/2`) admit nobody. The notification types read plainly, each with an
  `example`; a dialog's comment and a reopen reason ride as the core
  notification quote (`Notices.with_quote/4`).
- **`PhoenixKitProjects.PeopleSource`** is the module's source for core's
  `PeoplePicker` (staff's teams, departments, people, and accounts without
  a staff record behind the "Create a staff record?" question).

## TODOs

- **Per-task "count as work hours" toggle + per-user work schedule.** The
  planned replacement for `planned_end_for/2`'s weekday-only approximation;
  design, migration scope and out-of-scope list are in
  [`dev_docs/guides/schedule-math.md`](dev_docs/guides/schedule-math.md).
  **Trigger:** the staff-side `Person.work_schedule` column ships in the same
  wave; neither side has landed, and they must ship together.
- **Drop the legacy `status` column** on `phoenix_kit_projects` in a future
  chain version if no string-lifecycle feature claims the slot (see
  Conventions).
- **Dashboards catalog strings are untranslatable from here.**
  `phoenix_kit_dashboards` translates provider strings through its own backend.
  **Trigger:** that helper honouring a provider backend.

## The projects list: columns, sorts and filters (2026-10-10)

The boss asked for "way more columns" on the projects list — the client,
task counts — and to filter and sort by them. Three pieces:

- **`ListMetrics.load(projects, families, opts)`** reads what the columns
  show for a whole page of projects. Columns are grouped into FAMILIES
  (`:tasks`, `:due`, `:events`, `:members`, `:assignee`, `:ledger`,
  `:activity`, `:creators`, `:parents`, `:ext`); only the families behind
  the visible columns, the active sort and the set filters are read, each
  in a fixed number of statements (`batched_list_metrics_test.exs`).
  Progress and task counts come from the TREE summary (a done task is 100
  whatever its slider says, a sub-project rolls into its parent) — the flat
  `project_summaries/1` sums the raw sliders and disagrees with the project
  page for a task completed without moving its slider.
- **`Web.ProjectListColumns`** is the roster as data: a column's label,
  family, sort and alignment (`specs/0`), the in-memory `sort/5` (nil last
  whichever way, ties by name) and `filter/4`. **To add a column:** one
  entry in `specs/0`, a `sort_value/4` clause if it sorts, a
  `column_cell/3` clause in `ProjectsLive`, and a `ListUi.column_priority/1`
  line if "dropped first" is wrong for it. A row-menu item goes in
  `render_projects_table/3`'s `<.table_row_menu>`.
- **Extension columns.** An extension declaration may carry
  `project_columns: {module, fun}`; `fun.(project_uuids)` answers
  `[%{key, label, values: %{project_uuid => %{text, url | nil}}}]`.
  `Extensions.project_columns/2` calls each provider once per load, drops
  the values of projects the extension is off on (one read of the
  enablement rows), hides a sibling module's column from a viewer without
  that module's permission, and rescues a failing provider to nothing. The
  list offers each as column `ext:<ext_key>:<key>` — shown by default,
  sortable by its text, filterable by its distinct values. The CRM's Client
  is the first (`PhoenixKitCRM.ProjectColumns`).

**Two shapes of load.** The four database sorts (`position`, `name`,
`inserted_at`, `updated_at`) with no panel filter keep the old behaviour:
everything rendered at or below 100 projects, SQL search + load-more above.
Any other sort, or any panel filter, loads the whole visible set (searched
in SQL past the threshold), reads the families the sort and the filters
need, filters and sorts in memory and slices to the load-more cap. Fine at
tens to hundreds of projects; if a site ever holds thousands, the answer is
SQL aggregates per sort, not a bigger slice.

**State lives in the URL** through `UrlState` in `:history` mode (the list
is embeddable — no `handle_params/3`): `sort`, `dir`, `sortx` (which
extension column `sort=ext` means), `state`, `who` (`mine` or a user uuid),
`overdue`, `mode`, `archived` (`no`/`all`/`only`), `subs` (sub-projects
listed flat, each prefixed with its parent), `xcol` + `xval` (one extension
column's value). Open-ended values (`who`, `sortx`, `xcol`, `xval`) are
only ever compared against what was loaded — never turned into atoms or
queries. Drag-reorder stays on only for the manual sort with no search, no
filter, no archived view and no sub-projects, as before.

The viewer scope is applied in the database query before anything else, so
no sort, filter or listing switch can show a non-admin a project they do
not hold (`projects_list_columns_live_test.exs`, "scoping").
