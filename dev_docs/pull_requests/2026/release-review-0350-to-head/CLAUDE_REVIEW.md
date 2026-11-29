# Release review: 0.35.0 → head (Claude)

Not a PR folder. This reviews everything merged since the last Hex release,
`v0.35.0..b227dda`: PRs #65, #66, #67 (CSP nonce support, which had no
review of its own) and #68, the direct commits around them and the two lock
upgrades (core 3.10.0, comments 0.7.0, entities 0.8.0, gantt 0.5.0 and
others). It is about 70 lib files and 1,100 lines of hook JavaScript.

The diff was read in five slices: the data layer, the API and notices, the
project page, the popup host with the forms and CSP, and the JS. Each slice
went to its own reader, and every finding below was checked against the code
before it was fixed. The fixes recorded in the #65, #66 and #68 reviews were
checked again and hold. The exception is the delete race in finding 5, which
#65's conversion fix narrowed but did not close.

The dependency floors were also compiled for real, which no earlier review
did. A scratch copy was pinned to core 3.7.0, ai 0.28.0, comments 0.5.0,
entities 0.7.0 and gantt 0.4.0, then built with `--warnings-as-errors`.

## Findings

| # | Severity | Where | Finding | Resolution |
|---|---|---|---|---|
| 1 | BUG - HIGH | `web/project_show_live.ex` `unescape_tokens/1` | The floor does not compile. `CommentsComponent.unescape_mention_tokens/1` came in comments 0.7, and the requirement is `~> 0.5`. The call is guarded by `function_exported?`, but it is a direct remote call, so against 0.5 it is an "undefined or private" warning and `--warnings-as-errors` fails. This was the only warning in the floor build. | Called through `apply/3` behind the same guard, as the People doorway does. |
| 2 | BUG - MEDIUM | `web/project_gantt_live.ex`, `web/projects_settings_live.ex`, `mix.exs` | The Timeline's `<style>` tags carry no nonce. Gantt 0.5.0 renders three of them (fade/pin, the tiny-bar container query, the per-bar `:fit` rules) and takes a `style_nonce` attr, but neither call passed it. Under a nonce policy the browser dropped them, against the CSP section's claim. `csp_inline_tags_test.exs` scans only this repo's literal tags, so it cannot see a dependency's. Gantt 0.5.0 also closed a markup-injection hole in the `:fit` rule, which 0.4 still has. | Both calls pass `style_nonce={CSP.nonce(:style)}`. The gantt requirement is raised to `~> 0.5`, since 0.4 lacks the attr and an unknown attr is a compile warning. AGENTS.md and the `mix.exs` comment are updated. |
| 3 | BUG - MEDIUM | `priv/static/assets/phoenix_kit_projects.js` `applyKept` | After a reconnect the restored values were announced with an `input` event on the LAST restored field. In the task edit form that is usually the "Add dependency" `<select phx-change="add_pending_dep">`, and LiveView sends an element's own `phx-change` in place of the form's. The server got `add_pending_dep ""`, never `validate`: it did not hold the restored text, the frame was not dirty (✕ closed without asking), and the next patch reset the fields. | The announcing event goes out from a field the form's `phx-change` answers. A field with its own `phx-change` is neither captured nor replayed (it is an action, not a value). JS test added. |
| 4 | BUG - MEDIUM | `web/project_form_live.ex` + `KeepStack` | The project form, which opens in popup frames, had no `data-pkp-version`. `replayFrame` then applied a kept draft unconditionally, so a draft typed before someone else's save was written over the newer project on the rejoin. This is the gap #65/#66 closed for the task form. | The form carries `data-pkp-version`: a hash of the persisted project fields, nil while new. It also has the kept-edits note, so a changed project offers the edits instead. New msgid, translated in all seven locales. |
| 5 | BUG - MEDIUM | `projects.ex` `delete_task_branch/3` | The delete trusted the caller's struct. Its path, the project lock and the branch read all came from the struct, and the final `repo().delete(a)` goes by primary key. If the row was meanwhile made a sub-project's link, the link was deleted and the new sub-project, holding the converted tasks, was left standalone ("Task deleted"). If the row had moved into another project (its parent converted), the branch was read in the old project and found empty, and the row's subtasks cascaded away unannounced through the `parent_uuid` FK. | The row is re-read `FOR UPDATE` under the lock. Gone means `:not_found`. In another project, or now a sub-project's link, means `:branch_changed`, and nothing is deleted. |
| 6 | BUG - MEDIUM | `notices.ex` `still_visible?/2` | "X removed your task" is written after the delete, so `get_assignment/1` was always nil and the notice was never visible. Core's delivery then dropped every removal push, and email and Telegram went without the quote. | For `projects.assignment_removed` the project comes from the entry's `metadata.project_uuid`, which `notify/3` always writes. Test added. |
| 7 | BUG - MEDIUM | `web/project_show_live.ex` `{:leaf_changed, …}` | In the next-up dialog, someone taken off the list by hand while still `@`-tagged came back on the next keystroke, because `now -- current` ran on every edit. On Confirm they were assigned and notified against the user's choice. | Only a tag new since the last edit adds (`mention_seen` per picker). `mention_keys` keeps only people still listed. Test added. |
| 8 | BUG - MEDIUM | `web/project_show_live.ex` `dialog_adds?/3` | A `next-` row was looked up in the page's own list. When the dialog's rows belong to another project (a sub-project that finished by itself, dialog opened in the parent), tagging silently added nobody, while the picker still offered additions. | The lookup uses the dialog's own rows: the rows it opened with, not a read per keystroke. |
| 9 | BUG - MEDIUM | `phoenix_kit_projects.js` `PkpZone` | The browser zone was sent only from `mounted`. A rejoin runs `reconnected` on a surviving element, and the server process that kept the zone is new. A viewer with no profile zone had every typed time read in the site zone after a dropped connection. | `reconnected` sends it again, as the calendar hook does. |
| 10 | BUG - MEDIUM | `web/assignment_form_live.ex` `terminate/2` | A dropped connection stops the form with `{:shutdown, :closed}`, and `terminate/2` then removed every file stored in the unsaved sitting. The frame comes back through `PkpKeepStack` with the description still pointing at a pasted picture, which was now a dead reference, and the attachment was gone. | `:closed` and `:parent_exited` keep the files. ✕ and Back (`:left`) still remove them. On a closed tab the file stays on the task where it was stored, which beats losing it on a flicker. AGENTS.md is updated. |
| 11 | IMPROVEMENT - MEDIUM | `web/project_show_live.ex` `remove_dependency` | Both endpoints were resolved through refs (`get_assignment/1` takes `KEY-42`), but the raw params went on to `Projects.remove_dependency/2`. A crafted ref raised `Ecto.Query.CastError` and crashed the page. | `dependency_endpoints/3` returns the rows' own uuids, and those are used for the delete and the log. |
| 12 | IMPROVEMENT - MEDIUM | `web/project_show_live.ex` `list_drop` | The drag read the `outline_can` assign, which is only as fresh as the last list load. The typed list's own events were already moved to the live scope for exactly this reason, but the drag was not. | `OutlineList.rights/1` is now public and asked at the drop. |
| 13 | IMPROVEMENT - MEDIUM | `web/project_show_live.ex` `toggle_subproject` | The expanded set and the subscription were keyed on the posted spelling, while the row resolves from a ref or an upper-case uuid too. Two spellings subscribed twice and left one behind on collapse. | Keyed on the row's own uuid. |
| 14 | IMPROVEMENT - MEDIUM | `projects.ex` `delete_task/1` | Deleting a library task discarded each row's result and never settled completion. A project whose only open task went stayed open with every remaining task done. | The projects that lost a row are recomputed once each. |
| 15 | IMPROVEMENT - MEDIUM | `web/components/rich_text.ex` `put_mentions` | Pre-existing. A real mention token written as a link or image address (`[x](#[project:…])`) left its placeholder inside `href`/`src`, and the chip's markup was spliced into the attribute. Every user-controlled part was HEEx-escaped, so nothing executed, but the HTML was broken and attribute-injected. | Chips go back only in text. A placeholder inside a tag becomes the token's escaped label. Test added. |
| 16 | IMPROVEMENT - MEDIUM | `web/api/docs.ex` | The new 409 `branch_changed` on `DELETE /tasks/{id}` was missing from the error table that generates `llms.txt`/`openapi.json`, and from the endpoint's summary. | Added to both. |
| 17 | IMPROVEMENT - MEDIUM | `PopupHostLive` moduledoc, `dev_docs/guides/embedding.md`, AGENTS.md | Nothing told a host to pass its `live_render` session through `nested_session/1` under a nonce policy. Without it the nested process has no nonce after the connect. | Documented in all three. |
| 18 | NITPICK | `web/api/auth.ex`, `api_keys.ex` | The per-request access cache was opened per request but never closed. On a kept-alive connection a later non-API request in the same process read the earlier call's answers. | `ApiKeys.clear_access_cache/0` runs in the request's `before_send`. |
| 19 | NITPICK | `web/api/auth.ex` `refuse_nul/1` | A NUL-byte refusal halted before the usage counter, against "refusals count too". | Counted like a rate-limit refusal. |
| 20 | NITPICK | `web/project_form_live.ex` | `<.zone_note id="project-zone">` (hooked) and `project-scheduled-start` were static ids in an embeddable LV. | Suffixed per frame (`dom_suffix/1`). The routed page keeps the old ids. |
| 21 | NITPICK | `phoenix_kit_projects.js` `KeepStack` | No `destroyed`: the replay's retry chain, up to 50 × 200 ms, ran on after navigation against detached DOM. | The timer is kept and cleared, and a destroyed hook stops replaying. |
| 22 | NITPICK | `test/js/*.cjs` | Their comments said `node --test test/js`, which Node 24 reads as one file. | `node --test test/js/*.cjs`. |

## Left as they are, on record

- **Two ways of judging the "everyone" seat.** The projects list
  (`maybe_scope_to_viewer`) and `ListMetrics.viewable_parents/2` pass a bare
  user uuid to `visible_project_uuids/2`, which rebuilds a default scope.
  The page, Hours and ResourceLinks pass the live scope. They can disagree
  only for a scope whose permissions differ from `Scope.for_user/1`'s, which
  no host path builds today. Threading the scope through `list_projects_for`
  is the fix when one does.
- **`TaskConversion.to_task/2` does not lock the child project.** This is
  pre-existing. A task inserted into the child between the read and the
  archive stays in the archived child. Taking the child's lock after the
  parent's, in the rollup's order, is the fix.
- **A sub-project row delete against a completion inside the child** can
  deadlock: the link row is locked first, then the child, while the other
  side takes them the other way. Postgres aborts one side and nothing is
  corrupted. The shape is older than this range.
- **`record_version/1` hashes every task field**, `position` and `updated_at`
  included. An unrelated reorder while offline therefore turns an automatic
  restore into an offered one. That errs in the safe direction.
- **`ApiKeys.list_reaching/1`** still asks `access_for/2` per key on a
  project's pages. It is not new, and keys per project are few.
