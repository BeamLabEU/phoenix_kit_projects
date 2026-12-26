# PR #74 — Fix embeddable pages not asking the viewer's rights themselves

**Author:** timujinne · **State when reviewed:** open, head `be8a629d`, merged onto `main` (`8174a67`) in a scratch tree
**Reviewer:** Claude (Opus 5.6) · **Date:** 2026-12-26

**Verdict:** good to merge; no findings. This closes a real hole: a member of one project could open the templates
list and the task library through the embed path and reorder or delete there.

## Checked, sound

- Every entry of `Helpers.@embeddable_lvs` either asks at mount or already scoped its reads (`ProjectsLive`).
- `WriteGate.seal/1` stops events, not messages; the project page has its own clause for messages while refused, and
  a refused page renders only `refused_frame/1`, so no assign missing after a refused mount is read.
- `confirm_action_ok` on the templates list goes back through `WriteGate.gate/3`, so a confirmed delete is asked too.
- `while_viewable/3` asks before each reload; `reopen/1` clears the refusal before it re-enters `handle_info/2`, so
  it cannot fall into the refused clause.
- `change_workflow_status` left `@record_param_events`: a task's uuid no longer lends its assignee the project's status.
- `Hours.visible_project_uuids/1` can answer `:all`, which `relevance_condition/1` could not take, but only for
  `admin_all?`, which needs the module key: the overview has already chosen `nil` for that viewer.

## For the release notes

A host that embeds the templates list, the task library or the new-project form must now pass
`current_user_uuid` of somebody holding `projects`. The PR updates `AGENTS.md` and the embedding guide.

## Tests

Full suite 3092 tests, 0 failures; JS 43 passed.
Gate: format, compile with warnings as errors, unused deps, `hex.audit`, `credo --strict`, dialyzer: clean.

Run with `mdex` back at 0.15.4 in `mix.lock`. `main` at `8174a67` had 0.16.0, which brings no Markdown parser, so every
rich-text render raised, with or without this PR; fixed on `main` together with this review. `main` alone: 3054 tests, 0 failures.
