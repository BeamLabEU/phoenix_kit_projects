defmodule PhoenixKitProjects.Web.ProjectShowEventTablesTest do
  @moduledoc """
  Every event the project page takes has been looked at for who may send it.

  The page's interceptor lets an event it does not know through with no check
  (`handle_event/3`: not in `@gated_events` — no flag asked; not in
  `@event_actions` — no role asked), so an event added and forgotten is an
  open write. The names are read from the page's source — each
  `handle_event` clause and each `gated_handle_event` clause, a literal name
  or a guard `event in ~w(…)` — and each must stand in one of three places:

    * `@event_actions` — the interceptor asks the project's role;
    * `@self_authorized_events` — the handler asks, with the fresh project;
    * the list below — an event that writes nothing and reveals nothing the
      page does not already show, said why.

  A name that is in none of them fails here.

  **What this does not cover:** only `project_show_live.ex`. Events that reach
  the page by another way are not read from it and are listed by hand in
  `@outside_this_file`: the four `pk_*` clauses `use PhoenixKit.Mentions.Live`
  injects (core's macro), and `open_embed`, taken by a hook the page attaches
  (`Web.Helpers.attach_open_embed_hook/1`) before any clause. Their rights are
  not judged here. The list is checked against the sources of those two
  (`Mentions.Live`, whose source must be on disk, and the helper), so a new
  clause there fails this test until it is looked at.
  """

  use ExUnit.Case, async: true

  alias PhoenixKitProjects.Web.ProjectShowLive

  @source Path.expand("../../../lib/phoenix_kit_projects/web/project_show_live.ex", __DIR__)

  # The events the page takes that need no right: they change what the page
  # draws for this viewer only (a tab, a lens, a dialog's own state), or are
  # the first half of an act whose write is asked separately.
  @no_rights %{
    # What is drawn, for this viewer only.
    "switch_tab" => "which tab is shown",
    "list_filter_status" => "the list's lens",
    "list_sort" => "the list's lens",
    "all_comments_filter" => "the comments list's lens",
    "side_panel_toggle" => "the viewer's own panel choice",
    "side_panel_view" => "the viewer's own panel choice",
    "side_panel_wide" => "whether the screen is wide",
    # Open or close a dialog: the write the dialog makes is asked on its own.
    "close_health_modal" => "closes a dialog",
    "open_health_modal" => "opens a dialog; `save_health` asks the right",
    "close_log_time" => "closes a dialog",
    "open_log_time" => "opens a dialog; `save_work_entry` asks the right",
    "close_invoices" => "closes a dialog",
    "ask_release_invoice" =>
      "asks first, inside the dialog; `release_invoice_hours` is in the role table",
    "cancel_release_invoice" => "drops the question",
    "close_start_modal" => "closes a dialog",
    "open_start_modal" => "opens a dialog; `confirm_start_project` is in the role table",
    "close_reopen" => "closes a dialog",
    "close_review" => "closes a dialog",
    "open_review" => "opens a queue the page already holds",
    "select_review" => "which submission of that queue is open",
    "next_up_close" => "closes a dialog",
    "undo_done" => "drops the viewer's own Done before it is written (`QuickDone.undo/2`)",
    "next_up_toggle_idle" => "a choice inside the dialog; `next_up_confirm` is in the role table",
    "edit_duration" => "opens the editor; `save_duration` is in the role table",
    "cancel_edit_duration" => "closes the editor",
    "move_project_change" =>
      "re-draws the Move dialog's own form; the move is `move_project_submit`, which asks the right",
    "move_project_close" => "closes the Move dialog",
    "insert_block_close" => "closes a dialog; it holds the templates only once opened",
    # Reveal what the page already shows to the same viewer.
    "toggle_checks" =>
      "opens the conditions of a row the page already draws; ticking is its own event",
    "toggle_subproject" =>
      "opens the tasks of a sub-project: whoever reads the parent reads them (`Authz`, inherited view)",
    # Go through the tables on their way.
    "request_confirm" => "asks first; the event it holds goes through the tables when confirmed",
    "confirm_action_cancel" => "drops the question",
    "confirm_action_ok" =>
      "replays the event asked about through `handle_event/3`, tables and all",
    "outline_tick" => "is `complete` or `reopen`, sent through `handle_event/3`"
  }

  # The other events of the typed list, `outline_*`, are matched by their
  # prefix, not by name: the page hands them to `OutlineList` (its own rights,
  # `OutlineList.rights/1`) before any table. A new event must not take the
  # prefix by accident, which sends it there.
  @prefix_owned "outline_"

  # Events the page answers that its own source does not show, with who
  # takes them. Not judged by this test; named so that they are not forgotten.
  @outside_this_file %{
    "pk_mention_search" => "`use PhoenixKit.Mentions.Live` (core): the @-mention search",
    "pk_request_access" =>
      "`use PhoenixKit.Mentions.Live` (core): opens the access-request dialog",
    "pk_access_request_close" => "`use PhoenixKit.Mentions.Live` (core): closes that dialog",
    "pk_access_request_submit" => "`use PhoenixKit.Mentions.Live` (core): sends the request",
    "open_embed" => "a hook attached by `Web.Helpers.attach_open_embed_hook/1`, before any clause"
  }

  @helpers Path.expand("../../../lib/phoenix_kit_projects/web/helpers.ex", __DIR__)

  defp events, do: events_in(@source, [:handle_event, :gated_handle_event])

  defp events_in(path, functions) do
    {:ok, ast} = path |> File.read!() |> Code.string_to_quoted()

    {_, found} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head | _]} = node, acc when kind in [:def, :defp] ->
          {call, guard} =
            case head do
              {:when, _, [call, guard]} -> {call, guard}
              call -> {call, nil}
            end

          {node, clause_events(call, guard, functions) ++ acc}

        node, acc ->
          {node, acc}
      end)

    found |> Enum.uniq() |> Enum.sort()
  end

  # The event a clause is for: a literal first argument, or the names in an
  # `event in ~w(…)` guard.
  defp clause_events({name, _, [first | _]}, guard, functions) do
    if name in functions do
      literal = if is_binary(first), do: [first], else: []
      literal ++ guard_events(guard)
    else
      []
    end
  end

  defp clause_events(_call, _guard, _functions), do: []

  defp guard_events(nil), do: []

  defp guard_events(guard) do
    {_, acc} =
      Macro.prewalk(guard, [], fn
        {:in, _, [{:event, _, _}, {:sigil_w, _, [{:<<>>, _, [words]}, _]}]} = node, acc ->
          {node, String.split(words) ++ acc}

        {:in, _, [{:event, _, _}, list]} = node, acc when is_list(list) ->
          {node, Enum.filter(list, &is_binary/1) ++ acc}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp covered do
    role = ProjectShowLive.__event_actions__() |> Map.keys() |> MapSet.new()
    own = MapSet.new(ProjectShowLive.__self_authorized_events__())
    none = @no_rights |> Map.keys() |> MapSet.new()
    {role, own, none}
  end

  test "the page's events are read from its source, and there are many" do
    names = events()

    assert length(names) > 50
    assert "tick_check" in names and "insert_block" in names and "move_project_submit" in names
    # A name written only in a guard.
    assert "untick_check" in names
  end

  test "every event of the page is in a table, asks the handler, or needs no right" do
    {role, own, none} = covered()

    forgotten = for name <- events(), not Enum.any?([role, own, none], &(name in &1)), do: name

    assert forgotten == [],
           "events of the project page with no rights looked at: #{inspect(forgotten)} — " <>
             "add them to @event_actions (the interceptor asks the role), to " <>
             "@self_authorized_events (the handler asks) or, if they write and reveal " <>
             "nothing, to the list in this test with the reason"
  end

  test "no event stands in two of the places, and no place names an event the page lacks" do
    {role, own, none} = covered()
    names = MapSet.new(events())

    assert MapSet.intersection(role, own) == MapSet.new()
    assert MapSet.intersection(role, none) == MapSet.new()
    assert MapSet.intersection(own, none) == MapSet.new()

    for {label, set} <- [role: role, self_authorized: own, no_rights: none] do
      assert MapSet.difference(set, names) == MapSet.new(),
             "#{label}: names with no handler on the page #{inspect(MapSet.to_list(MapSet.difference(set, names)))}"
    end
  end

  test "the events that come in by another way are the ones listed, and none is read twice" do
    listed = @outside_this_file |> Map.keys() |> Enum.sort()

    # `open_embed`: the clause of the hook the page attaches.
    embed = events_in(@helpers, [:handle_open_embed])
    assert embed == ["open_embed"]

    # The macro's clauses, from its source: not on disk, this fails rather
    # than compare the list with itself.
    {:module, mod} = Code.ensure_compiled(PhoenixKit.Mentions.Live)
    path = mod.module_info(:compile)[:source] |> List.to_string()
    assert File.exists?(path), "the source of PhoenixKit.Mentions.Live is not at #{path}"
    mentions = events_in(path, [:handle_event])

    assert Enum.sort(mentions ++ embed) == listed

    # The page's own source does not repeat them, nor a table name them.
    {role, own, none} = covered()
    names = MapSet.new(events())

    for name <- listed do
      refute name in names
      refute Enum.any?([role, own, none], &(name in &1))
    end
  end

  test "an event that asks its own right is not in the role table, and is feature-gated" do
    own = ProjectShowLive.__self_authorized_events__()
    role = ProjectShowLive.__event_actions__()

    for event <- ~w(insert_block_open insert_block) do
      assert event in own
      refute Map.has_key?(role, event)
      assert ProjectShowLive.__gated_events__()[event] == :subprojects
      refute String.starts_with?(event, @prefix_owned)
    end

    # A dialog's close is never gated: it changes nothing, and a feature
    # switched off meanwhile must not refuse every Escape.
    refute Map.has_key?(ProjectShowLive.__gated_events__(), "insert_block_close")
  end
end
