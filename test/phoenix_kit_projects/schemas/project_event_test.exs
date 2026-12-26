defmodule PhoenixKitProjects.Schemas.ProjectEventTest do
  @moduledoc "When an event is over: `over_at/1` and, for a viewer, `over_on?/3`."

  use ExUnit.Case, async: true

  alias PhoenixKitProjects.Schemas.ProjectEvent

  describe "over_at/1" do
    test "a timed event: its end" do
      e = %ProjectEvent{
        all_day: false,
        starts_at: ~U[2026-12-25 10:00:00Z],
        ends_at: ~U[2026-12-25 11:30:00Z]
      }

      assert ProjectEvent.over_at(e) == ~U[2026-12-25 11:30:00Z]
    end

    test "a timed event with no end runs an hour" do
      e = %ProjectEvent{all_day: false, starts_at: ~U[2026-12-25 10:00:00Z]}
      assert ProjectEvent.over_at(e) == ~U[2026-12-25 11:00:00Z]
    end

    test "an all-day event: the midnight after its last day" do
      one = %ProjectEvent{all_day: true, starts_at: ~U[2026-12-25 00:00:00Z]}
      assert ProjectEvent.over_at(one) == ~U[2026-12-26 00:00:00Z]

      three = %{one | ends_at: ~U[2026-12-27 00:00:00Z]}
      assert ProjectEvent.over_at(three) == ~U[2026-12-28 00:00:00Z]
    end
  end

  describe "over_on?/3" do
    test "an all-day event is over once its last day is behind the viewer's date" do
      e = %ProjectEvent{all_day: true, starts_at: ~U[2026-12-25 00:00:00Z]}

      # New York, 19:30 on the 25th: UTC is already on the 26th, the day is not over.
      refute ProjectEvent.over_on?(e, ~U[2026-12-26 00:30:00Z], ~D[2026-12-25])
      # Tallinn, 00:30 on the 26th: UTC is still on the 25th, the day is over.
      assert ProjectEvent.over_on?(e, ~U[2026-12-25 22:30:00Z], ~D[2026-12-26])

      three = %{e | ends_at: ~U[2026-12-27 00:00:00Z]}
      refute ProjectEvent.over_on?(three, ~U[2026-12-27 12:00:00Z], ~D[2026-12-27])
      assert ProjectEvent.over_on?(three, ~U[2026-12-28 12:00:00Z], ~D[2026-12-28])
    end

    test "a timed event is over at its end, whatever the viewer's date" do
      e = %ProjectEvent{
        all_day: false,
        starts_at: ~U[2026-12-25 10:00:00Z],
        ends_at: ~U[2026-12-25 11:30:00Z]
      }

      refute ProjectEvent.over_on?(e, ~U[2026-12-25 11:29:59Z], ~D[2026-12-26])
      assert ProjectEvent.over_on?(e, ~U[2026-12-25 11:30:00Z], ~D[2026-12-24])
    end
  end
end
