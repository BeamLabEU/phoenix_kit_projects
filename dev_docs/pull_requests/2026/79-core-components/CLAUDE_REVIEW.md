# PR #79 — Use core components in place of hand-built ones

**Author:** mdon · **State when reviewed:** open, head `3d744960`, against `phoenix_kit` 3.15.0 from Hex
**Reviewer:** Claude (Opus 5.6) · **Date:** 2026-12-31

**Verdict:** good to merge, no bugs found. It was waiting for core 3.15.0, which is out and in `main`'s lock. Merged with
the core floor raised to `>= 3.15.0`.

## IMPROVEMENT - HIGH: the floor still admitted a core without what it calls — fixed after the merge

`Multilang.language_entry/3` is private before 3.15.0 and `<.sort_header_cell>` took only an atom `field`. A host on
3.14.1 would have satisfied the requirement and raised on every localized read. `mix.exs`, `README.md`, `AGENTS.md` and
`core_pin_conformance_test.exs` say 3.15.0 now, and `core_ui_api_conformance_test.exs` names the two components.

## IMPROVEMENT - MEDIUM: two swaps had no test — fixed after the merge

- The extension column's header was tested only by sending `toggle_sort` by hand. The test now clicks the rendered
  header and reads its `aria-sort`, which the hand-built one did not have.
- The faces' title and the initials of a person without an account are asserted in `assignee_chip_test.exs`.

## NITPICK: texts describing the old code — fixed after the merge

`L10n`'s moduledoc and `l10n_test.exs` still said the twelve month labels are `gettext/1` calls listed there.

## On record, not changed

- **Faces are always round.** `user_avatar` follows the site's avatar shape (Settings → Users → Avatars); core's
  `user_avatar_group` draws circles whatever the setting. Where a site chose another shape, the stacks and the Time
  page's faces no longer follow it. That is core's to decide.
- **`language_entry/2` skips an entry that is not a map** and goes on to the next candidate. The changesets refuse such
  a value (`L10n.valid_translations_shape?/1`), so no stored row is read differently.

## Checked, sound

`gravatar` is passed, so pictures show as before (`user_avatar`'s default is on, the group's is not); "+N" is the
caller's count; the primary-language read still happens only when a sibling would be returned; `format_decimal/1`
gives the same text as `plain/1` did, whole numbers included; "and %{count} others" is translated in core for all seven
locales; the old msgid stays in use on My Projects.

## Merge

`mix.lock` conflicted: `main` had moved past the PR's update (core 3.15.0, mdex 0.16.2, bcrypt_elixir 4.0). `main`'s lock
was kept whole. It still carried `comeonin`, which bcrypt_elixir 4 no longer needs, and
`mix precommit` stopped on it; unlocked in the same follow-up.
