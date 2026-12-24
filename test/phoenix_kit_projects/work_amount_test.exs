defmodule PhoenixKitProjects.WorkAmountTest do
  @moduledoc "Hours turn back into days with the measure they were made with."

  use ExUnit.Case, async: false

  alias PhoenixKitProjects.Schemas.{Project, Task}
  alias PhoenixKitProjects.WorkAmount

  defp text(hours, weekends?), do: hours |> WorkAmount.of(weekends?) |> WorkAmount.text(weekends?)

  test "to_days/2 undoes to_hours/3 under both rules" do
    for weekends? <- [true, false], n <- [1, 3, 11] do
      assert n |> Task.to_hours("days", weekends?) |> Task.to_days(weekends?) == n
    end
  end

  test "without weekends: working days, one unit however many" do
    assert text(8, false) == "1 working day"
    assert text(88, false) == "11 working days"
    assert text(360, false) == "45 working days"
    assert text(20, false) == "2.5 working days"
    assert text(7, false) == "7 hours"
    assert text(0.5, false) == "< 1 hour"
  end

  test "with weekends: days, weeks and months as before" do
    assert text(24, true) == "1 day"
    assert text(36, true) == "1.5 days"
    assert text(24 * 14, true) == "2 weeks"
    assert text(24 * 60, true) == "2 months"
    assert text(23, true) == "23 hours"
  end

  test "amounts of two measures add up in days" do
    sum = WorkAmount.add(WorkAmount.of(24, false), WorkAmount.of(48, true))
    assert sum == %{hours: 72, days: 5.0}
    assert WorkAmount.text(sum, false) == "5 working days"
  end

  test "a share that comes to a day reads as a day" do
    share = 48 |> WorkAmount.of(false) |> WorkAmount.scale((100 / 6 - 1.0e-13) / 100)
    assert WorkAmount.text(share, false) == "1 working day"
  end

  test "Russian and Estonian say working days in the right form" do
    said = fn locale, hours ->
      Gettext.with_locale(PhoenixKitProjects.Gettext, locale, fn -> text(hours, false) end)
    end

    assert said.("ru", 8) == "1 рабочий день"
    assert said.("ru", 24) == "3 рабочих дня"
    assert said.("ru", 88) == "11 рабочих дней"
    assert said.("ru", 0.5) == "менее часа"
    assert said.("et", 8) == "1 tööpäev"
    assert said.("et", 88) == "11 tööpäeva"
  end

  test "inside a sentence an amount is lower case in every language" do
    for locale <- ~w(de es et fr it pl ru), delta <- [0.5, 1, 20, 88] do
      Gettext.with_locale(PhoenixKitProjects.Gettext, locale, fn ->
        first = delta |> text(false) |> String.replace(~r/^[^\p{L}]*/u, "") |> String.first()
        # German nouns are written with a capital.
        assert locale == "de" or first == String.downcase(first)
      end)
    end

    Gettext.with_locale(PhoenixKitProjects.Gettext, "ru", fn ->
      assert Gettext.gettext(PhoenixKitProjects.Gettext, "%{delta} behind",
               delta: text(0.5, false)
             ) ==
               "отставание на менее часа"
    end)
  end

  describe "the calendar walk of a project" do
    @weekdays %Project{counts_weekends: false}
    @all_days %Project{counts_weekends: true}
    # A Thursday.
    @from ~U[2026-03-05 09:00:00Z]

    test "work_hours_between/3 undoes eta_from/3" do
      for project <- [@weekdays, @all_days], hours <- [1, 8, 24, 100] do
        ended = Project.eta_from(project, @from, hours)
        assert_in_delta Project.work_hours_between(project, @from, ended), hours, 0.001
      end
    end

    test "a weekend holds no working time" do
      assert Project.work_hours_between(
               @weekdays,
               ~U[2026-03-07 00:00:00Z],
               ~U[2026-03-08 20:00:00Z]
             ) == 0
    end

    test "nothing between a moment and an earlier one" do
      assert Project.work_hours_between(@weekdays, @from, DateTime.add(@from, -3600)) == 0
    end
  end
end
