# Changelog

## 0.40.0 - 2027-01-01

No migration.

### Changed

- **Requires `phoenix_kit >= 3.15.0 and < 4.0.0`** (was `>= 3.14.1`). Update core together with this release (`mix deps.update phoenix_kit`); a host on an older core stays on the previous version.
- **Clearer wording** (#78): an archived project says Unarchive, in the API's refusal too; the Add menu reads "Log time on the project"; a called-off event's button reads "Put back on"; a held Done says how long Undo stays; and a project without strict order says where "May not be needed" is offered.
- The contract for a host's own system checks is in the `CheckCatalog` moduledoc, so it ships with the package.
- Assignee faces, column headers, month names and amounts use core's components and helpers (#79).

### Fixed

- **`mix phoenix_kit.update` no longer takes an unreadable database for a missing installation.** The migration version is read through core's `ModuleChain`, which raises when it cannot read it. A failed read used to count as "not installed", which could produce a migration whose rollback drops the module's tables. (#80)

## 0.39.0 - 2026-12-28

Requires PhoenixKit 3.14.1. The Projects migration chain moves from V30 to **V33**: run `mix phoenix_kit.update`.

A project can now follow a fixed order of steps: conditions on a task, blocks made from templates, a strict order, work handed on by itself, and access for people who only have a task there (#76). These switches are off by default, also under "Full tracker". What changes with every switch off is listed under "Changed".

### Requirements and upgrading

- **`phoenix_kit` `>= 3.14.1 and < 4.0.0`** (was `>= 3.12.0`). Run `mix deps.update phoenix_kit_projects phoenix_kit leaf mdex mdex_native`, then `mix phoenix_kit.update`, which applies core's and this module's migrations, before the new code serves traffic. Read core's 3.14.0 notes first: its automatic deletions are off until switched on, and it needs MDEx 0.16. Core 3.14 needs Leaf 0.17, so rebuild the host's assets to serve the matching `leaf.js`. The other minimum versions remain ai 0.28, staff 0.11.1, comments 0.5, entities 0.7, gantt 0.5 and calendar 0.3.
- **V31–V33** add columns and one table, and are safe to run again: `cancelled_at` on events (V31), `request_hash` on stored API answers (V32), and conditions, default conditions and "may not be needed" on tasks (V33). Going back below V33 is refused while a task has conditions or is optional, or a library task has default conditions.
- **`PhoenixKitProjects.children/0` now returns four children** (it had none). Core starts them. A host that does not collect module children starts them itself, or conditions the system answers and Done with Undo do not work.
- **A host that embeds the templates list, the task library or the new-project form must pass `current_user_uuid`** of somebody who may enter Projects (#74). Without it the page shows a refusal. The overview counts 0 on its Task Library and Templates tiles for such a viewer.
- **API clients:** an `Idempotency-Key` belongs to the request it was first used for. The same key with a different request answers 409 `idempotency_key_reused` and runs nothing. Stored answers are replayed for 72 hours; after that the key runs as new.

### Added

- **Conditions on a task** (`conditions`): lines to tick before it starts and before it is closed, with who ticked them and when. A library task can carry default conditions. A task does not start or close while one is open, whichever way it is moved: page, board, form, typed list, API or a parent closing with its subtasks.
- **Conditions the application answers.** The host declares checks in `phoenix_kit_project_checks/0`, answers them in batches and calls `SystemChecks.data_changed/1` when its data changes. Each check is switched on in Settings → Checks. The contract is in `AGENTS.md`, "System checks host contract".
- **Insert a block**: a template copied into a project, or into another template, as a sub-project.
- **Strict order** (`strict_order`): a task waits until what it depends on is done, and a block until the block before it is. The page says why beforehand. Timeline, calendars and the behind mark of such a project follow what really happened.
- **Assignees can open and work their tasks** (`assignee_access`): somebody with one task in a project reads all of it and works their own tasks, without a role there.
- **The next step opens by itself** (`turn_passing`): a Done lets the next tasks go, enters the next block and tells its people.
- **Done without questions, with Undo** (`quick_done`): a Done is held for six seconds, then written.
- **A task that may not be needed** can be closed as "Not needed" where the strict order acts.
- **My Projects starts with the viewer's own steps**, follows changes live and has the notifications bell.
- **Events can be called off and restored** (#73). They stay on the calendar, greyed. Once an event is over, "Log what happened" records its time. "Add to project…" on the project page adds a sub-project, an event or time. Log time takes a day.
- **Hours on a voided invoice can be billed again** (#73). The project's ⋮ menu has an Invoices dialog with "Release hours". A draft made from hours and never sent gives them back by itself when Billing voids it.
- **Short refs in comments** (#73), ready for the next `phoenix_kit_comments` release: a `#ACME-42` typed or picked in a thread is kept short in the edit box. The released versions, 0.10.0 included, do not have the hook yet and work as before. Notes on a Done and reopen reasons take short refs already.
- `mix phoenix_kit_projects.shift_legacy_event_times` moves events typed before 0.32, whose times were stored as if typed in UTC. It shows what it would do; `--apply` writes.
- **API:** tasks carry `checks`, `optional` and `skipped`; events carry `cancelled_at`, and `GET /events` takes `cancelled=false`. `transition` can answer 409 `refused`, with the reasons, or `conflict`.

### Changed

- **An archived project's tasks are read-only**, for administrators and API keys too (403 `project_archived`). Time, comments and notes are still taken. It has no ahead, behind or overdue mark.
- **Every embeddable page asks the viewer's rights itself** (#74), and an open project page, timeline, calendar or task window closes when its viewer loses access.
- **Estimates:** a parent task with an estimate of its own counts by its subtasks only. Days are added up by each task's own weekend rule, and read in working days where weekends do not count. Totals and forecasts can move.
- **The Done dialog** names what can start next and who does it, and stays open with what was typed when a Done is refused. Taking a done task back through the status menu asks for the reason.
- **On a phone** the project page scrolls as a whole, with a shorter header and larger controls.
- **What was typed in a window comes back after a dropped connection**, never over a newer saved value.
- Notices about a sub-project's task read "Top · Block: task" for somebody who may open the project at the top. Subtasks saved together tell each person once.
- An event's end date needs an end time unless it is an all-day event (#77). No time is read as midnight.
- The "embedded" preset leaves `conditions` to the site's default.

### Fixed

- **After a sub-project finished by itself, Confirm in the "next up" dialog was refused** to a manager of the project above who is only a worker in the sub-project. The dialog also keeps what was typed when nothing could be written.
- An open task window closes when its project is deleted.
- **A new task was saved with the previous task's description** when the window was kept open, and a picked library task's description was stored but not shown (#75).
- A member of one project could open the templates list and the task library through an embed, and reorder and delete there (#74).
- Assignees could change the project's own workflow status through a crafted event (#74).
- Draft invoices from hours carry their currency. Hours already billed are not offered again after a task is converted.
- A project made from a template keeps its rows' translations and priority. Default dependencies apply whichever task was added first, except onto a task already started or done (#77).
- Two owners removing each other cannot leave a project without an owner.
- The portal drops the screenshots of a report that was not written.
- An expired `Idempotency-Key` answer is no longer replayed when it is still stored (#77).

## 0.38.0 - 2026-12-13

Requires PhoenixKit 3.12.0. The Projects migration chain stays at V30.

### Requirements

- **`phoenix_kit` `>= 3.12.0 and < 4.0.0`** (was `>= 3.11.0`). Run `mix deps.update phoenix_kit_projects phoenix_kit leaf`, then `mix phoenix_kit.update` for core's V239. Core 3.12 needs Leaf 0.15 or later. Rebuild the host's assets to serve the matching `leaf.js`. The other minimum versions remain ai 0.28, staff 0.11.1, comments 0.5, entities 0.7, gantt 0.5 and calendar 0.3.
- The lock moves to core 3.12.0, Leaf 0.15.0, comments 0.9.0, ai 0.33.0 and LiveView 1.2.16.

### Changed

- **Edit pages show the record's name** (#72). The admin header links to the record when it has its own page. The browser tab reads “Edit ‹name›”. Both titles trim surrounding whitespace and use “Untitled” for a blank name.
- **Language tabs use PhoenixKit's native language names** (#72). They show regions when several variants are enabled or displayed together, or when “Always show the language region” is on.
- **The description editor enables Leaf 0.15's table controls.** The slash menu stays off because it offers formats the project and task pages cannot display, including task lists, callouts and video.
- Notifications with quoted text always use core's quote block. The module now declares `js_sources/0` as a PhoenixKit callback.
- Form validation skips language-name lookups when the tabs stay the same. The three dashboard widgets with a project selector share one project list per catalog build.

### Fixed

- The heading for a nested template opens its page under Templates, even when the template has a project key.
- Saved table headers keep the center or right alignment chosen for their column in Leaf.

## 0.37.0 - 2026-12-06

Requires PhoenixKit 3.11.0. Also includes the Leaf editor's Content-Security-Policy nonces (#71) and the release review of everything since 0.36.0 (`dev_docs/pull_requests/2026/71-leaf-csp-nonces/`, `release-review-0360-to-head/`).

No new chain version (still V30), so `mix phoenix_kit.update` has nothing to apply for this module.

### Requirements

- **`phoenix_kit` `>= 3.11.0 and < 4.0.0`** (was `>= 3.7.0`). Upgrade core first (`mix deps.update phoenix_kit`, then `mix phoenix_kit.update`). Core 3.11 needs Leaf 0.14 or later, so a host locked on an older Leaf updates it at the same time (`mix deps.update leaf`). The other floors are unchanged and were compiled and tested against: ai 0.28, staff 0.11.1, comments 0.5, entities 0.7, gantt 0.5 and calendar 0.3.
- The lock moves to core 3.11.0, Leaf 0.14.1, staff 0.12.0, comments 0.8.0, entities 0.9.0, ai 0.32.0, MDEx 0.15 and Ecto 3.15. **A host that moves `phoenix_kit_ai` to 0.32 runs its V7 migration before starting the new code** (`mix phoenix_kit.update`). Without it, every AI usage row fails to write.

### Added

- **Projects settings in core's Settings overview.** The overview lists and searches the page and its six tabs (New Project Page, Project Features, Workflow Statuses, Task List Controls, Timeline Chart, Calendar), in the page's language and by their English names, and a result opens that tab (`/admin/settings/projects?tab=timeline`).

### Changed

- **Descriptions show what the editor wrote.** Leaf 0.14 stores struck text, tables and empty lines as its toolbar writes them. The task, project and event pages now draw them the same way (`Leaf.Markdown.to_html/2`): struck text is struck, a table is a table, and an empty line stays on the page. Before, the page showed tildes, pipes, or nothing.
- **The Leaf editor carries the page's nonces** (#71): `script_nonce` and `style_nonce` on every description, reopen-reason and event-text editor, so its bundle check and loading style run under a nonce policy. The page must serve a `leaf.js` as new as the package.
- `PhoenixKitProjects.Web.CSP` calls core's `PhoenixKitWeb.CSP` directly (in core since 3.10). The person chip is always core's `<.person_chip>`. The fallbacks for older cores are gone.

## 0.36.0 - 2026-11-29

Notices as parts, Max's hand-test fixes and subtask drag (#65), the drag
preview, reconnect and batched API access (#66), Content-Security-Policy
nonce support (#67), task cards, the next-step dialog and history (#68),
and the release review of everything since 0.35.0
(`dev_docs/pull_requests/2026/65-*`, `66-*`, `68-*`,
`release-review-0350-to-head/`).

No new chain version (still V30), so `mix phoenix_kit.update` has nothing to apply.

### Requirements

- **`phoenix_live_gantt` `~> 0.5`** (was `~> 0.4`): the Timeline passes the CSP nonce to the chart's own `<style>` tags (`style_nonce`, new in 0.5.0), and 0.5.0 closes a markup-injection hole in the `:fit` label rule. The other floors are unchanged and were compiled against: core 3.7.0, ai 0.28, comments 0.5, entities 0.7. The lock moves to core 3.10.0, comments 0.7.0, entities 0.8.0 and ai 0.31.0.

### Added

- **Notifications go out as parts** — a title, a line, a button — and are re-checked for access when they go out. A comment's words ride the quote block, which a reader who lost access never gets; a comment's notice opens on the comment.
- **Subtasks by drag:** drag a task sideways to nest it under the task above or move it out a level (its subtasks go with it); "Make it a subtask of the task above" / "Move it out a level" in the ⋮ menu, "Parent task" in the form, an Add button for subtasks.
- **The popup survives a dropped connection:** its frames and what was typed in them (rich text included) come back on the rejoin, but only while the record is the version they were typed against; otherwise the form says it changed and offers "Put my edits back". An offline notice shows meanwhile, and a skeleton while a frame loads.
- **Times in each person's own zone** (the profile's, else the browser's), labelled on the forms.
- **A task's ID copies when clicked**, and the whole card opens the task (Ctrl/⌘-click opens a new tab).
- **"Trace connections"** in a task's ⋮ menu keeps all its arrows on until "Stop tracing".
- **Next-step dialog:** someone `@`-tagged in the comment joins the "who to tell" list, and leaves it with the tag unless they were on it anyway; the tags say why each person is there; one person per row.
- **Whoever can see a parent project can open its sub-projects** (view only; editing follows the sub-project's own roles), and a sub-project's creator becomes its owner.
- **API:** a key's access to many projects is read in a fixed number of statements (`ApiKeys.access_map/2`); `GET /hours` sums usage over the projects the key may read it in (`usage_projects`).

### Changed

- **Works under a nonce Content-Security-Policy** (#67; core's `guides/content-security-policy.md`). Every inline `<style>` carries the host's nonce (the calendars' overdue and loading styles, the popup skeleton, the chart palette, the hours report's print rules, the settings preview, the widget frame), read through `PhoenixKitProjects.Web.CSP`, which feature-detects core's `PhoenixKitWeb.CSP`: on a core without it nothing changes. The hours report's Print button no longer uses an inline `onclick` (a `data-pkp-print` attribute and a listener in `phoenix_kit_projects.js`), and every `<style>` the JS creates is stamped with the page's nonce before it joins the document. Nested LiveViews are handed the nonce (`CSP.nested_session/1`). A host must serve the current `phoenix_kit_projects.js` (recompile, so `phoenix_kit_modules.js` is rebuilt) for the Print button to work. Inline `style="…"` attributes are unchanged: keep `style-src-attr 'unsafe-inline'`.
- **History says what happened** to a status ("set back to waiting", tracking started or stopped, moved under another task or to the top level, redirected, restored), shows the task's ID, and opens the task over the History tab.
- **Lists show a description as one plain line**, a mention as `@name`.
- **The Timeline grows with the page** instead of scrolling inside it; every level of the task list has the arrows' gutter; a drag keeps the scroll where it was.
- **Assignees show like tags** (core's person chip where the core has it, its avatar otherwise); a group of assignees opens the drawer with all of them.
- **The new-project form's Schedule tab** starts open and "Scheduled date" shows its date field.

### Fixed

- **The task form's subtask writes outside an open edit** (a crafted `subtask_toggle` in a new form could complete or reopen a task in a private project) are gone; the held edit is the only path.
- **Visibility through templates:** descendant listings, mentions, Hours and parent labels no longer reach through a template, and Hours shows only projects the viewer may open.
- **Removing a key's inherited project access** no longer widens it or reports success after a failed write; idempotency fails closed (503) when its record cannot be kept; NUL bytes are refused as a field error; `GET /me` carries no email; `GET /events` honours its date bounds.
- **Deleting a task** acts on the row as it is under the lock: one that meanwhile moved to another project or became a sub-project's link is refused (`409 branch_changed` on the API), instead of leaving a sub-project standalone or cascading subtasks away unannounced. A library task's delete settles the completion of the projects it leaves.
- **A dropped connection** no longer deletes the files uploaded in an unsaved edit, sends the restored values as the "Add dependency" select's event (the server never heard them), or forgets the browser's time zone; the project form's draft is version-checked like the task form's.
- **"X removed your task"** push notifications are delivered (the visibility check looked for the deleted task).
- **Next-step dialog:** someone taken off the list by hand is not put back by the next keystroke while still tagged; tagging adds to another project's rows too.
- **Project page:** a dependency × or a sub-project toggle sent with a ref no longer crashes the page or subscribes twice; the drag asks the live rights.
- **A mention used as a link or picture address** renders as its label, never as markup inside the attribute.
- **Comment counts** stay in step between the page and the popup; a deleted covered frame does not come back; Back and the address bar agree; the calendar re-checks access on reload; `?task=REF` on Hours filters.
- **Builds against the declared comments floor (0.5)** again: the 0.7 helper is asked for, not called directly.

## 0.35.0 - 2026-11-23

The boss's fourth list (#63) and its follow-ups (#64), with their reviews
(`dev_docs/pull_requests/2026/63-boss-list-1118/`, `64-picker-faces/`,
`release-review-0340-to-head/`).

No new chain version (still V30), so `mix phoenix_kit.update` has nothing to apply.

### Requirements

- **`phoenix_kit` `>= 3.7.0 and < 4.0.0`** (was `>= 3.3.0`): the assignee fields and the Done / next-up dialogs use core's `PeoplePicker`, first released in 3.7.0. The lock also moves to `phoenix_kit_ai` 0.30.0 and `phoenix_kit_comments` 0.6.0, both inside the existing requirements.

### Added

- **People picker.** Every assignee field and the Done / next-up dialogs' "who to tell" use core's `PeoplePicker`, fed by `PhoenixKitProjects.PeopleSource` (teams, departments, people, and accounts without a staff record behind a "Create a staff record?" question). Rows show each person's photo or two letters from the name. A person listed under two teams of a search shows under both.
- **Quick add at the top of a task list.** Enter adds the task at the end and keeps the cursor. A pasted list adds one task per line in a single write.
- **A side panel on wide screens** (Discussion, Activity, Timeline, Calendar), collapsed by default and remembered per viewer. Its view is built only on a screen wide enough to show it (`PkpWide` hook). It replaces the project page's comments popup.
- **Done always asks**, from the status menu, ⋮, a board drop, the outline tick and the slider at 100. The dialog has a comment box and a "who to tell" picker, with each person tagged (You, Project owner, Created this task, Assigned, through a team, Commented here, Can't open the project, No login yet). People added there become assignees. Anyone may take people off the list. Only someone who may assign can add.
- **Assigning someone admits them.** A person assigned to a task who cannot open its project becomes a member and is told so. The `member_added` row names who assigned, and an API assignment carries `source: "api"`.
- **The comment travels.** A dialog's comment and a reopen reason go into the notification as a quote (inbox, email, Telegram), held to 4,000 characters and 16 KB, the copy kept beside it too.
- **@ mentions in a task's comments** offer the project's people first and warn about someone who cannot open the project. A picked mention shows as a chip in the task editors (Leaf 0.12+).

### Changed

- **One centred popup per task.** The title opens it, and the comment and notes buttons open it on their tab. Renaming is the pencil in the popup.
- **The task form writes nothing before Save**: "Depends on", "Sits under", the subtasks box and file removals are held until then. Close, and Back over the popup, ask before discarding them.
- **Card menus** (status, deadline, assignee) are native popovers, so no faded card can cover them.
- **Destructive ×'s ask first** (a dependency chip, "stop tracking progress"). "Allow to start" is "Can be started" everywhere. Notification types read plainly, each with an example.
- **Leaf** is the editor of the Can be started comment, the reopen reason, the redirect reason and an event's description.
- **The task list keeps a readable width**, and a row highlights on hover.
- **The task form's element ids carry their task**, so a subtask's form opened over its parent's no longer repeats them.

### Fixed

- **Admission never runs inside a transaction:** the API's task PATCH and the Done / next-up dialog admitted new members before their write committed.
- A task still waiting for review (a portal request) admitted its assignees. Rows kept idle in the next-up dialog were still assigned. The dialog's assigning step did not vet each key itself.
- "Use as description" could overwrite an existing description, and held dependency changes skipped the feature check at Save.
- A crafted rename crashed the task popup. The "Added" note mangled titles containing `%{count}` or `$&`. The AI-time chip opened an empty Notes tab while discussions are off.
- A dialog comment's @ mentions told nobody.
- Translations for every new string, in all seven languages.

## 0.34.0 - 2026-11-08

A whole-module audit and its fixes
(`dev_docs/pull_requests/2026/2026-11-08-full-audit/`).

No new chain version, so `mix phoenix_kit.update` has nothing to apply. The
chain's V12, V14 and V21 steps were made safe to replay, which the next chain
bump will do (see "Fixed").

### Changed

- **An "everyone" project opens only to people who can enter Projects** (the base `projects` key or `"*"`), as its access panel always said. Before, any signed-in account could open it from the user dashboard and, under the open default floors, edit its tasks. Members and group grants need no module key, as before. `Authz.module_reacher?/1` is the check.
- **The JSON API and the public portal close while the module is switched off:** every API call answers 503 `module_disabled`; a portal link resolves to nothing.
- **API:** an `Idempotency-Key` that is sent but cannot be kept (empty, over 128 bytes, sent twice) is a 422 `idempotency_key_invalid`, never a run without one. A note's `usage.minutes` needs `time:write` as well as `usage:write`, and on a project note the `project_time` flag. An invoiced ledger entry is never amended or removed (409 `invoiced_entry`). Comment and note authors are named, never by their email address. The error table in `llms.txt` lists every code the API sends.
- **The site's project order is an administrator's** (`projects.admin_all`): reordering projects, and reordering or dragging one-off tasks, is refused for anyone else. "Reorder all" on the task library reorders the list on screen, never the other lens with it.
- **Deleting a task with a sub-project under it is refused** ("Move it out or delete it on its own first"); a sub-project's own row still deletes it, with its own question.
- **The project's "who may comment" floor applies on the web,** as it did on the API: below it, the comment threads are read-only.
- **Ending or reopening ongoing work** from the project form logs `projects.project_completed` / `projects.project_reopened`, which History tells.
- **Requires nothing new;** the lock moves to `phoenix_kit` 3.4.0, `phoenix_kit_ai` 0.29.1 and `phoenix_kit_staff` 0.11.2, all inside the existing requirements.

### Fixed

- **The migration chain holds on replay.** V14 re-added its `review_status` check without V23's `removed` (failing the upgrade on any install holding a removed task) and re-ran its backfill (sending accepted portal requests back to review). V12 and V21 found their constraints by name or `current_schema()`, which broke on a named-schema install.
- **Access:** a revoked API-keys right stopped working only on reload; a shared embed topic opened one viewer's drawer on every viewer's page; "Make standalone" skipped the move's owner check; the Hours tab showed any task's title by its ref; the Overview tiles and the Workload widget counted the whole site; the forms posted server-owned fields (a template could be turned into a project); the task form prefilled from any posted task; the Events and Whiteboards tabs kept their write right from their first mount; the portal's `@` typeahead revealed commenters' emails; a `javascript:` link could reach the description editor.
- **Data:** an estimate of "1.5 hours" saved as 2 minutes; a project made from a template shared its one-off tasks with the template; saving a project's health could undo a newer visibility or permission change; adding a task with its library dependencies could crash on a repeated edge; the project-row lock could deadlock with task numbering; two last ticks at once completed a project twice; a second Start moved the start date; the nesting limit could be passed; the typed list deleted tasks holding files; invoice drafts could bill twice and their totals did not add up; the progress slider changed status past the step rules; a note's ledger broadcast went out before its commit; a failed read of a one-time flag could re-grant revoked sub-keys.
- **Pages:** portal screenshots picked with the file dialog were dropped; deleting a sub-project threw its parent's page out; the deadline popover closed under typing; the Events tab had two month navigators; the Tasks page without `manage_library` had no search, lens or Columns; unknown events crashed several pages.
- **Words:** save errors read as translated sentences with field names, never as `%{count}` templates; counts use plural forms; translation corrections in all seven languages; widgets and the member dashboard show names in the reader's language; notices name tasks and projects in the reader's language.

## 0.33.1 - 2026-11-06

No migration.

### Fixed

- **A save from the primary language tab lost what was typed on the other tabs.** Those tabs' values now survive it, on the project, task, template, assignment and sub-project forms.
- **Translations under a dialect code never reached the read pages.** A translation stored as `es-ES` or `fr-FR` now shows: reads use the request's dialect instead of the Gettext locale, which is downgraded to a base code. `L10n.language_entry/2` is the one lookup (exact, then base, then a same-base dialect, the last never for a primary-language viewer), and it also serves status labels and team and department names.
- **A blanked translated field removes its override,** including the last one of a language. That holds for a one-off task's description on the assignment form too.
- **Clearing a primary field is no longer undone** by a save from a language tab.
- An embedded page keeps its language when handed a dialect: `Web.Helpers.maybe_put_locale/1` gives the Gettext backends the catalogue's code (`es`) and keeps the full code for content reads. An empty `"locale"` is a no-op.
- The docs build with no warnings.

## 0.33.0 - 2026-11-06

PRs #59–#62 plus their post-merge reviews
(`dev_docs/pull_requests/2026/59-tasks-deadlines-time-page/` through
`62-fresh-core3-chain/`).

Run `mix phoenix_kit.update` after upgrading: the module's chain moves V25 → V30,
and the new floors bring core V226–V227 and `phoenix_kit_ai`'s V6. A host below
core V225 must install core 2.65.0 first (core's own rule). See "Changed" for
what behaves differently on an existing install.

### Changed

- **Requires `phoenix_kit` >= 3.3.0** (pin `>= 3.3.0 and < 4.0.0`, was `>= 2.65.0`): the release this package is built and tested against, and the first on Hex since 3.0.0. Embedded identity and the notification fan-outs now call core directly, with no fallback for an older one.
- **Requires `phoenix_kit_staff` >= 0.11.1** (pin `>= 0.11.1 and < 1.0.0`): its `up/1` never lowers its marker, which a host's older staff migration file could otherwise do after this chain has run. **`phoenix_kit_ai` is now `~> 0.28`** (was `~> 0.27`).
- **Schema chain V25 → V30.** V26 a task's deadline, real start and planned times, and a project's link; V27 a task's own files; V28 repeating tasks; V29 several assignees on a task; V30 several assignees on a project, a sub-project and a library task. The `assigned_*` / `default_assigned_*` columns stay as a one-assignee mirror, and `down` refuses while a holder has several.
- **A task is overdue only by its `deadline`,** no longer by its end date, on the page and in the API's `overdue` and `counts.overdue`. V26 does not backfill deadlines, so a task that read as overdue stops doing so until it is given one.
- **New tasks start as `waiting`,** a fourth status beside `todo` (shown as "can be started"), `in_progress` and `done`. API clients see it too.
- **Time on the project as a whole and billable time are switches, off by default** (`project_time`, `billable`). While `project_time` is off, Log time needs a task and `POST /time` without one answers 422 `task_required`. Turn either on for the site on Settings → Project Features, or per project.
- **API: tasks and projects answer `assignees`,** and `assignee` only while there is exactly one. Writes take either.
- **A sub-project that finishes by itself releases nothing on its own.** The page that handled the last Done opens "next up" for the rows it unlocks. The API or a job collects nothing, so nothing is released.
- **The open task in an embed host's address is opt-in:** pass the `"url_param"` session key to name the parameter. Without it the address is left alone. The module's own project page still passes it.
- **The project page, task form, popups, board and lists are reworked:** compact headers, Save and Close, one assignee picker, shared time and duration inputs, one question per confirm dialog.

### Added

- **Time page** (`projects/time`): per person, for a day or a week, each task's planned span against what really happened, with the late part and the logged time.
- **Deadlines, real times and a project link:** `deadline`, `started_at`, wall-clock `start_time` / `end_time` on a task, and `external_url` / `external_label` on a project. Calendars show deadlines and planned times.
- **A task view popup** apart from the edit form, and a **board that takes drops**, re-checked on the server.
- **Next up:** completing a task asks which tasks it unlocks, who to tell and which to keep idle. "Ready to start" asks the same.
- **Several assignees** on tasks, projects, sub-projects and library tasks: people, teams and departments, all equal. The picker searches, remembers recent picks, finds a team's and a department's people, and can assign any user by creating their staff record.
- **Repeating tasks:** a finished one stays done and one new task comes for the next date, from every path that finishes it.
- **Turning a task into a sub-project and back,** in place. Back to a task needs `:edit_tasks` in both projects.
- **A task's own files and the Leaf description editor.** Pictures can go into project, sub-project, template and library task descriptions too, and a project can have a cover picture.
- **The library picker:** search first, then Recent, Often used and A–Z, with several tasks added at once. Suggestions appear while typing a task's title.
- **The `"embedded"` feature preset,** for a host that keeps a project on a record of its own, with `"ongoing"` and an immediate start in one `create_project/2` call.
- **Site defaults for project features** on Settings → Project Features, an **All comments** tab, a **Day view** on the Calendar tab, and **what changed, from what to what** in the history.
- Activity actions: `projects.assignment_made_ready` / `_made_idle`, `projects.assignment_ready`, `projects.assignment_made_subproject` / `_made_task`, `projects.task_file_added` / `_removed`, `projects.feature_default_set`, `projects.staff_person_created`, `projects.project_access_updated`.

### Fixed

- **A fresh install on core 3.x failed in this chain.** Its foreign keys point at staff's and entities' tables, which core no longer creates, so `up/1` now runs their chains first. It also adds document_creator's key to projects when that module installed first, clearing links to projects deleted in the meantime.
- **A member could change a sub-project's tasks with only the parent's rights.** An expanded sub-project's row is now checked against its own project.
- **A stale page could overwrite a task's newer status.** Status steps now compare against the row as stored.
- **Calendars, contributed tabs and language tabs printed English on other pages,** and the Calendar tab's Week and Day opened on the wrong day and at midnight.
- **The time logs showed an account by its email** when its staff person had a name.

## 0.32.0 - 2026-10-27

### Changed

- **Core pin widened to `>= 2.65.0 and < 4.0.0`:** works with core 3.x (core 3.0 stops creating the module tables; this module's own chain builds its tables). The floor is the first core with the `file_references/0` and `expected_schema/0` callbacks, which now carry `@impl PhoenixKit.Module`.

- **`phoenix_kit_staff` and `phoenix_kit_entities` are now required dependencies** (they were `optional: true`). The module's own chain carries foreign keys into their tables (nine into staff's, one into entities'), and core is about to stop creating those tables, so on a fresh install their chains must run first; `mix phoenix_kit.update` orders module migrations by these dependencies. A host that did not list them gets them from `mix deps.get`. No migration.

### Added

- **The module supplies the manifest of its 24 tables** (`expected_schema/0`, `PhoenixKitProjects.ExpectedSchema`), so `mix phoenix_kit.repair` and `mix phoenix_kit.doctor` check and repair them again, now from the module's own chain instead of core's manifest. Generated from `PhoenixKitProjects.Migrations` by core's `dev_docs/squash/generate_module_manifest.exs`, never edited by hand. Core uses it from the first release after 2.64.1; before that nothing reads it. Repair is additive (it creates what is missing and reports the rest) and checks the tables only while the database is at the chain's current version. No migration.
- **The module now tells core's orphan-file check which of its rows point at a stored file** (`file_references/0`, in `FileReferences`): `phoenix_kit_project_portal_submissions`. The SQL moved here verbatim from core's `PhoenixKit.Modules.Storage`; a test compares it with core's own copy. Core reads the callback from the first release after 2.64.1; before that, core's own list stays in force. No migration, no change in what counts as an orphan.

## 0.31.0 - 2026-10-24

PRs #50–#56 plus their post-merge reviews
(`dev_docs/pull_requests/2026/50-extension-tab-session-docs/` through
`56-ai-cost-in-dollars/`).

### Changed

- **Requires `phoenix_kit` >= 2.63.0** (pin `>= 2.63.0 and < 3.0.0`, was
  `>= 2.49.0`): the Hours page's pickers use `search_picker`'s `chosen` state
  (core 2.63.0), and the projects, tasks and templates lists use core's
  `<.table_default fit>` with the header cells' `priority` / `lead` (2.54.0).
- **Schema chain V20 → V25** — run `mix phoenix_kit.update`. V21 task start and
  end dates; V22 project keys and task numbers (both backfilled, behind
  triggers and a key registry); V23 tasks under tasks (`parent_uuid` with a
  same-project / no-cycle trigger, task titles up to 500 characters, V19
  checklist items converted to subtasks and the column dropped); V24 API key
  grants per project and area (every existing key keeps exactly the access it
  had, and the down restores it); V25 API request counts per key, project and
  day.
- **API: checklists are replaced by subtasks.** The checklist calls are gone;
  use `parent`, `POST /tasks/{id}/move`, `POST /tasks/batch` and the cascade
  delete. Task JSON carries the assignee, dates, `key`, `ref`, `number` and
  `parent_ref`; a project param takes a key.
- **API keys reach projects through grants**, not one project: per project and
  area (project, tasks, status, notes, comments, time, AI usage, events,
  people, and each extension's), none / read / write, the nearest grant up the
  tree deciding. The key's `project_uuid` is its default project. Every request
  is checked in the project it acts in, after the rate limit; a field from an
  area the key cannot read comes back empty, and idempotency keys are per
  project. `/me` lists every project the key reaches. A personal key stops
  working when its person loses the `projects` permission.
- **API key rights are sub-permissions of `projects`**: `api_keys_create`,
  `api_keys_edit`, `api_keys_rotate`, `api_keys_revoke` (own keys) and
  `api_keys_manage` (every key). Roles that hold `projects` get the four
  own-key rights in a one-time grant.
- The task form saves as it is changed, shows the task's discussion, agent
  notes, human and AI time, tokens and cost, and a plain to-do's form is a
  title, a status and a description (Waiting on / Requested by and dates follow
  the new `waiting` and `dates` features). Delete is in the form.
- The projects list gets columns, sorting and filters (key, client, human, AI
  and total hours, one Ongoing filter); the project's key shows on every
  sub-page.
- The Gettext backend is split by locale and domain, so it compiles in
  parallel (#52).
- The AI usage sink reads phoenix_kit_ai's `cost` in dollars (a Decimal or its
  string) and still reads an older release's `cost_cents` (#56).
- Dependencies refreshed to PhoenixKit 2.64.1 and phoenix_kit_ai 0.26.1.

### Added

- **Tasks under tasks** (#51): to any depth; counts and progress use the leaf
  tasks; ticking a task ticks what is under it, the last subtask ticked ticks
  its parent (a project setting), reopening a subtask reopens its parents.
- **A task list you type into** (#51): a project with nothing extra switched on
  shows its list as one text field (the `PkpOutline` hook, shipped through
  `js_sources/0`) — a line is a task, Enter adds the next, Tab makes a subtask,
  paste adds a task per line, cut-and-paste moves a task with its work; × and
  drag handles per line are settings. A removed line whose task carries
  hours, notes, an owner or dates is held below the list until restored or
  deleted. Richer projects keep nested, foldable cards; a project picks
  Automatic, Always text or Always cards.
- **Short names**: a key for every project and a ref for every task
  (`ACME-42`). Pages and API paths resolve a uuid or a ref, a renamed-from key
  keeps resolving and is never reused, and `#ACME-42` typed in a description or
  a note becomes a link.
- **Hours**: the work ledger read back as a project tab (with the `ledger`
  flag), a site-wide page, a printable / CSV report and `GET /hours`, with
  people and AI agents apart, a stacked chart and a weekly timesheet. A project
  setting decides who logs time for others.
- **An ongoing status** for projects that end only when someone ends them, and
  End / Reopen in the project's settings (`Projects.end_project/1`,
  `resume_project/1`).
- **A Move dialog**: a project out of its parent or under another, carrying the
  old parent's members, module settings and the chosen API keys
  (`Projects.move_project/2`).
- **Projects › API keys**, a sidebar section with Keys (make, grant per
  project with a preset or a per-area grid, rotate, revoke, filters) and Usage
  (requests, failures and refusals per key / project / day next to the AI
  time, tokens and cost, over 7 / 30 / 90 days, figures and columns chosen per
  viewer).
- Task comments over the API: `GET` / `POST /tasks/:id/comments`.
- Host hooks (#53): `Projects.key_taken?/1`; a
  `{:projects, :assignment_status_changed, %{uuid, project_uuid, from, to}}`
  broadcast from every status-changing path; and
  `config :phoenix_kit_projects, move_lock: {Mod, :fun}` to hold projects in
  place (fails open). Thanks to timujinne.
- Task start and end dates; extension items on the project's Calendar tab; a
  link that names a task scrolls to it.

### Fixed

- An AI cost below the ledger's precision, or a non-finite one, no longer rolls
  back the call's tokens entry.
- Project key lookups honour the configured PostgreSQL prefix.
- The API setup instructions are translated in every locale.
- The task row crashed on a task with Waiting on or dates.
- The Files page's batched download URLs follow core's rule.
- A removed parent line no longer cascade-deletes a subtask whose line stays;
  a held subtask counts in the delete check; malformed lines from the browser
  are skipped instead of crashing the page.

## 0.30.0 - 2026-10-13

### Added

- An "Edit project" link in the public portal board header for viewers who
  can reach that project in the admin area (PR #49). The label is translated
  in all seven supported locales.

### Fixed

- Open portal pages withdraw the edit link when project membership, grants,
  visibility, or module permissions change, and become unavailable when the
  project is deleted.
- An open issue refreshes its status and closes its discussion when the issue
  is unpublished or deleted. Portal pages also refresh on project lifecycle
  changes and on participation-policy changes.
- The standalone test host explicitly configures multilingual URLs to match
  its locale-prefixed router after the core dependency update.

## 0.29.0 - 2026-10-05

PR #48 plus its post-merge reviews
(`dev_docs/pull_requests/2026/48-api-agent-keys-and-settings/`, and the release
audit `dev_docs/pull_requests/2026/ca85176-release-audit/`).

### Added

- **A JSON API an outside AI agent drives a project with**
  (`/api/projects/v1`, `dev_docs/guides/api.md`). Per-project API keys
  (`pkp_<key_id>_<secret>`, only the SHA-256 of the secret stored, shown once,
  rotate / revoke, a per-key rate limit) that are their own principal — a role
  of their own, never owner, plus scopes — or a **personal** key that acts for
  a member with that person's current role (never above manager) and ends when
  they leave the project or their account is deactivated or deleted.
  Tasks (list with `updated_since`, create, patch, start / complete / reopen,
  delete under policy, checklist ticks, labels by name), notes on a task and on
  the project, time and token / cost entries with corrections, sub-projects,
  events, the CRM's records through `/ext/:resource`, and `GET /briefing` for
  recovery after a context reset. The contract is generated from one table as
  `llms.txt` and `openapi.json`, served without a key. Appends take an
  `Idempotency-Key`.
- **Keys on the Modules & Features page and a "Your API key" page**: presets, a
  key ID that cannot be mistaken for the token, a setup prompt to paste to an
  AI.
- **Ongoing projects** (`completion`: `auto` | `manual`) and the **agent
  policy** (`take_started_task`, `edit_foreign_text`, `delete_tasks`,
  `amend_own_ledger`) as project settings, on the project form and over the API.
- **Task notes**: an agent's long record apart from the discussion — a
  required one-line summary, an outcome, refs, next steps and usage whose
  figures are ledger rows — with a person's "change the direction" redirect.
- **Task provenance and fields**: who created and started a task, `waiting_on`,
  `origin`, a checklist, and the link between a task and a CRM interaction.
- **Extension API providers** (`Extensions.ApiProvider`): an extension may put
  one of its records on the API.

### Changed

- **Requires `phoenix_kit` >= 2.49.0** (pin `>= 2.49.0 and < 3.0.0`): the project
  Activity page is drawn by core's `activity_list/1`.
- **Schema chain V16 → V20** — run `mix phoenix_kit.update`. V17 API keys and
  the idempotency store, V18 keys that act for a person, V19 the agent's task
  columns and a polling index, V20 `words_by_key_uuid` and the task ↔
  interaction join table.
- The list pages, tables, column picker, confirm dialogs, drawers and toggles
  move onto core's current components; destructive actions ask through core's
  confirm modal.

### Fixed

- **The Templates list deleted any project** by uuid; it now deletes templates
  only.
- **A crafted `project[settings]` post** bypassed the manage-modules rule, and
  the project form wrote a mount-time copy of the settings back over newer
  changes from the Modules panel; the form drops a posted `settings` map and
  folds onto the project as it is at save time.
- The project page's comments drawer opened any record by uuid; it now opens
  this project or one of its tasks. Setting a direction and adopting a summary
  answer to the project's `edit_tasks` floor.
- The `#` typeahead dropped a member's sub-projects.
- **API:** amending minutes erased an entry's `occurred_at`; a correction
  needed `time:write` whatever the row's kind (now `usage:write` for tokens and
  cost, and the generated contract says so); figures past the column, and a
  malformed note `refs`, were 500s and are 422s; a sub-project's rollup row
  could be completed or edited as a task; a description PATCH was lost on a task
  made in the form; a PATCH refused by the assignment's rules (an over-long
  `waiting_on`, 51 checklist items) still changed the title; a pending portal
  submission was reachable by uuid; an extension provider's exception text went
  to the caller.
- **A sub-project's rollup duration** clamps to the column's ceiling instead of
  raising and leaving the parent row stale; a failed completion sync is logged.
- **Idempotency**: two retries in flight cannot both run the work, and a request
  that died mid-work no longer leaves its key stuck for ever. A retry that
  cannot take the key's Postgres session advisory lock knows the first request
  is alive and answers 409 `in_progress`; when the first request's process dies
  its connection closes, the lock goes, and the next retry takes the key over
  and runs the work. This needs session-stable connections (not a
  transaction-pooling proxy). Not closed: a request that died after its work
  committed and before its answer was stored is run again.
- A personal key outlived its person's account; deleting a user now revokes
  their keys on every project.

### Known, not in this release

Open and recorded in the reviews: an `Idempotency-Key` carries no request
fingerprint and the store has no retention; the claim check on a task is
read-then-write; the link / unlink endpoints do not apply `edit_foreign_text`;
a few N+1 reads on API list endpoints; the sub-project "Ends" select is not
`manage_modules`-gated; a person's form save clears an agent's wording claim
even when the text did not change.

## 0.28.0 - 2026-10-01

PR #47 plus its post-merge review
(`dev_docs/pull_requests/2026/47-subproject-link-scope-and-core-ui/CLAUDE_REVIEW.md`).

### Changed

- **Requires `phoenix_kit` >= 2.43.0** (pin `>= 2.43.0 and < 3.0.0`). The list
  and form pages use `form_actions`' `submit_disabled`, `bulk_actions_toolbar`'s
  `:primary` slot and `form_section`'s `:actions` slot, which first shipped in
  2.43.0; on an older core they only warn at compile time and the page silently
  loses the "New …" buttons and the disabled-while-busy Save states.
- Dialogs, selects, form-action rows, section cards, the filter popover, the
  portal's status tabs and the comments drawer move onto core's `modal`,
  `select`, `input`, `form_actions`, `form_section`, `popover_panel`,
  `nav_tabs` and `load_more`. Create buttons sit in the list toolbar.
- Closing a dialog is never a feature-gated event, so a dialog cannot be
  trapped open when its feature is switched off elsewhere.
- Resource-link subtitles, member roles and label colours are translated.

### Fixed

- **"Nest an existing project" only offers, and accepts, projects the viewer can
  see.** The picker listed every project on the site and the save took any uuid
  the client sent. The set is re-resolved at save time; `link_subproject/2`
  also refuses an archived project (`:archived`). Templates stay a shared
  library.
- The calendar's "overdue only" test no longer fails in the first days of a
  month; five mis-indented `phx-disable-with` attributes re-aligned.

### Added

- `core_ui_api_conformance_test.exs` pins the core component attrs and slots the
  LiveViews rely on, so an older core fails with a message naming the missing piece.

## 0.27.0 - 2026-09-26

PR #46 plus its post-merge review
(`dev_docs/pull_requests/2026/46-core-resource-folders/CLAUDE_REVIEW.md`).

### Changed

- **Requires `phoenix_kit` >= 2.38.0** (pin `>= 2.38.0 and < 3.0.0`). Project
  files, the media reorganizer, file icons and activity logging now run on
  core's shared toolkits instead of local copies:
  `Storage.ResourceFolders`, `Reorganizer.ResourceSource`, `Utils.Format`,
  `PhoenixKitWeb.Actor` and `PhoenixKit.Activity.log/3`. Behaviour is
  unchanged; `MediaReorganizer` shrinks to a declaration.
- The activity actor is read from the scope first, then the bare current
  user, the same way every module now reads it.
- Edit forms (project, template, task, assignment) open on the language being
  viewed; new forms still open on the main language, which holds the
  required fields.
- Edit pages' admin trail names the record as a crumb and titles the page
  "Edit" (`… / Projects / Test / Edit`); a form opened in the drawer keeps a
  heading that names the record.

### Fixed

- A parent hook answering the ensure form differently from the bare form no
  longer creates a second project folder on the next upload.
- A parent hook with no clause for the ensure form no longer places a new
  folder at the root, where the Files page could not find a host-named one.

## 0.26.0 - 2026-09-16

PR #45 plus its post-merge review
(`dev_docs/pull_requests/2026/45-media-reorganizer/CLAUDE_REVIEW.md`).

### Added

- `PhoenixKitProjects.MediaReorganizer`, a plan source for core's media
  reorganizer (`mix phoenix_kit.media.reorganize`, core ≥ 2.24.0), registered
  through `media_reorganizer/0`. It plans moving each project's legacy
  `project-<uuid>` folder to where the `:attachments_parent_folder` /
  `:attachments_folder_name` hooks place it, and reports what it will not
  move: duplicates, copies living elsewhere, orphaned folders of deleted
  projects, and failing or root-answering hooks. A host with no parent hook
  configured gets reports only, never a move.

### Fixed

- A stray legacy copy under an unrelated parent is reported even when the
  same project is also a duplicate (live at root and under its target).
## 0.25.1 - 2026-09-15

Post-merge review of PR #44 (`dev_docs/pull_requests/2026/44-attachments-parent-folder/CLAUDE_REVIEW.md`).
0.25.0 was never published; its entry below ships in this release.

### Changed

- `Attachments.remove_file/3` takes the actor uuid, like its siblings, and
  `list_files`, `attach_files` and `remove_file` all accept a loaded
  `%Project{}`. The Files page passes the struct, so a refresh no longer
  re-reads the project row.
- The folder-hook contract is now stated: a project's folder is found by the
  `{parent, name}` pair the hooks answer (core records no owner on a folder),
  so that pair must be unique per project. Two projects answering the same
  parent AND the same host name share one folder and see each other's files.

### Fixed

- Removing a file could silently do nothing — "File removed." while the file
  stayed — under an actor-dependent parent hook, because `remove_file`
  resolved the folder without the actor.
- Folder lookups skip trashed folders. Core's name/parent unique index ignores
  trashed rows, so a trashed project folder and its live replacement coexist,
  and Projects could keep attaching into the trashed one.
- Placing a portal image in `Portal submissions` is best-effort for real: a
  raise while resolving the folder no longer refuses the whole report and
  orphans the image that was just stored.
- A raising `:attachments_folder_name` hook falls back to the deterministic
  name instead of blanking the Files page; both hooks also survive an `:exit`.

## 0.25.0 - 2026-09-14

A project's attachment folder can now live under a host-configured parent
instead of always at the storage root.

### Added

- `Attachments.parent_folder_uuid/2` and `Attachments.folder_name/2` consult
  two new host hooks — `:attachments_parent_folder` (`fun(kind, actor_uuid,
  subject)` or `fun(kind, actor_uuid)`, subject `%Project{}` for lookups,
  `{:ensure, %Project{}}` for creation) and `:attachments_folder_name`
  (`fun(resource, actor) :: {:ok, name} | nil`) — falling back to no parent
  and the deterministic `project-<uuid>` name when unconfigured, exactly
  today's behaviour.
- `ensure_folder/2` and `folder_uuid/2` take an optional actor uuid (attached
  to a created folder's `user_uuid`) and accept either a project uuid or a
  loaded `%Project{}`; resolution order is host-name-under-parent →
  deterministic-name-under-parent → deterministic-name-at-root →
  deterministic-name-anywhere, so a legacy root `project-<uuid>` folder is
  found and reused rather than twinned once a parent hook is configured.
  `folder_uuid/2` never creates anything (render-safe).
- Portal submissions (`Portal.store_attachments/2`) now place a stored
  attachment into `<project folder>/Portal submissions/` on every install,
  hooks or not — without hooks that is a root `project-<uuid>` folder,
  created on the first report carrying an image; best-effort — a submission
  is still saved if the folder cannot be resolved.
- `list_files/2` and `attach_files/3` also take an optional actor uuid, so a
  folder they lazily resolve or create is attributed and parent-chained the
  same as one created via `ensure_folder/2`.

### Fixed

- `folder_uuid/2` is now render-safe for a malformed uuid string (it no
  longer lets an `Ecto.Query.CastError` escape from the underlying
  `Repo.get/2`).
- Portal's `ensure_child/3` retry (the unique-index race on
  `[:parent_uuid, :name]`) is bounded to one attempt instead of recursing
  unconditionally on any changeset error, so a persistent failure can't hang
  the public portal endpoint.

## 0.24.1 - 2026-09-13

Follow-ups from the PR #43 quality sweep, plus one performance fix it flagged
and deferred.

### Fixed

- `list_projects_for/2`'s non-admin scoping no longer materialises a full
  `%Project{}` struct per accessible project just to read its uuid.
  `Members.accessible_project_uuids/1` selects uuids directly across the same
  three access paths (direct membership, group grants, "everyone"-visible
  projects); `phoenix_kit_dashboard_viewer_context/2`'s `limit: 2` call is
  the caller this mattered most for.
- The settings page's `switch_settings_tab` event accepted any string, and
  every settings card's visibility keyed off `@active_tab != <id>` — an
  unrecognised tab id blanked every card. Whitelisted the five known ids.
- Restored the `Run: createdb ... && mix test.setup` hint text in
  `test_helper.exs`, mangled into a run-on line by an earlier commit.
- Fixed two tests from PR #43 that could not fail as written: one asserted
  `nil` for both a real and a nonsense context kind, and one hit the database
  from a plain `ExUnit.Case` with no sandboxed connection, passing only
  because the query's own rescue swallowed the resulting ownership error.
  Moved the DB-backed checks to a proper integration test with real
  membership rows.
- The embedded `ProjectFormLive`/`AssignmentFormLive` `:edit` tests asserted
  only that a form rendered, indistinguishable from a blank `:new` form. They
  now assert the loaded record's own data.

## 0.24.0 - 2026-09-11

PR #43 — declares the two places a dashboard can appear inside Projects.

### Added

- **Dashboard slots.** `PhoenixKitProjects.phoenix_kit_dashboard_slots/0` — a
  duck-typed contract (mirrors `phoenix_kit_widgets/0`; no dependency on
  `phoenix_kit_dashboards`) declaring two places a dashboard may be shown:
  a sidebar sub-tab beside the project list ("Projects dashboard",
  context-free — a widget bound to *the viewer's own* project still resolves
  there) and the Dashboard tab inside every project page ("Project page",
  supplying the `projects.project` context so one shared board serves every
  project, overridable per project from its Modules panel).
- **`phoenix_kit_dashboard_viewer_context/2`** — resolves "my project" for a
  viewer on the module-wide slot: answers only when exactly one project is
  reachable, `nil` otherwise, rather than guessing "most recently visited".
- The widgets' shared project-picker field now declares
  `context: "projects.project"`, letting the dashboards host offer "the
  project this page is about" / "my project" as bind sources for it.

### Fixed

- `mix.exs` declared `phoenix_kit_templates` as a dependency with no matching
  entry in `mix.lock`, so a clean checkout stopped at "the dependency is not
  locked" before compiling anything — invisible to every gate in the release
  playbook, which runs after `deps.get`.
- 7 user-visible strings (permission-matrix label/description/sub-permission,
  4 per-project subtab labels) reached no gettext catalogue at all across all
  7 locales.

## 0.23.3 - 2026-09-07

### Fixed

- Project Settings page's title was "Project settings" (with a redundant
  "settings" word) instead of "Projects", which is what the sidebar and
  every other Settings page's breadcrumb-title convention call for.

## 0.23.2 - 2026-09-07

### Added

- Tabs on the Project Settings page — New Project Page / Workflow
  Statuses / Task List Controls / Timeline Chart / Calendar, replacing
  one long five-card scroll, matching the tabbed treatment core applies
  to its own Settings pages.

## 0.23.1 - 2026-09-07

### Fixed

- `<.page_header>` no longer duplicates the page title on standalone admin pages (Files, Members, Activity, and every form) — the top breadcrumb bar already shows it. The title still renders when the page is embedded via `live_render`, where it's the only title available.

## 0.23.0 - 2026-09-05

PR #41 — the per-item reads on the hot paths are batched. Twelve N+1s, the
worst of them on surfaces that re-run on a timer.

### Added

- **`Projects.assignments_by_project/1`** — the accepted assignments of a set
  of projects *and every sub-project beneath them*, as
  `%{project_uuid => [Assignment.t()]}`: one `WHERE project_uuid IN (…)` read
  per depth level rather than one per node. Filter, order and preloads are
  identical to `list_assignments/1`, which is what makes it a drop-in base for
  the tree walkers.
- **`Projects.project_tree_summaries/1`** and **`ScheduleLayout.trees/1`** —
  the plural forms of `project_tree_summary/1` and `tree/1`, built off that one
  read. The singular forms delegate to them, so both shapes stay in step.
- **`Features.flags/1`**, **`Extensions.enabled_map/1`**,
  **`Grants.subject_reaches/1`**, **`Portal.review_details_for/1`**,
  **`People.names_by_uuid/2`**, **`Attachments.download_urls/1`** — batched
  forms of the per-item lookups the Modules panel, the members page, the review
  queue and the files page were making in a loop.
- **`Projects.max_subproject_depth/0`** — the depth bound the forest read and
  both tree builders share, so the loader and the builders cannot disagree
  about where to stop.
- `Projects.list_all_dependencies/1` now also accepts a list of project uuids.
- `test/support/query_counter.ex` — counts the statements a function runs, via
  repo telemetry, so the new suites assert what actually matters: that the
  count follows the depth, not the number of projects.

### Changed

- **The dashboard widgets and the Overview no longer re-run the per-project
  N+1.** `RunningWidget` (every 15 s), `CalendarWidget` (every 60 s) and
  `OverviewLive` walked `project_tree_summary/1` — and `ScheduleLayout.tree/1`
  — once per project and recursively per sub-project. On a page that refreshes
  on a tick, per connected viewer, that is the cost that matters.
- **`Features.gates/1` resolves from one context read.** It was asking the
  database per flag *and* per `requires` hop — 22 reads for the 16 gates, on
  every project-page mount and every modules-changed broadcast.
- Both tree builders now carry the set of projects on the path down to them, so
  a cycle in bad data is skipped at the edge instead of recursing; and a node at
  the depth cap is not built at all rather than read as falsely empty.

### Fixed

- `Projects.quick_add_assignment/3` documented itself as adding the task "with
  the project's defaults". It sets the title and nothing else — the assignment
  takes the schema's own defaults plus the computed bottom position. `opts` is
  accepted and ignored; the doc now says so.
- `RunningTiers.prioritize/4` hand-rolled a Schwartzian transform that
  `Enum.sort_by/2` already performs.

## 0.22.0 - 2026-09-05

PR #40 — the project page becomes top-level tabs, forms open as a drawer over
it, and a task can be a one-off. **Needs phoenix_kit 2.14.2 or newer** (core
V183). The `~> 2.0` requirement is unchanged and deliberately stays wide — a
pin that excluded a core minor would break `mix deps.get` for hosts running
this module beside a newer core — so the real floor is documented in `mix.exs`
rather than encoded; on an older 2.x this release does not compile.

### Added

- **Top-level project tabs.** Tasks is one tab holding the list, board,
  timeline and calendar views (`/:id/tasks[/board|timeline|calendar]`); every
  enabled extension and Comments are its peers, served by a `projects/:id/:tab`
  catch-all declared after every literal sibling. A tab the project has gated
  off is never landed on — with Tasks itself off the page opens on the first
  extension tab, or Comments, or the empty state, and a live change to the
  Modules panel re-gates the open page.
- **Forms as a right-hand drawer.** `PopupHost` renders core's
  `<.modal placement={:end}>` per frame instead of a hand-rolled `<dialog>`, so
  a create/edit form opens over the page it belongs to. A form with unsaved
  input tells its host (`:dirty`), and the frame then refuses Esc and the
  backdrop — its own Cancel, which confirms, is the way out.
- **Quick-add and one-off tasks** (chain V15). Adding a task to a project no
  longer mints a reusable library entry: `tasks.ad_hoc` keeps quick-added tasks
  out of the library list, pickers and counts, and the library page grows a
  Library / One-off lens with "Add to the library" promotion. Task and
  assignment are written in one transaction under a project-row lock, so two
  people adding at once cannot claim the same position.
- **"Just a space"** — a fifth starting point on the new-project form for a
  project with no task list at all, plus Tasks as an explicit toggle.
- **The Overview's pieces as dashboard widgets** — `projects.running`,
  `projects.upcoming` and `projects.calendar`, so a dashboards-module board can
  stand in for the page. All three are viewer-scoped at the query.
- **Site-configurable task-list controls** (`ListControls`, on
  `/admin/settings/projects`): the lens and sort appear only when they can
  change what is on screen, or always, or never.
- **A real breadcrumb trail on every page** (`Web.Crumbs`), including a
  sub-project's parent chain — with any ancestor the reader may not view left
  out of it.

### Changed

- **The project list is the module's landing page.** The Overview keeps its
  route as the last subtab. The `list` segment leaves project URLs; the old
  `/admin/projects/list/…` addresses redirect to the same path without it.
- **Whiteboards no longer need a background file** (chain V16, core V183). A
  board is its row and its shapes are annotations anchored to it; the salted
  white-PNG bridge is gone from the create path. Boards made by it, and boards
  over a real image, keep their file and render exactly as before. Deleting a
  project now also deletes its file-less boards' shapes, which no cascade could
  reach.
- **Every "who can X" floor for a task capability now requires the task list.**
  A project that is only its whiteboards is not asked who may create tasks.
- **The "Full tracker" preset is derived from the gate list** rather than typed
  out — the hand-kept map had missed `lifecycle`, `ledger` and `view_board`, so
  applying Full over Simple left three explicit falses standing.
- Catalog strings — extension names and descriptions, feature-flag labels,
  archetype copy — are registered with `gettext_noop/1` and translated at
  render, so they stop rendering English in every locale.

### Fixed

- **A form opened in the drawer no longer steals the browser tab's title.**
  LiveView applies every LV's `page_title`, nested ones included; an embedded
  form now keeps its heading and leaves the tab to the page.
- **A client-supplied embed session cannot name its own user or topic.**
  `current_user_uuid`, `mode`, `pubsub_topic` and `frame_ref` are stripped from
  every `:opened` payload at both ends, so a crafted `phx-value-session` cannot
  open a form as someone else.
- **A contributed tab requires its own module's permission.** The registry gate
  existed but nothing consulted `module_key`, so any projects viewer could read
  a sibling module's linked data through a tab.
- **Whiteboard drawing is write-gated.** `can_write` reaches the canvas as
  `can_annotate`; a reader without it sees every board locked. Board deletion
  is identity-gated like creation.
- `LiveCase.fake_scope/1` builds a real `%User{}` rather than a look-alike map.
  `phoenix_kit_comments` 0.4.5 resolves the viewer's admin flag on every
  `update/2` through core's `Roles.user_has_role_owner?/1`, which clauses on the
  struct — the map crashed every page hosting the comments component.
- `ProjectShowLive`'s embed-mount clause derives its placeholder assigns from
  `not_found_assigns/0` instead of repeating all 49 of them, and `TasksLive`'s
  `one_off_count` gets the mount default its three siblings already had.

## 0.21.2 - 2026-08-21

### Changed

- **`AssignmentFormLive` uses core's `<.nav_tabs>`** for the
  create-new / from-library (and nest-existing) switchers. The local
  `TabsStrip` is deleted; its `phx-value-value` payload — and the native
  `value=` workaround LiveView's `extractMeta` required — go with it.
  Handlers and tests match on `tab` (#38).

## 0.21.1 - 2026-08-11

### Changed

- Dependency updates: `phoenix_kit` 2.2.0 and the transitive set it pulls
  (`phoenix` 1.8.10, `hackney` 4.7.3). No source changes in this package.

## 0.21.0 - 2026-08-10

### Changed

- **⚠️ Requires `phoenix_kit ~> 2.0`.** The core pin moved to `~> 2.0`, so this
  release no longer resolves against core 1.7.

  Core 2.0.0 squashes the migration chain into a single `V135` baseline and makes
  V135 the chain's floor: `mix ecto.migrate` now *refuses* on a database below it
  rather than migrating. Check `mix phoenix_kit.status` **before** upgrading. A
  host below V135 must install `phoenix_kit 1.7.236` — the migration bridge, the
  last release carrying the full pre-squash chain — migrate until the reported
  version is at least V135, and only then move to 2.0.

  This package does not call migration internals, so the change is the pin
  itself.

- Sibling pins raised in step, each to that package's first release requiring
  core 2.0: `phoenix_kit_ai` → `~> 0.18`, `phoenix_kit_staff` → `~> 0.8`,
  `phoenix_kit_comments` → `~> 0.3`, `phoenix_kit_entities` → `~> 0.3`.
  `phoenix_kit_comments` 0.3.0 is a **security release**; see its CHANGELOG.
- `AITranslateBinding.source_fields/2` gains `@impl true`. The annotation was
  deliberately omitted while the callback existed only in an unreleased
  `phoenix_kit_ai` — annotating a callback the pinned behaviour does not declare
  warns just as loudly. ai **0.18.0** adds `source_fields/2` to the `FormBinding`
  behaviour for its new VALUE MODE, and the pin here is now `~> 0.18`, so the
  annotation is correct and its absence is what fails
  `--warnings-as-errors`.

### Fixed

- **Cyrillic or Greek status names produced an empty slug (PR #36).**
  `ProjectStatus.slugify/1` delegated to core without `transliterate: true`,
  which defaulted to `false` on the core this module was pinned to — after which
  the `[^a-z0-9]+` pass deleted every non-ASCII character. (Under core 2.0 the
  option is accepted-and-ignored because romanization is always on, so the
  argument is now redundant rather than load-bearing.)

## 0.20.0 - 2026-08-06

**List state lives in the URL, and the core floor finally names what the module actually needs.** Search, status filter and sort on Projects / Tasks / Templates are now query-string state, so a filtered list is a real link — shareable, reload-proof, and Back returns to the previous query instead of leaving the page. They get there via core's `PhoenixKitWeb.Live.UrlState` in `mode: :history`, which never exports `handle_params/3` and so keeps all three LiveViews embeddable. That module first shipped in `phoenix_kit` 1.7.231, while the declared requirement still said 1.7.189 and the lock pinned 1.7.216 — a fresh `mix deps.get` resolved a core this module could not compile against. The floor moves to `~> 1.7.231`. Post-merge review of #34 (`dev_docs/pull_requests/2026/34-core-version-floor/CLAUDE_REVIEW.md`) verified the floor against core's history and fixed three documentation defects around it.

### Added

- **URL-backed list state** on `ProjectsLive`, `TasksLive` and `TemplatesLive` (`use PhoenixKitWeb.Live.UrlState, mode: :history`): search (`q`), sort field + direction (`sort` / `dir`), and — on Projects — the status filter (`status`). Deliberately *not* in the URL: `loaded_count` (a shared link would drag hundreds of rows), `visible_columns` (a stored per-user preference a link must not override), and the tasks List/Groups view mode (embedders preset it through the session, and a URL default would silently overwrite that on an embedded mount).

### Changed

- **Minimum `phoenix_kit` is now `~> 1.7.231`** — the release shipping `PhoenixKitWeb.Live.UrlState` and its `mode: :history` option. It supersedes the earlier floors (V125/V127/V128, 1.7.184 for the `Checkbox` attrs, 1.7.189 for `PhoenixKit.SchemaPrefix`). Bounded rather than open-ended: core minors are not assumed compatible, so a 1.8 core fails resolution here instead of surfacing as a compile error in a consumer's app.
- **Dependency upgrades** — `phoenix_kit` → 1.7.232, plus transitive `etcher`, `leaf`, `mdex`, `oban`, `ranch`, `req`, `swoosh`, `tesla`.

### Fixed

- **`mix precommit` could not pass** — core 1.7.232 makes `igniter` an optional dependency, which drops it and seven transitive deps (`ex_ast`, `glob_ex`, `owl`, `rewrite`, `sourceror`, `spitfire`, `text_diff`) out of the resolved tree while leaving them stranded in `mix.lock`. The gate's `deps.unlock --check-unused` step aborted on them, so credo and dialyzer never ran. Lock pruned.
- **The dependency comment in `mix.exs` mis-stated its own constraint** — it justified `~>` as excluding "a future 2.0" when `~> 1.7.231` in fact excludes 1.8.0, and its list of superseded floors had dropped 1.7.189 / `PhoenixKit.SchemaPrefix`, the very requirement being replaced.
- **`AGENTS.md` documented the core floor as `~> 1.7.128` / `~> 1.7.121`** in two places, and carried a ⚠️ "Projects CI stays red until core releases V125" warning for a situation resolved a hundred-odd core releases ago. Both now reference the real floor; the release-ordering note is recast as the standing pattern for the next cross-repo schema change.

## 0.19.1 - 2026-07-22

**Migrate the four multilang forms onto `phoenix_kit_ai`'s bundled `ai_multilang_tabs`.** `AssignmentFormLive`, `ProjectFormLive`, `TaskFormLive`, and `TemplateFormLive` each replace a hand-rolled `<.multilang_tabs>` + sibling AI-translate button/progress/hint row with the single `<.ai_multilang_tabs>` component, dropping ~25 lines of duplicated markup. No behavior change; reviewed post-merge with no issues found (`dev_docs/pull_requests/2026/32-ai-multilang-tabs-migration/CLAUDE_REVIEW.md`).

### Changed

- **Multilang form tabs** now render via `phoenix_kit_ai`'s `<.ai_multilang_tabs>` instead of a hand-built tabs + AI-row pair, in `AssignmentFormLive`, `ProjectFormLive`, `TaskFormLive`, `TemplateFormLive`.

## 0.19.0 - 2026-07-20

**Admin UI overhaul: shared list architecture, breadcrumb chrome, hybrid search.** Every list page (Projects / Tasks / Templates) now runs on one shared architecture (`Web.ListUi`): no in-content header row (create actions live in the admin breadcrumb + a list-foot add-row), optional-column dropdowns with batched lookups (Created by / Uses / Last used), recency-default sort, and a hybrid client/server search — the full set loads and filters client-side up to 100 rows, SQL `ilike` + pagination past that. The show page moved its identity into the site breadcrumb ("Admin Panel / Templates / ‹name›"), every title in the module is now a link, and the Tasks Groups view gained a responsive card grid with an icon-only List/Groups switcher in the toolbar. Rides several core additions not yet released to Hex (`BeamLabEU/phoenix_kit#650`) — the search-loading spinner and the Groups/List toggle silently no-op until that core version ships; see the review doc for detail. Closed out with a quality sweep (activity-logging error branches, dead-code removal, doc sync) and this release's own review (`dev_docs/pull_requests/2026/31-admin-ui-overhaul-list-architecture/CLAUDE_REVIEW.md`), which found and fixed three more issues on top.

### Added

- **Shared list architecture (`PhoenixKitProjects.Web.ListUi`).** Column visibility persistence, search-param coercion, and the Columns dropdown component, used by `ProjectsLive`, `TasksLive`, `TemplatesLive` in place of three bespoke implementations.
- **Hybrid search.** ≤100 rows: the full set loads and the core `TableLocalSearch` hook filters client-side with no round trip. >100 rows: escaped SQL `ilike` over primary + translated values, with load-more pagination and the core search spinner.
- **New list columns**: Created by (activity-log resolution, batched per page), template Uses/Last used (via a durable `settings["created_from_template_uuid"]` back-link stamped atomically on clone), task Uses/Last used (via assignment references).
- **Show page breadcrumb identity.** The standalone admin show page drops its back-link + h1 row — the breadcrumb section now carries both; embeds keep the full header.
- **Clickable titles everywhere** — list titles, assignment rows, sub-project names — with emit-mode wiring for embedded hosts.
- **Tasks Groups view**: a responsive card grid plus a columnar Standalone list; the List/Groups switcher is an icon-only join in the toolbar's trailing slot.

### Fixed

- **DnD reorder gating didn't account for load-more pagination truncation** (`ProjectsLive`/`TasksLive`/`TemplatesLive`). With manual sort, no search/filter, and >100 total rows, dragging within the first loaded page silently renumbered only the visible rows to `1..N`, corrupting the untouched rows' relative order. DnD now also waits for the full set to be loaded.
- **`DashboardWidgets.project_options/0` rescued every exception**, not just DB errors — a genuine programming error would have degraded silently instead of surfacing. Narrowed to the module's declared DB-error set.
- **A test assertion always passed regardless of the rendered HTML** (`refute html =~ "..." and false`, an operator-precedence bug) — would have silently missed a regression in the "Last used" column. Fixed to check the real condition.
- Six mutation handlers (`detach_subproject`, `link_subproject`, sub-project create/edit saves, `generate_default_statuses`, inline `create_task`) now log on their error branches, not just on success. `ProjectsSettingsLive` gained the module-standard debug-logged `handle_info` catch-all it was missing.

## 0.18.0 - 2026-07-17

**Calendar everywhere + quality sweep.** Every project now has a **Calendar tab** alongside List/Timeline, rendering the exact same schedule as the Timeline (shared `ScheduleLayout` walk) as all-day bars on a month grid. The Overview dashboard's calendar is reworked **task-first**: every task from every project on the day it runs, Google Calendar-style, with a whole-day popup on a busy day or its "+N more" link. Both calendars share a new **assignee/overdue filter** — person chips (inherited through team/department by default, with a "Direct only" narrow), an Unassigned lens, and an Overdue-only toggle — living in a Filters popup. Floors `phoenix_live_calendar ~> 0.3`, whose new toolbar slots host the filter inside the calendar chrome itself. A quality sweep (PR-review catch-up on #25–#28, a delta audit, and an AI-panel triage) rode the same branch; this release's own review (see `dev_docs/pull_requests/2026/30-calendar-everywhere-assignee-filters/CLAUDE_REVIEW.md`) found and fixed three more issues on top.

### Added

- **Project Calendar tab (`ProjectCalendarLive`).** List / Timeline / Calendar tabs on every project; the Calendar renders the shared `ScheduleLayout` schedule as month-grid bars, colored by status, with a sub-project bar spanning its subtree (descendant-aware — any matching descendant keeps the parent bar under a filter). Lazy-mounted on first open, kept mounted after. Embeddable via `live_render` like the Timeline tab.
- **`PhoenixKitProjects.ScheduleLayout`.** The tree-flatten + hour-precise, weekday/weekend-aware walk shared by the Timeline and Calendar tabs, so the two views can never disagree about a task's dates.
- **Task-first Overview calendar.** Tasks mode (every task across every project, capped per day with a "+N more") is now the default, with a whole-day popup (`<.day_popup_modal>`) listing everything scheduled that day — status, lateness, provenance. The original one-bar-per-project view stays as Projects mode; an Agenda view was added to Tasks mode.
- **Assignee & overdue filters (`PhoenixKitProjects.Assignees`, `Web.AssigneeFilter`, `<.assignee_filter_panel>`).** A Filters popup shared by both calendars: a multi-person search picker, quick-adders for Me/Unassigned, "Personal only" (direct assignment only, vs. inherited through team/department), and "Overdue only" (not done, past its scheduled span). All active filters union.
- **New dependency — `phoenix_live_calendar ~> 0.3`** (toolbar slots for embedding the filter panel in the calendar's own chrome).

### Fixed

- **`ProjectsBoardWidget` crashed on every render of its default Grid view** (stray `@compact` reference to an assign the widget never sets — this widget has no compact view). Fixed at review; see the review doc for detail.
- **An open whole-day popup went stale after a PubSub reload or filter change**, in both the Overview and the project Calendar tab — a task's status/lateness could be shown stale, or a removed task could still be listed, until the popup was closed and reopened. Both calendars now refresh an open popup's rows whenever the underlying event data is rebuilt.
- **Widget DB-read resilience rescues (added in the PR #28 follow-up) logged nothing.** Every "never crash the host dashboard" rescue across the seven dashboard widgets now logs a warning with the actual exception, instead of failing silently.

## 0.17.0 - 2026-07-08

**Dashboard widgets for `phoenix_kit_dashboards`.** Projects now contributes **seven** dashboard widgets through the duck-typed `PhoenixKitProjects.phoenix_kit_widgets/0` — a one-way contract (projects has no dependency on the dashboards package; its Registry discovers the plain-map list and gates visibility on the `"projects"` module + permission). Each widget is a `Phoenix.LiveComponent` the host renders with `settings` / `view` / `size` / `scope`, re-querying on the host's refresh tick, with per-view `min_size` floors so minimum boxes fit without scrollbars. Every data read is guarded behind an enablement check and reuses the projects badge components and attacker-proof colour guard.

### Added

- **Seven dashboard widgets** (`PhoenixKitProjects.DashboardWidgets` + `web/widgets/*`): `projects.board` (every project, coloured by status — attention-sorted grid / status counts), `projects.workload` (workspace lifecycle + task-status KPIs — detailed / simple), `projects.my_tasks` (the current user's open assignments via the host `scope` → staff person), `projects.deadlines` (running projects by nearest weekend-aware `planned_end`, overdue flagged, with an "only my projects" filter), `projects.status` / `projects.schedule` (one project's status / estimate + live ETA — detailed / simple), and `projects.tasks` (a project's ongoing todo + in-progress tasks — detailed / compact). Single-project widgets pick their project from a select of current projects, resolving stored values leniently (uuid / name / external id / substring).
- **`PhoenixKitProjects.Web.Components.DerivedStatusBadge.workflow_color/1`** is now public so widgets can colour status dots with the same `#hex`-only guard that keeps an attacker-controlled string out of the inline `style` attribute.

### Fixed

- **Deadlines widget "Only my projects" no longer under-reports.** The `only_mine` filter was applied *after* the row cap, so it narrowed the global nearest-`N` deadlines to the viewer's — which could render the widget empty (or short) even when the viewer had running projects whose deadlines fell just outside the global top-`N`. The viewer-filter now runs **before** the cap (new pure, unit-tested `scope_and_limit/4`), while still showing nothing when there's no resolvable viewer.

## 0.16.0 - 2026-06-29

**Overview month calendar of running projects.** The Overview dashboard's Running-projects panel gains a **List / Calendar** tab switch (`hero-list-bullet` / `hero-calendar-days`). The Calendar view renders every project as an all-day, multi-day "ongoing line" on a month grid: running projects span start → planned-end (always reaching at least today, so they read as ongoing), completed projects span start → completion, and scheduled projects get a one-day marker on their planned start. Bars are coloured by **project identity** (a stable colour per project, hashed over a fixed palette spread around the colour wheel) so adjacent and stacked bars stay tellable apart; a late project's **overdue tail** (the stretch past its planned end) is marked in the inverse of its own colour, so the length of the marked tail shows how late it is. Clicking a bar opens that project. Lazy-mounted on first switch, then kept so its paged month survives toggling. Pairs with the new `phoenix_live_calendar` 0.1.0 dependency.

### Added

- **Overview Calendar view (`OverviewLive`).** A new `List` / `Calendar` tab (core `<.nav_tabs>`) over the same Running-projects data. The Calendar embeds `PhoenixLiveCalendar.CalendarComponent` (month view, `fixed_weeks=false`, `expand_cells=true`) with an "About this calendar" info popover that describes the overdue indicator in the words of the configured animation. Bar clicks navigate to the project (or emit an `:opened` intent when the LV is embedded). Day/date placement is timezone-aware: one UTC `now` (for "deadline passed?") and one viewer-local `today` (for day placement) are computed once and threaded through the tier, sort, and calendar code so the Running cards, the sort order, and the calendar's late-marking all agree.
- **`PhoenixKitProjects.CalendarDisplay`.** Maps the dashboard's already-loaded summaries/projects to `PhoenixLiveCalendar.Event` structs (no extra queries — reuses the existing `project_tree_summary/1` pass). Owns the per-project colour palette, the overdue-tail `extra.highlight`, and the overdue-animation settings + `<style>` generation. Every interpolated CSS value is a validated enum or a clamped number, so the generated `<style>` is safe to `raw/1`-inject. Fully unit-tested (`calendar_display_test.exs`).
- **Calendar overdue animation settings (`/admin/settings/projects`).** A new card configures how a late project's overdue tail looks and animates — marker (diagonal inverse-colour **stripes** / **solid** inverse fill) × motion (**wave** / **flash** / **off**) plus speed, brightness range, and wave spread, each validated/clamped on read and write. A **live preview** re-renders from the same settings, and a "Reset to defaults" button restores them. Each change is recorded to the activity log (`projects.calendar_display_changed` / `projects.calendar_display_reset`).
- **`phoenix_live_calendar` CSS/JS source wiring.** `css_sources/0` now includes `:phoenix_live_calendar` (so the host's Tailwind scans the calendar's classes with no manual `@source`), and `js_sources/0` declares its `PhoenixLiveCalendarHooks` bundle (progressive-enhancement hooks — the calendar renders without JS). `config :phoenix_live_calendar, skip_install_check: true` silences the package's CSS-install check, since CSS is wired via core's sources compiler.

### Changed

- **New dependency — `phoenix_live_calendar ~> 0.1`** (0.1.0). Hex by default (publish-safe); `PHOENIX_LIVE_CALENDAR_PATH=../phoenix_live_calendar` builds against a local checkout, like the other `phoenix_live_*` deps.

## 0.15.0 - 2026-06-26

**Configurable Timeline (Gantt) appearance + cross-session reactivity.** A new **Timeline chart** card on `/admin/settings/projects` makes the whole Gantt look — bar labels, bars, what's shown, and dependency-arrow routing — globally configurable, with a live preview that updates as you change it. And a task reorder (plus project archive / unarchive / status change) now reflects on **every open** Timeline chart and project page, not just the session that made the change. Pairs with `phoenix_live_gantt` 0.4.0.

### Added

- **Timeline chart settings (`/admin/settings/projects`).** New `PhoenixKitProjects.GanttDisplay` stores global, presentation-only Gantt settings as plain `PhoenixKit.Settings` key/values and reads them back as the attr map `PhoenixLiveGantt.gantt/1` takes: bar-label style (`none` / `inside` / `outside` / `fit` / `watermark`) with side-alignment, overflow, fit threshold and watermark opacity; row height; minimum bar width; the progress / arrows / today-line / too-small-task-marker toggles; and dependency-arrow routing (route-around-bars + attachment mode). Every value is validated on the way in — enums against an allowed set, ratios clamped to `0.0..1.0`, ints clamped to range — so a malformed or unconfigured install always resolves to safe defaults that match the behavior shipped before this was configurable. A **live demo chart** on the settings card re-renders from the same settings as you change them; a "Reset to defaults" button restores all of them. Each change is recorded to the activity log (`projects.gantt_display_changed` / `projects.gantt_display_reset`). `ProjectGanttLive` reads the settings once at mount, so a change applies on the next chart load.

### Changed

- **Dependency floor raised — `phoenix_live_gantt` `~> 0.3` → `~> 0.4`.** 0.4.0 ships the bar-label API (`label_position` and friends), `row_height` / `min_bar_px`, and arrow-aware label placement that the new settings drive. `mix.lock` moves `phoenix_live_gantt` 0.3.0 → 0.4.0.

### Fixed

- **A task reorder now reflects on other open Timeline charts and project pages.** `Projects.reorder_assignments/3` broadcasts `:assignment_reordered`, and `ProjectShowLive` / `ProjectGanttLive` reload on it. Previously a reorder emitted no broadcast at all (the position writes are a bare two-pass `update_all` inside a transaction), so other open sessions never updated, and the acting view relied on the optimistic client-side card move while its server-side assigns could go stale. The acting handler now also reloads explicitly for immediate feedback.
- **Project archive / unarchive / status change now reflect on open Timeline charts.** `ProjectGanttLive` subscribes to `:project_archived`, `:project_unarchived`, and `:project_status_changed`, and `ProjectShowLive` to `:project_archived` / `:project_unarchived` — lifecycle events that were already broadcast but went unhandled by these views, so an open chart kept showing the pre-change state until reloaded.

## 0.14.0 - 2026-06-22

**Timeline (Gantt) keeps the user's manual order — it no longer reorders tasks by dependency.** This reverses 0.13.0's dependency-ordering: `phoenix_live_gantt` 0.3.0 ships a connector router that lays out *any* task order followably, so the Timeline now charts tasks in the exact order the user drag-positioned them. When a manual order places a dependent before its prerequisite, the chart draws an honest backward finish-to-start arrow rather than silently re-sorting the rows behind the user's back. Pairs with `phoenix_live_gantt` 0.3.0 (order-independent connector routing).

### Changed

- **The Timeline respects drag order, not dependency order.** `ProjectGanttLive` lays the waterfall out by each project's raw `position` again (`Layout.sequential` `:order`), and the flattened-tree row order is preserved as before via `extra.order`. 0.13.0 inserted a topological pre-sort so a prerequisite was always charted above its dependent; with 0.3.0's router that reorder is no longer needed — a backward dependency is now shown, not hidden. Behaviorally this is a revert of 0.13.0's headline change, which is why it lands as a new minor rather than a patch on top of it.
- **Dependency floor raised — `phoenix_live_gantt` `~> 0.1` → `~> 0.3`.** 0.3.0 is the floor because the order-independent connector router is what makes laying tasks out in raw drag order followable; on 0.2.x a violating order drew a tangled backward "conflict" detour. `mix.lock` moves `phoenix_live_gantt` 0.2.0 → 0.3.0.

### Internal

- Removed `order_by_dependencies/2` and `emit_in_dependency_order/4` from `ProjectGanttLive` (the greedy stable topological sort, ~70 lines) — the layout no longer pre-sorts, so the helpers and their `Projects.list_all_dependencies/1` read for ordering are gone (dependencies are still gathered tree-wide for the *connectors*). The rewritten "keeps the user's drag order" test now also asserts the backward dependency still renders as a connector (`data-from-id`/`data-to-id`), so the order-independent-routing claim is verified, not just commented.

## 0.13.0 - 2026-06-22

**Timeline (Gantt) lays tasks out in dependency order.** A prerequisite is now always charted before the task that depends on it — even when it was drag-positioned later — so finish-to-start arrows point forward instead of rendering as backward red "conflict" detours. Pairs with `phoenix_live_gantt` 0.2.0 (whole-week/month axis snapping, date-range week labels, solid arrowheads).

### Fixed

- **A prerequisite positioned after its dependent drew a backward "conflict" arrow.** When a prerequisite task was positioned (drag order) *after* the task depending on it, `ProjectGanttLive` laid the waterfall out by raw `position`, so the prerequisite was scheduled later and its finish-to-start connector pointed backward — a red dashed "conflict" detour — forcing the dependent's bar to weave around the misplaced prerequisite. The view now orders each project's assignments topologically (prerequisites first, drag-`position` as the tiebreaker) before the waterfall. No-op when the manual order already respects dependencies; cycle-safe (degrades to position order); out-of-scope dependencies are ignored.

### Changed

- **Dependency upgrade — `phoenix_live_gantt` → 0.2.0**, picked up automatically via the floating `~> 0.1` pin: whole-week/month axis snapping, date-range week labels, and solid arrowheads. Other transitive lock bumps: `phoenix_kit_ai` 0.10.0, `req` 0.6.2, `mdex` 0.13.1 / `mdex_native` 0.2.2. No `mix.exs` requirement-floor changes.

### Internal

- `order_by_dependencies/2` no longer re-sorts by `position` before the topological pass — `list_assignments` already returns rows position-ordered, so the sort was a no-op. The Gantt bar-position test helper now fails loudly on a markup miss instead of defaulting to `0.0` (which would have let the `<=` assertion pass trivially).

## 0.12.0 - 2026-06-18

**Timeline tab in embedded project views + host-insertable Gantt.** A host that embeds `ProjectShowLive` now gets the **List / Timeline** tab pair (previously embeds were list-only), and `ProjectGanttLive` (the Timeline view) is now in the embeddable-LV whitelist so hosts can insert it directly. URL-sync stays opt-in and off by default for embeds, so an embedded page never rewrites the host's address bar.

### Added

- **Timeline tab renders in embeds.** The List/Timeline tab bar now renders in every `ProjectShowLive` mount context (only templates stay list-only). The Timeline tab is a nested `live_render` of `ProjectGanttLive` — server-rendered SVG, so the chart shows even before any JS loads. The gantt stays lazy-mounted (only `live_render`ed once its tab is first opened) so a list-only embed pays nothing for it.
- **`ProjectGanttLive` is host-insertable.** Added to `Web.Helpers.embeddable_lvs/0` so `PopupHostLive` (`root_view`), `<.smart_link emit>`, emit `:opened`, and `next` frames can insert the Timeline view by module — the admin tab always rendered it via a direct `live_render`, which never consulted the whitelist, so it ran in our own UI yet stayed un-insertable by other apps. **All 10 LVs are now embeddable.**
- **`session["tab_url_sync"]` embed key** (`ProjectShowLive` only). Boolean, **defaults `false`** in embeds. Pass `true` (a real boolean) to opt an embed into `/gantt` deep-linking via the `ProjectTabsUrl` hook; the router-mounted standalone admin page enables it implicitly so its existing deep-linking keeps working.

### Changed

- **Embedded `ProjectShowLive` no longer rewrites the host URL on tab switch.** URL sync is off by default in embeds — `switch_tab` only pushes the `project_tab_url` event when `tab_url_sync?` is on, and the `ProjectTabsUrl` hook isn't attached otherwise. The tabs still switch instantly with or without it.
- **Dependency upgrade** — `phoenix_kit` → 1.7.162.

### Internal

- Embedding regression coverage grown to 43 `live_isolated/3` tests: `ProjectGanttLive` embed (off-router mount, `wrapper_class` override, whitelist round-trip through the `decode_embeddable_lv/1` decoder), embedded `ProjectShowLive` rendering the tab bar with a still-lazy gantt, and the URL-sync default-off / opt-in pair. `AGENTS.md` + `dev_docs/embedding_*` updated for the contract change (incl. the host-side gantt-JS-hooks note for the embedded Timeline).

## 0.11.0 - 2026-06-18

**Embedded current-user identity + broadcast-after-commit correctness.** Fixes the reported bug where the integrated comments composer showed *"Sign in to post a comment."* when an embeddable LiveView is rendered in a host app, and hardens every projects mutation so a rolled-back transaction can no longer leak a PubSub event.

### Fixed

- **Embedded comments composer + activity actor recorded no user.** An LV mounted via `live_render` (`:not_mounted_at_router`) never runs core's `:phoenix_kit_ensure_admin` `on_mount`, so `phoenix_kit_current_scope` / `phoenix_kit_current_user` were absent — the comments drawer flipped to *"Sign in to post a comment."* and `Activity.actor_uuid/1` logged `nil` for every embedded mutation. The host now bridges identity via `session["current_user_uuid"]` (a string uuid, never the `%User{}` struct), which `Web.Helpers.assign_embed_user/2` reloads into the scope at mount. Wired into all nine embeddable LVs, the nested gantt hop, the global settings panel, and `PopupHostLive` (which forwards the key into the root view and every stacked frame). Unknown / inactive / DB-error uuids degrade to anonymous, never a crash.
- **Phantom PubSub events on rollback.** Every in-transaction broadcast (`:project_deleted`, `:assignment_created`, `:project_completed`/`:project_reopened`, and the clone / closure-pull / template-dependency fan-out) now fires only *after* the enclosing transaction commits, so a rollback can no longer leak an event for a row that never persisted.
- **Gantt mount race.** `ProjectGanttLive` now subscribes to the root project's topic *before* its initial read, so a broadcast landing while the tree is building isn't dropped.

### Changed

- **Emit `:saved` payload trimmed (contract change for emit-mode hosts).** `{:projects, :saved, …}` now carries `record: %{uuid: …}` instead of the full Ecto struct — a preloaded record could ship user PII over a host-relayed, client-readable session. The `kind` conveys the type; a host that needs the record re-fetches it by uuid.
- **New `current_user_uuid` embed-session key**, documented in `dev_docs/embedding_emit.md`. Identity reconstruction drives audit attribution + the comments composer, **not authorization** — embedded mounts run no admin `on_mount`, so the host MUST gate the embedding page itself (a previously incorrect "embedded LVs self-gate" claim in the docs is corrected).
- **`broadcast: false` opt** added to `create_project/2`, `create_assignment/2`, and `add_dependency/3` (default `true`, backward compatible) so callers inside a larger transaction emit a single event after commit.
- **Dependency upgrades** — `phoenix_kit` → 1.7.161, `phoenix_kit_ai` → 0.9.0, `phoenix_kit_staff` → 0.6.0, `phoenix_kit_comments` → 0.2.11, `phoenix_live_view` → 1.2.3 (markdown handling in the dependency tree moved off `earmark` to `mdex`). No requirement-floor changes — existing constraints already admit the new versions.
- **`@spec` coverage** added across `paths`, `pub_sub`, `activity`, `l10n`, the web helpers, and every schema `changeset`.

### Internal

- Broadcast-suppression and embed actor-attribution regression tests (embed create → `assert_activity_logged`, inactive / empty / unknown-uuid degradation, `PopupHostLive` forwarding, settings-panel embed actor), plus Task changeset edge cases. `.dialyzer_ignore.exs` pruned of four stale filters for files removed in the AI-translation migration.

## 0.10.0 - 2026-06-14

**Gantt / Timeline view for projects.** The project show page gains a **List / Timeline** tab pair under the shared header. The new Timeline (`ProjectGanttLive`, on the [`phoenix_live_gantt`](https://hex.pm/packages/phoenix_live_gantt) package) renders the project's assignments as an hour-precise sequential schedule with dependency arrows, sub-project roll-ups, and live updates across the whole sub-project tree.

### Added

- **Timeline tab** — URL-driven (`/list/:id/gantt`) and instant (lazy-mounted with a loading skeleton on first open, then kept so zoom/expand survive tab switches). 5m/15m/hour/day/week/month zooms with auto-fit, timeline pagination, stable hierarchical row order, and fully localized chrome. Templates and embedded/emit renders stay list-only.
- **Zero-config module assets** — `css_sources/0` now includes `:phoenix_live_gantt` so the host's Tailwind scans the gantt classes with no manual `@source`. A new `js_sources/0` declares the gantt hook bundle for core's `:phoenix_kit_js_sources` compiler (a harmless no-op until that core release ships; the CSS resolves against current core today).
- **AI-translate on the assignment form** — the one-click AI-translate button/modal now covers the assignment `description` (the last translatable form that was missing it), matching the project/task/template forms. The description disables while a translation is in flight.

### Fixed

- **`NotLoaded` crash on `:project_updated`** — the lifecycle PubSub handler reloaded the project without the assignee preload, crashing the re-render for any project with an assignee (e.g. a second admin tab editing). Now reloads via `get_project_with_assignee/1`. Pinned by a regression test.
- **Blank page for a template on the `/gantt` route** — a template uuid reached via `/list/:id/gantt` resolved to the gantt tab, but the tab bar and gantt are both template-excluded, so the page rendered empty. Templates now pin to the List tab.

### Changed

- **Dependency upgrades** — `phoenix_kit` → 1.7.145, `phoenix_kit_ai` → 0.8.0, `phoenix_live_view` → 1.2.1, `phoenix` → 1.8.8 (plus `leaf`, `phoenix_kit_comments`, `phoenix_kit_entities`). No requirement-floor changes — existing constraints already admit the new versions.
- **Fused schedule + progress card** — the schedule summary and progress bar on the show page now read as one card (the progress bar is the card's bottom edge).
- **Assignment edit form polish** — the page title now names the task (“Edit task: …”); the language tabs connect to the description with a skeleton on switch; dropped the redundant “Task:” line and “Details” divider.
- **`version/0` reads `mix.exs @version`** so the module version can't drift from the release version.
- **Deduped schedule/assignee helpers** shared by `ProjectShowLive` and `ProjectGanttLive` into `Web.Helpers` (the extracted `assignment_hours/2` is now nil-safe for sub-project links).

## 0.9.3 - 2026-06-08

### Fixed

- **HexDocs warning** — `AITranslatable`'s moduledoc referenced the now-removed `c:PhoenixKit.Module.ai_translatables/0` callback (core dropped the callback in the AI-translation move). It now links the plain `PhoenixKitProjects.ai_translatables/0` function that PhoenixKitAI discovers by duck-typing, and the surrounding prose credits PhoenixKitAI (not core) for the pipeline. Docs-only; no code change.

## 0.9.2 - 2026-06-08

### Fixed

- **`phoenix_kit_ai` floor raised to `~> 0.4`** — the AI-translation move (`PhoenixKitAI.{Translatable,Translations,Components.AITranslate.*}`) actually ships in `phoenix_kit_ai` 0.4.0. The previous `~> 0.3` floor (shipped in 0.9.0/0.9.1) resolved to 0.3.0, which predates the move and fails to compile against this module's `AITranslatable` / `AITranslateBinding` / form LVs. Fresh installs of 0.9.0/0.9.1 were broken; this corrects the constraint.

### Changed

- Reordered the `PhoenixKitAI.Components.AITranslate.FormGlue` alias in the project/task/template form LiveViews so the `PhoenixKitAI.*` alias sorts ahead of `PhoenixKitProjects.*` (Credo `--strict` alphabetical-alias check). No behavior change.

## 0.9.1 - 2026-06-04

### Fixed

- **HexDocs warning** — `AITranslatable`'s moduledoc referenced the hidden `ai_translatables/0` impl as a function link; now points at the `c:PhoenixKit.Module.ai_translatables/0` callback instead. Docs-only; no code change.

## 0.9.0 - 2026-06-04

**AI translation now runs on the shared PhoenixKitAI pipeline.** The module's bespoke AI-translation stack (its own `Translations` context, `TranslateResourceWorker`, and `AITranslateBar`) is replaced by PhoenixKitAI's generic pipeline plus the shared translate modal/glue — the same one catalogue uses. Net deletion of ~3300 lines of duplicated machinery. Translatable fields are unchanged (project/template: `name` + `description`; task: `title` + `description`; assignment: `description`), stored as before in each schema's `translations` JSONB.

### Added

- **`PhoenixKitProjects.AITranslatable`** — the `PhoenixKitAI.Translatable` adapter for the four resource types (`project`, `template`, `task`, `assignment`), registered via `ai_translatables/0`. `source_fields/2` reads each schema's `translatable_fields/0` from `translations[lang]` or the primary column; `put_translation/4` merges results into the `translations` JSONB under a `FOR UPDATE` row lock so concurrent per-language jobs can't drop sibling languages; `fetch/2` validates the `is_template` flag so a project job can't cross-translate a template (or vice versa).
- **`PhoenixKitProjects.AITranslateBinding`** — the `PhoenixKitAI.Components.AITranslate.FormBinding` for the project/task/template form LVs (existing-translation langs, changeset merge, actor uuid).
- **"Taking a while" stall hint** on bulk translations — comes for free from the shared `FormGlue`.
- Adapter unit tests (`fetch` with `is_template` validation, `source_fields` column/override/blank handling, `put_translation` merge + `:resource_not_found` rollback).

### Changed

- **Added `phoenix_kit_ai ~> 0.3`** — the AI plugin now owns the generic translation pipeline (`PhoenixKitAI.{Translatable,Translations,TranslateWorker}` + the shared `AITranslate.{FormGlue,FormBinding}` UI) this module depends on.
- The project/task/template form LVs delegate their AI-translate wiring to the shared `FormGlue` instead of carrying an inline copy of the dispatch/config/handle_info state machine.
- The per-translation audit entry is now core's generic `ai.translation_added` (module `"ai"`) rather than `projects.translation_added`.
- `update_task/3` and `update_assignment_form/3` gain a `broadcast: false` option (mirroring `update_project/3`); the translation adapter passes it so a write inside its `FOR UPDATE` transaction doesn't fire a pre-commit `:*_updated` broadcast. Existing 2-arity callers are unaffected.

### Removed

- The bespoke `PhoenixKitProjects.Translations` context, `Workers.TranslateResourceWorker`, and `Web.Components.AITranslateBar` (plus the `Web.AITranslateFormHelpers` module) — behaviour is now covered by PhoenixKitAI.

### Fixed

- Post-merge review follow-ups (PR #18): flattened `AITranslatable.source_value/2`, aligned the blank-binary predicate across the adapter and binding, and fixed `credo --strict` alias ordering of the shared `FormGlue` alias in the three form LVs.

## 0.8.0 - 2026-06-01

**Nested sub-projects** — an assignment can now embed a whole child project in its parent's timeline *instead of* a task template, so a project becomes a first-class step inside another project. The child is the source of truth; its status, progress, planned hours, and completion **roll up** the tree (depth-capped, empty children neutral) and the linking row behaves like any task — drag to reorder, give it dependencies, remove it. Also adds a polymorphic **assignee on projects** (and therefore sub-projects), mirroring the one-of team/department/person shape assignments already use.

### Added

- **Sub-projects** (core V127 — `child_project_uuid` on `phoenix_kit_project_assignments`). An assignment carries *exactly one* of `task_uuid` / `child_project_uuid` (DB XOR check + `Assignment.validate_task_xor_child/1`). Context API: `create_subproject/2` (fresh child), `link_subproject/2` (nest an existing standalone project), `detach_subproject/1` (pop a child back out as standalone), `available_projects_to_link/1`. The single-parent guarantee is a partial unique index; cycles are blocked by an ancestor check serialized with a transaction-scoped advisory lock.
- **Rollup** — a linking row carries denormalized `status` / `progress_pct` / hours / completion synced from the child via `Assignment.subproject_changeset/2`; `recompute_project_completion/1` propagates changes up the parent chain after each child settles. Empty sub-projects are neutral in the progress average (kept in the count, dropped from the denominator).
- **`Projects.project_tree_summary/1`** — recursive per-node dashboard summary (task breakdown + nested child summaries), rendered by the reworked `running_card` component.
- **Assignee on projects** (core V128 — polymorphic `assigned_team_uuid` / `assigned_department_uuid` / `assigned_person_uuid`, one-of via a `num_nonnulls(...) <= 1` CHECK + `Project.validate_single_assignee/1`). `Projects.get_project_with_assignee/1` preloads it.
- **Helpers** — `Assignment.label/2` (locale-aware title for a task *or* sub-project, single render source of truth), `Assignment.subproject?/1`, and `Statuses.lock_status_source/2` (server-side freeze of the status source once a project has started).
- **UI** — sub-project rows on `ProjectShowLive` (expand/collapse inset child tasks, "Make standalone", "Open", remove-with-subtree), `AssignmentFormLive` sub-project mode ("create new child" / "nest existing project"), and a project-assignee picker on the project form.

### Changed

- **Minimum `phoenix_kit` is now `~> 1.7.128`** — the release shipping V127 (`child_project_uuid`, `task_uuid` made nullable, the task/child XOR check, single-parent unique index) and V128 (the project assignee columns). The features can't run on older cores.
- **Top-level listings, buckets, counts, and the workload tile exclude sub-projects** (`exclude_subprojects/1`) — an embedded child is reached through its parent's timeline, not as a standalone row. The exclusion is self-correcting: if the linking row disappears, the child re-surfaces at the top level.
- **Cloning a template deep-clones its sub-project subtree** — `create_project_from_template/2` recursively instantiates each sub-template into a fresh child project (the single-parent index forbids sharing), carrying multilang content, settings, status source, and assignee.
- **Deleting is subtree-aware** — `delete_project/1` and the sub-project clause of `delete_assignment/1` tear down the whole child subtree in one transaction (the `child_project_uuid` FK is `ON DELETE RESTRICT`, so children are removed explicitly, not orphaned).

### Fixed

- **Show-page progress matches the dashboard** — the project header now excludes empty sub-projects from the progress denominator, the same way `project_summaries/1` and `project_tree_summary/1` already did.
- **`delete_project/1` on a still-linked sub-project** returns `{:error, :still_a_subproject}` instead of raising `Ecto.ConstraintError` on the `ON DELETE RESTRICT` FK mid-transaction.
- **No `nil`-task crash on crafted events** — the `start` / `complete` / `reopen` / `track_progress` / `update_progress` handlers log activity metadata via the `nil`-safe `Assignment.label/1`, so an event aimed at a sub-project linking row (which has no task) can't dereference a nil task.
- **PR #16 review follow-ups** — clone fidelity (multilang/settings/assignee carried into deep clones), the link-cycle race (advisory lock), and child-task dependency rendering inside expanded sub-projects.

## 0.7.0 - 2026-05-31

User-defined **workflow statuses** for projects — a status vocabulary sourced from the optional `phoenix_kit_entities` catalog and **cemented locally when a project starts** (the module's template→instance philosophy), so a running project owns a frozen, independently-editable copy that later catalog edits don't touch. Also adds a free-form `external_id` reference, and folds in the PR #1/#12 follow-ups plus two rounds of post-merge review hardening.

### Added

- **Workflow statuses** (`PhoenixKitProjects.Statuses`) — an optional-dependency context (graceful degradation mirroring `Translations`: reads return `[]`/`nil`, provisioning returns `{:error, :entities_not_available}`, cementing is a no-op when entities is absent). A project draws its status list from a chosen `phoenix_kit_entities` catalog (or the admin-set global default); at `start_project/2` the list is snapshotted into the new `phoenix_kit_project_statuses` rows (`Schemas.ProjectStatus`) inside the same transaction. The selected status is addressed by a stable **slug** (`current_status_slug`), resolving against the live catalog before start and the cemented rows after.
- **Status localization** — primary-language titles are cemented as canonical labels and per-language overrides captured into each row's `translations` JSONB, resolved to the viewer's content locale on read. A **global default** ("show translated status titles") plus a per-project tri-state override gate display; translations are always captured regardless.
- **`/admin/settings/projects` page** (`ProjectsSettingsLive`, via `settings_tabs/0`) — pick the global default status list (or generate a starter one) and toggle translated-title display.
- **UI** — workflow-status badge, form status-source picker with live preview + "Generate default", show-page current-status picker, and a list-view status filter (`list_projects/1` / `count_projects/1` gain `:current_status_slug`).
- **`Project.external_id`** — free-form external reference (id/uuid/slug, max 255), included in the PubSub payload. No UI; set programmatically by host apps.
- **`Projects.scoped_assignments/2`** — single-query multi-endpoint scope check (used by dependency removal).

### Changed

- **Minimum `phoenix_kit` is now `~> 1.7.125`** — the V125 release that ships the workflow-status schema (`phoenix_kit_project_statuses` table + `status_entity_uuid` / `current_status_slug` / `settings` / `external_id` columns).
- **New optional dependency `phoenix_kit_entities` (`~> 0.2`)** — the status catalog source. Kept `optional: true` so it stays out of host closures; the feature degrades gracefully when it's absent.
- **`Project` schema** gains server-owned `status_entity_uuid` / `current_status_slug` (written only via `current_status_changeset/2`, never the form changeset) and a `settings` JSONB whose keys are whitelisted on cast.

### Fixed

- **PR follow-ups** — `unique_constraint` single-field edge (#9), `scoped_assignments/2` endpoint check in `remove_dependency` (#12), `validate_required(:counts_weekends)` (#16).
- **Re-cement is atomic** — switching a started project's status list updates the project, re-copies its local rows, and reconciles the selection in one transaction; `:project_updated` is broadcast only after commit, so a rollback can't leak a phantom event.
- **No dangling selection** — `current_status_slug` is cleared when a re-cement drops the selected status or when `remove_project_status/1` deletes the selected row.
- **`reverse_reference_count/1`** excludes started (cemented) projects, matching the entities "Used by N" semantics.
- **CSS-injection guard** — the badge only emits a colour into the inline `style` when it's bare hex; text colour is chosen by luminance for contrast.
- **`TranslateResourceWorker` uniqueness** — the `unique` state list now includes `:suspended` (added by Oban 2.20) so dedup covers every incomplete state and `compile --warnings-as-errors` stays clean.

## 0.6.0 - 2026-05-25

The projects / tasks / templates list views move onto `phoenix_kit`'s core list-UI toolkit and gain a strategy-driven bulk reorder, clickable column sort, and opt-in load-more pagination. The Task Library's Groups tab is reworked into a card-per-group layout.

### Added

- **Strategy-driven bulk reorder** — `Projects.reorder_projects_by/3`, `reorder_templates_by/3`, and `reorder_tasks_by/3` rewrite many positions at once by strategy (`:name_asc` / `:name_desc` / `:created_asc` / `:created_desc` / `:reverse`). Scope is either `:all` (rewrite every row contiguously) or a selected-uuid list ("permute in place" — selected rows are reordered within the slots they already occupy; untouched rows don't move). Writes are a two-phase negative→positive update inside a transaction, with `uuid`-sorted write order so concurrent permutes can't deadlock; a `uuid` tiebreaker keeps same-second `inserted_at` ties deterministic. Strategy is validated against a compile-time whitelist (no `String.to_existing_atom` on request input), and an over-cap or duplicate-position selection is rejected rather than silently mis-writing.
- **Sortable lists** — `list_projects/1` and `list_tasks/1` accept `:sort_by` + `:sort_dir` (projects: position / name / inserted_at / updated_at; tasks: position / title / inserted_at / estimated_duration), wired to a sort selector and clickable column headers. Manual (`:position`) mode keeps drag-and-drop; other sorts are a non-destructive *view* and hide the drag handle.
- **Opt-in load-more pagination** — `list_projects/1` / `list_tasks/1` gain a `:limit` opt; projects and tasks LVs default to load-more (50/batch) with a "Showing X of Y" footer, opt out via `live_render(... session: %{"pagination" => "off"})`.
- **Groups tab card layout** — each group renders as a card titled by its root task, with a prerequisite-count subtitle and a `root` badge, replacing the prior undifferentiated wall of lists.

### Changed

- **Minimum `phoenix_kit` is now `~> 1.7.121`** — it ships the core list-UI components these views render (`<.bulk_select_scope>`/toolbar/cells, `<.sortable_tbody>`/`<.sortable_row>`, `<.drag_handle_cell>`, `<.reorder_modal>`, `<.load_more>`). The projects-local `sortable_table` / `reorder_modal` / bulk-select copies are removed in favour of core.
- **`count_projects/0` is now `count_projects/1`** and takes the same filter opts as `list_projects/1`; the default excludes templates **and** archived projects (the old zero-arity counted both, over-counting against `list_projects`'s default). Affects the overview dashboard's project count.
- The projects list no longer offers the "Show" archived filter — it always lists active (non-archived) projects.

### Fixed

- `Web.Components.SmartLink`'s `:class` attr was declared `:string` but is passed a class list by the Groups tab; widened to `:any` (matches Phoenix core's `link/1`) so `mix compile --warnings-as-errors` stays clean.

## 0.5.1 - 2026-05-22

Follow-up review pass on the 0.5.0 AI-translation work — test coverage for the worker's retry classification plus minor internal cleanups. No behavior changes.

### Tests

- **5xx retry classification** — `TranslateResourceWorker.retryable?/1` (the transient-vs-deterministic decision behind retry-vs-discard) now has direct unit coverage pinning the provider-5xx allow-list (`500/502/503/504/522/524/529`), the deliberate `501`/`505` exclusion, 4xx, and non-HTTP discard cases. New `translate_resource_worker_retryable_test.exs` runs as a pure-function (no-DB) test, since in CI the AI plugin isn't loaded and the worker's job path can only surface `:ai_not_installed`.

### Changed

- `TranslateResourceWorker.retryable?/1` is now `@doc false` public (a unit-test seam, same as the existing `translate_now/1`); not part of the supported API.
- Internal cleanup: dropped a redundant identity `case` in `persist_translation_atomic/4` and corrected a stale code comment in `ProjectFormLive`'s save guard.

## 0.5.0 - 2026-05-21

AI-driven translation for projects, templates, and tasks — an Oban-backed worker plus an in-form translate UI — alongside a batch of field-report fixes (embedded-mount crash, partial-progress rollup, translatable templates, popup width).

### Added

- **AI translation** — `PhoenixKitProjects.Translations` public API (`enqueue/1`, `enqueue_all_missing/2`, AI endpoint/prompt resolution, and default-prompt provisioning) backed by `PhoenixKitProjects.Workers.TranslateResourceWorker`, an Oban worker that translates `Project` / `Template` / `Task` / `Assignment` translatable fields via the shared translation helper. Deterministic failures discard instead of retrying (no token burn), and failure reasons are sanitized before logging / activity-metadata writes.
- **`<.ai_translate_bar>` + AI Translation modal** on the project / template / task form LVs — a compact trigger above the multilang tabs with endpoint/prompt selectors and a scope picker (missing-only / all-overwrite / current tab). Hidden when AI is unavailable or on `:new`. Status streams over scoped per-resource PubSub; completion patches **only** the `translations` field of the live changeset, so unsaved edits survive a job finishing mid-edit.
- **Translatable templates** — `TemplateFormLive` gains the multilang plumbing (tabs, language switcher, translatable name + description) already present on projects.
- **Partial-progress rollup** — overall project progress now averages each assignment's `progress_pct` instead of counting only `done`. Project auto-completion stays binary (flips to `:completed` only when every assignment is `done`).
- **`Projects.get_projects/1`** — batch `%{uuid => Project}` lookup so host list views can avoid a per-row N+1.
- **`session["modal_box_class"]`** — `PopupHostLive` accepts a host-supplied modal-box width (default `w-11/12 max-w-6xl`).

### Changed

- Minimum `phoenix_kit` is now `~> 1.7.117` — it ships the shared translation parser/helper that the translation worker delegates to.
- Popup child frames now fill the modal box — `PopupHostLive` injects a full-width `wrapper_class` unless the host passes its own, fixing form LVs that stacked their standalone `max-w-xl` cap inside the popup.

### Fixed

- **Embedded `ProjectShowLive` comments-drawer crash** — switched bang-form `@phoenix_kit_current_scope` to bracket access, so off-router `live_render` mounts (which skip core's `on_mount`) no longer raise `KeyError` when the drawer opens.
- **AI unique-job window** — `TranslateResourceWorker` now sets `unique: [period: :infinity, …]`. The omitted period defaulted to 60s, which let a translation slower than a minute be enqueued a second time and burn tokens twice.
- **AI overwrite vs. open form** — the "all"/overwrite scope now overwrites translations in the open form too (mirroring the worker's persisted merge) instead of leaving stale values that a save would silently revert; missing/current scopes keep the blank-only edit protection.
- **AI mount cost + flash accuracy** — the five Settings/plugin lookups now run only on the connected mount (`mount/3` fires twice), and an empty-source completion flashes an accurate message instead of "Translated".

### Tests

- New `translations_test.exs` + `translate_resource_worker_test.exs` (argument validation, deterministic-failure discard, broadcast fan-out, merge + source-lang semantics, overwrite-flag propagation), `ai_translate_form_helpers_test.exs` + `ai_translate_bar_test.exs` (missing-language detection, merge policy, scope/visibility), and an `embedding_test.exs` regression that greps `lib/` for any `@phoenix_kit_*` bang-form reference.

## 0.4.0 - 2026-05-19

Adopts phoenix_kit core PR #551 — shared utilities consolidated upstream — plus emit-mode review follow-ups and UX polish.

### Changed

- **Prefixless admin URLs** — `Paths.*` helpers now resolve to `/admin/projects/...` instead of `/en/admin/projects/...` for the default locale, tracking `Routes.admin_path/2` from phoenix_kit core PR #551. Hosts with hardcoded locale-prefixed paths to project routes should re-check them.
- **Migrated to `PhoenixKit.Utils.{Reorder,Values}`** — the projects-local reorder and value-coercion helpers were dropped in favour of the consolidated core utilities.
- **Dropped local `<.empty_state>`** — list views now use the `PhoenixKitWeb.Components.Core` `empty_state/1` component lifted into phoenix_kit core.
- Minimum `phoenix_kit` is now `~> 1.7.114` (ships `Utils.Reorder`, `Utils.Values`, `core/empty_state`, and prefixless `admin_path`).

### Added

- **`<.assignment_status_badge>` component** — shared assignment-status presentation (`color/1`, `badge_class/1`, `label/1`), extracted from `ProjectShowLive` + `OverviewLive`.
- **`session["max_stack_depth"]`** — `PopupHostLive` accepts a host-supplied modal-stack cap (integer `1..20`, default 5; out-of-band values reset to the default with a logged warning).
- **`<.popup_host>` loading feedback** — per-frame daisyUI spinner overlay that auto-fades; `<.smart_link>` buttons get `cursor-pointer` + `phx-click-loading` CSS feedback.

### Fixed

- **`<.smart_link>` / `<.smart_menu_link>` render-time crash vector** — emit-session JSON now encodes via the non-bang `Helpers.encode_emit_session/3`, falling back to an empty session on failure instead of crashing the whole view.
- **`ProjectShowLive` fail-closed mount** now inherits the host locale, so the "Project not found." flash is localized.
- **`emit_telemetry/2`** builds its payload outside the rescue and rescues only around `:telemetry.execute/3`, so a misbehaved host telemetry handler can't crash the embed flow while bugs in this module still surface.
- **`mix precommit`** — credo alias, dialyzer `pattern_match_cov` on the reorder LiveViews, and formatting.

### Removed

- Dead `:embed_close_on` assign / `"close_on"` session key — reserved-but-unused; can be reintroduced when per-frame close-event opt-in is genuinely needed.

### Tests

- New pure-changeset suites — `schemas/project_test.exs` (26 tests: required/length validation, `start_mode` enum, `derived_status/2` cascade, `planned_end_for/2` + `eta_from/3` branches) and `schemas/dependency_test.exs` (required validation, self-reference rejection).

## 0.3.0 - 2026-05-15

Emit-mode navigation + PopupHostLive for embedded LiveViews, locale inheritance fixes, and UI polish.

### Added

- **Emit-mode contract** — embedded LVs can now broadcast UI-intent events (`:opened`, `:closed`, `:saved`, `:deleted`) on a host-supplied PubSub topic instead of calling top-level `push_navigate`. Pass `session["mode"] => "emit"` + `session["pubsub_topic"]` to any embedded LV. `session["redirect_to"]` from PR #6 stays supported in navigate mode (default).
- **`PopupHostLive`** — opinionated daisyUI modal-stack host for embedded LVs. Renders a root view inline, pushes follow-up views into `<dialog>` frames, and handles ESC / backdrop / race-safe pop via `frame_ref`.
- **`PhoenixKitProjects.Web.Helpers` embed utilities** — `assign_embed_state/2`, `attach_open_embed_hook/1`, `navigate_or_open/2`, `close_or_navigate/2`, `navigate_after_save/3`, `notify_deleted_or_navigate/4`, `notify_deleted/3`.
- **`<.smart_link>` + `<.smart_menu_link>` components** — render real `<a>` tags in navigate mode and `<button phx-click="open_embed">` in emit mode, with whitelist validation against `Helpers.embeddable_lvs/0`.
- **`<.popup_host>` component** — function-component wrapper for PopupHostLive session generation.
- **`dev_docs/embedding_emit.md`** — full emit-mode contract reference for host authors.

### Changed

- **Embedded LV locale inheritance** — `session["locale"]` is now threaded through PopupHostLive and restored in every stacked frame so translations stay consistent across modal opens.
- **Full-width default wrappers** — list and show LVs now default to `w-full` instead of `max-w-*` when embedded, giving hosts more layout control.
- **Project show header layout** — title + description are stacked; Edit / Archive actions moved into a kebab menu. Row actions in the assignment timeline converted to kebab menus for cleaner visuals.
- **Dependency upgrades** — `phoenix_live_view`, `phoenix_kit`, `phoenix_kit_staff`, and transitive deps updated to latest compatible versions.

### Fixed

- **Dialyzer warnings** — silenced pre-existing opaque-type warnings on `PopupHostLive` and `Helpers` via targeted `@dialyzer` annotations and `.dialyzer_ignore.exs` entries.
- **Duplicate alias** — removed a duplicate `Helpers` alias left by a rebase in `AssignmentFormLive`.

### Tests

- **Emit-mode regression gate** — `embedding_emit_test.exs` (53 tests) + `popup_host_live_test.exs` (27 tests) covering mount, event round-trips, `frame_ref` stamping, race-safe pops, stack-depth caps, and `next:` chaining.
- **Helper embed tests** — `helpers_embed_test.exs` (15 tests) covering `safe_internal_path?/1`, `assign_embed_state/2`, and emit-vs-navigate branching.

## 0.2.2 - 2026-05-13

Dialyzer clean-up + version sync.

### Fixed

- **`permission_metadata/0` callback type mismatch** — removed `gettext_backend`
  and `gettext_domain` keys that were not part of the `PhoenixKit.Module`
  `permission_meta()` type, which Dialyzer flagged as a `callback_type_mismatch`.
- **Gettext.Backend opaque warnings** — added `@dialyzer {:no_opaque, []}` to
  `PhoenixKitProjects.Gettext` and a `.dialyzer_ignore.exs` entry for the four
  `call_without_opaque` false positives generated by `Gettext.Backend` in
  gettext ≥ 0.26.
- **Version drift** — `def version/0` was returning `"0.2.0"` while `mix.exs`
  already declared `0.2.1`. Aligned both to the declared version.

## 0.2.1 - 2026-05-13

Embed support + ETA refactor + Phase 2 re-validation sweep (PR #6) plus
post-merge follow-up (review under
`dev_docs/pull_requests/2026/6-embed-and-quality/FOLLOWUP.md`).

### Added

- **Embeddable LiveViews** — all 9 LVs in the module can now be nested
  inside a host LiveView via `live_render/3` (issue #5). Each LV
  accepts a `:not_mounted_at_router` mount path, a session-overridable
  `wrapper_class`, and (for form LVs) a session-overridable
  `redirect_to`. Host apps can drop the module's own UI into their own
  workflow instead of re-implementing it against the contexts.
- **Shared embed plumbing in `PhoenixKitProjects.Web.Helpers`** —
  `resolve_live_action/3`, `resolve_action_params/2`, and
  `navigate_after_save/2` provide a single source of truth for the
  router-vs-embed mount path.
- **Open-redirect guard on `navigate_after_save/2`** —
  `session["redirect_to"]` is validated as a relative internal path
  (starts with `/`, not protocol-relative, no `://`) before any
  `push_navigate`. Protects embedders that naively forward an
  unvalidated `params["return_to"]` from a request query string.
- **Remaining + ETA stat** — `ProjectShowLive` now displays
  `Remaining: Xh · ETA: <datetime> at planned pace` in place of the
  previous Planned/Projected date pair. Anchored on `now` and the sum
  of remaining task hours rather than velocity. New `Project.eta_from/3`
  public API mirrors `planned_end_for/2` but accepts an arbitrary
  anchor datetime.
- **`dev_docs/embedding_audit.md`** — per-LV diagnosis of the three
  embed-blocker patterns (router-shaped `mount/3`, `handle_params/3`
  export, hardcoded wrapper class) and the test convention
  (`live_isolated/3` in `test/phoenix_kit_projects/web/embedding_test.exs`)
  that stops them from being re-introduced. 28 new contract tests.

### Changed

- **`handle_params/3` removed from list, show, and form LVs.** Phoenix
  LiveView refuses to mount a LV exporting `handle_params/3` outside a
  router live route, which would block `live_render` embedding. The
  bodies were folded into the tail of `mount/3`. (Reverses the 0.2.0
  refactor that had moved queries the other direction.)
- **`TasksLive` view toggle** moved from URL-driven `?view=list|groups`
  to `phx-click set_view`. The toggle is UI state, not a real route
  arg — making it a URL param required `handle_params/3` (now
  removed for embedability) and meant deep links could collide with
  per-user preference.
- **Empty-content pop-in eliminated on first paint** for Tier 1/2 LVs
  (`OverviewLive`, `ProjectsLive`, `TemplatesLive`, `TasksLive`) by
  dropping the `connected?(socket)` gate around data loading in
  `mount/3`. First HTTP response now contains content rather than a
  skeleton that the WebSocket-connected mount then replaces.
- **`mix precommit` auto-formats before checking** — `format` prepended
  to the alias so unformatted files are rewritten before
  `quality.ci`'s `format --check-formatted` verifies. `quality.ci`
  keeps the check-only variant for CI.

### Fixed

- **Dead `archived` key in PubSub broadcast payload** — `project_payload/1`
  was building `archived: not is_nil(p.archived_at)` but every
  subscriber pattern-matched on `{:projects, event, _payload}` and
  re-fetched via `get_project/1` when archived state mattered.
  Removed.
- **Unreachable `safe_internal_path?/1` catch-all** in
  `Web.Helpers` — the second clause was dead code because the only
  caller already narrows the value to a non-empty binary; Dialyzer
  flagged it as unreachable.
- **PR #4 follow-up** — docstring symmetry on reorder helpers (Phase 1
  triage of `CLAUDE_REVIEW.md`).

## 0.2.0 - 2026-05-11

### Added

- **Multilang content** — project name/description, task title/description, and
  assignment description are now translatable via core's Languages module.
  Forms auto-render `<.multilang_tabs>` when 2+ languages are enabled; primary
  values stay in their columns, overrides live in a `translations JSONB`.
- **Task groups view** — task templates can be grouped by dependency tree in the
  task-library UI, with visual `→ X` badges showing outgoing edges.
- **Drag-and-drop reorder** — projects, templates, and tasks can be reordered
  via sortable tables with `phx-reorder` events. Dedup logic guarantees
  last-write-wins on duplicate UUIDs.
- **Closure-pull cascade** — adding a task to a project can optionally pull in
  its entire upstream dependency closure with automatic `Dependency` wiring and
  execution-order position assignment.
- **Slide-in comments drawer** — `ProjectShowLive` now supports a per-resource
  comments side-panel with live count badges.
- **Running dashboard prioritization** — the Overview tab now surfaces late and
  near-done projects first, with tier pills (`:late`, `:near_done`, `:on_track`).
- **Derived status + soft-hide archive** — replaced the string `status` column
  with `archived_at` timestamp. `Project.derived_status/2` returns `:running`,
  `:completed`, `:overdue`, `:scheduled`, `:setup`, `:archived`, or `:template`.
  `Projects.archive_project/1` / `unarchive_project/1` are the public API.
- **Reusable UI components** — extracted `<.derived_status_badge>`,
  `<.empty_state>`, `<.page_header>`, `<.running_card>`, `<.sortable_table>`,
  `<.stat_tile>`, `<.tabs_strip>`, and `<.tier_pill>` from the large LiveViews
  into individual `PhoenixKitProjects.Web.Components.*` modules.
- **`handle_params/3` refactor** — all list, show, and form LiveViews moved their
  initial DB queries from `mount/3` to `handle_params/3` so HTTP render and
  WebSocket connect share a single query path.
- **Translations JSONB validation** — schema changesets now validate the shape
  of incoming `translations` maps to prevent malformed JSONB inserts.

### Changed

- `build_group_tree/4` and `build_closure_tree/3` switched from `cond do` with
  a single non-`true` clause to `if/else` (credo compliance).
- `wire_closure_dependencies/3` nesting reduced by extracting
  `wire_child_dependency/4` and `wire_assignment_dependency/2`.
- `is_template_attr?/1` renamed to `template_attr?/1` per Elixir naming
  conventions.

### Fixed

- **Diamond-dependency skip in closure pull** — a task reachable via both an
  excluded and a non-excluded parent is now correctly emitted once when the
  non-excluded branch reaches it.
- **O(n²) topo append eliminated** — `topological_insertion_order/2` now builds
  the list in reverse and flips once at the end.
- **Duration editor prefill** — the inline duration editor in `ProjectShowLive`
  now falls back to the task template's default values when the assignment has
  no explicit duration.
- **Inline duration editor UX** — improved hover contrast, control sizing, and
  input prefill behavior.
- **Precommit hygiene** — resolved all credo strict issues and suppressed a
  Dialyzer false-positive on recursive `MapSet` opacity.

## 0.1.1 - 2026-04-30

Quality sweep + re-validation pass (PR #2) plus post-merge follow-up
fixes (PR #2 review).

### Added

- `Activity.log_failed/2` helper that tags `metadata.db_pending = true`
  so audit-feed readers can distinguish attempted-but-failed mutations
  from completed ones during a DB outage.
- `@spec` declarations across the public `Projects` context API
  (~32 functions) plus shared `@type uuid` and `@type error_atom`.
- `error_summary/2` translates Ecto validator messages via
  `Gettext.dgettext`/`dngettext` against the `errors` domain, and
  humanizes field names in the cross-field flash summary.
- Test infrastructure: full LiveView smoke-test stack
  (`PhoenixKitProjects.LiveCase`, `Test.Endpoint`, `Test.Router`,
  `assign_scope` hook, `assert_activity_logged/2`), self-contained
  setup migration under `test/support/postgres/migrations/`, and
  `test.setup` / `test.reset` mix aliases.

### Changed

- `Activity.log/2` rescue widened to the canonical post-Apr shape
  (`Postgrex.Error -> :ok`, `DBConnection.OwnershipError -> :ok`,
  `e -> Logger.warning`, `catch :exit, _ -> :ok`).
- `enabled?/0` gained `catch :exit, _ -> false` for sandbox-shutdown
  resilience.
- `recompute_project_completion/1` now wraps the read + check + update
  in a transaction so two concurrent assignment status changes can't
  double-mark a project completed.
- `add_dependency/2` runs the cycle check + insert in a `:serializable`
  transaction; concurrent edge inserts that would close a cycle now
  fail with a friendly retry-hint changeset error.
- `create_project_from_template/2` opens its outer transaction at
  `:serializable` so the cycle-race protection inside `add_dependency/2`
  actually applies on the template-cloning path (Postgres ignores
  isolation level on nested transactions).
- All 5 admin LiveViews emit `Logger.debug` on `handle_info` catch-alls
  (was silent).
- `phx-disable-with` on every destructive `phx-click` site
  (`project_show_live` × 9, `assignment_form_live` × 3, `task_form_live` × 2,
  delete buttons in `projects_live` / `tasks_live` / `templates_live`).
- `Project.changeset/2` `name_index_for/2` picks the partial-index
  constraint name based on `is_template`, so a template and a project
  can share a name freely. Coercion accepts the full set of truthy
  forms (`true`, `"true"`, `"1"`, `1`, `"on"`).
- Cross-module schema typespecs relaxed to `struct() | nil` until
  `phoenix_kit_staff` 0.1.1 ships `@type t` declarations
  (tracking: `BeamLabEU/phoenix_kit_staff#3`).

### Fixed

- `add_dependency/2` was TOCTOU under concurrent inserts (PR #1
  review #2).
- `assignment_status_counts/0` was filtering on `is_template == false`
  but not `status == "active"`, inflating the dashboard's todo /
  in_progress / done totals with archived projects' assignments
  (PR #1 review #4).
- Template + project name unique-constraint collision via core's
  V105 partial-index split (PR #1 review #5).
- `apply_template_dependencies/1` rollback no longer silently
  swallowed — surfaces a `:warning` flash + Logger.warning
  (PR #1 review #6).
- `do_update_progress/3`, `save_duration`, and `remove_dependency`
  in `ProjectShowLive` now route their error branches through
  `Activity.log_failed/2`, closing the `db_pending: true` invariant
  gap surfaced by the PR #2 review.
- `test_helper.exs` no longer hard-fails when `psql` is missing —
  the reachability probe falls through to the connect-attempt path,
  matching the AGENTS.md "never hard-fail on a missing DB" contract.

### Coverage / quality

- Test count: 56 → 355 (+299), 0 flakes across 10/10 stable runs.
- Line coverage: 37.02% → 91.80%.
- Dialyzer: 6 pre-existing unknown-type warnings → 0 errors.
- Credo `--strict`: 0 issues.

## 0.1.0 - 2026-04-20

- Initial release: project + task management with polymorphic assignees
  (team / department / person), per-project and template-level dependencies
  with cycle detection, atomic template cloning, weekday-aware schedule math,
  PubSub broadcasts, and activity logging.
