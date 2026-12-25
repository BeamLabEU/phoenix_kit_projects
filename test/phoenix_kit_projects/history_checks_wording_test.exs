defmodule PhoenixKitProjects.HistoryChecksWordingTest do
  @moduledoc """
  What the history says about conditions (chain V32): a tick, an untick,
  an edit of the list (one line per change) and a block inserted from a
  template — in the project's story and in a task's drawer.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias PhoenixKitProjects.Web.Components.HistoryFeed

  defp entry(
         action,
         meta,
         task \\ %{uuid: Ecto.UUID.generate(), label: "Walls", subproject: false}
       ) do
    %{
      id: "a-#{System.unique_integer([:positive])}",
      at: ~U[2026-07-01 10:00:00Z],
      kind: :activity,
      action: action,
      actor: "Marek",
      actor_uuid: nil,
      target: nil,
      target_uuid: nil,
      task: task,
      quote: nil,
      told: [],
      auto: false,
      notice: false,
      meta: meta
    }
  end

  defp feed(e, compact) do
    render_component(&HistoryFeed.history_feed/1,
      id: "f",
      entries: [e],
      project: %{key: "K", uuid: Ecto.UUID.generate()},
      compact: compact,
      links: false
    )
  end

  test "a tick and an untick name the condition and the task" do
    meta = %{"title" => "Keys handed over", "phase" => "start"}

    html = feed(entry("projects.check_ticked", meta), false)
    assert html =~ "ticked “Keys handed over” on"
    assert html =~ "Walls"
    assert html =~ "hero-check-circle"

    assert feed(entry("projects.check_unticked", meta), false) =~ "unticked “Keys handed over” on"
    assert feed(entry("projects.check_unticked", meta), false) =~ "hero-minus-circle"
  end

  test "the drawer, where the task is implied, ends no sentence waiting for its name" do
    meta = %{"title" => "Keys handed over"}

    assert feed(entry("projects.check_ticked", meta), true) =~ "ticked “Keys handed over”"
    refute feed(entry("projects.check_ticked", meta), true) =~ "Walls"
    assert feed(entry("projects.check_unticked", meta), true) =~ "unticked “Keys handed over”"
    assert feed(entry("projects.checks_changed", %{}), true) =~ "changed the conditions"
  end

  test "an edit of the list says each change" do
    meta = %{
      "checks" => [
        %{"op" => "added", "phase" => "finish", "title" => "Paid"},
        %{"op" => "removed", "phase" => "start", "title" => "Keys"},
        %{"op" => "renamed", "phase" => "start", "from" => "Meas", "title" => "Measured"},
        %{"op" => "moved", "from" => "start", "phase" => "finish", "title" => "Signed"},
        %{"op" => "reordered"}
      ]
    }

    html = feed(entry("projects.checks_changed", meta), false)
    assert html =~ "changed the conditions of"
    assert html =~ "hero-list-bullet"
    assert html =~ "added: Paid (before closing)"
    assert html =~ "removed: Keys (before start)"
    assert html =~ "renamed: Meas → Measured"
    assert html =~ "moved: Signed (before start → before closing)"
    assert html =~ "changed the order"
  end

  test "a block inserted from a template" do
    assert feed(entry("projects.block_inserted", %{}, nil), false) =~
             "inserted a block from a template"

    assert feed(entry("projects.block_inserted", %{}), false) =~
             "inserted a block from a template:"

    assert feed(entry("projects.block_inserted", %{}), false) =~ "hero-rectangle-stack"
  end

  test "the system's tick, the system taking one back, and a person overriding it say who did it" do
    meta = %{"title" => "Paid at least 50 %", "via" => "system"}

    html = feed(entry("projects.check_ticked", meta), false)
    assert html =~ "The system ticked “Paid at least 50 %” on"
    assert html =~ "Walls"
    # No "Someone" in front of a sentence that names the system.
    refute html =~ "Someone"

    html = feed(entry("projects.check_unticked", meta), false)
    assert html =~ "The system took back the tick of “Paid at least 50 %” on"

    assert feed(entry("projects.check_ticked", meta), true) =~
             "The system ticked “Paid at least 50 %”"

    override = %{"title" => "Paid at least 50 %", "via" => "manual_override"}
    html = feed(entry("projects.check_unticked", override), false)
    assert html =~ "Marek"
    assert html =~ "took back the system&#39;s tick of “Paid at least 50 %” on"

    assert feed(entry("projects.check_unticked", override), true) =~
             "took back the system&#39;s tick of “Paid at least 50 %”"
  end

  test "a change of who ticks a condition says from what to what" do
    meta = %{
      "checks" => [
        %{
          "op" => "mode_set",
          "title" => "Paid",
          "from_mode" => "manual",
          "to_mode" => "system",
          "check_key" => "host.paid",
          "params" => %{"percent" => 50}
        },
        %{
          "op" => "mode_set",
          "title" => "Keys",
          "from_mode" => "system_or_manual",
          "to_mode" => "manual"
        }
      ]
    }

    html = feed(entry("projects.checks_changed", meta), false)
    assert html =~ "changed who ticks: Paid (a person → the system)"
    assert html =~ "changed who ticks: Keys (the system, else a person → a person)"
  end
end
