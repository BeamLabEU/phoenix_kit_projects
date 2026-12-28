defmodule PhoenixKitProjects.WorkAmount do
  @moduledoc """
  An amount of work, in hours and in days, and how it reads.

  `Schemas.Task.to_hours/3` makes a day 8 hours where weekends do not count
  and 24 where they do, and a step may go by another rule than its project.
  So one total can hold hours of two measures, and no single divisor turns it
  back into days: the days are counted where each step's own measure is known
  (`of/2`) and added up beside the hours.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  alias PhoenixKitProjects.L10n
  alias PhoenixKitProjects.Schemas.Task

  @type t :: %{hours: number(), days: number()}

  @doc "`hours` made by the rule `counts_weekends` (`Task.to_hours/3`), as an amount."
  @spec of(number(), boolean()) :: t()
  def of(hours, counts_weekends),
    do: %{hours: hours, days: hours |> Task.to_days(counts_weekends) |> tidy()}

  @spec zero() :: t()
  def zero, do: %{hours: 0, days: 0}

  @spec add(t(), t()) :: t()
  def add(a, b), do: %{hours: a.hours + b.hours, days: tidy(a.days + b.days)}

  @doc "`a` without `b`, never below nothing."
  @spec less(t(), t()) :: t()
  def less(a, b), do: %{hours: max(a.hours - b.hours, 0), days: tidy(max(a.days - b.days, 0))}

  @spec scale(t(), number()) :: t()
  def scale(a, factor), do: %{hours: a.hours * factor, days: tidy(a.days * factor)}

  # A share of a total, or 2.3 days less 1.3, comes out as 0.9999999999999998 of a day, which is a day.
  defp tidy(days), do: Float.round(days * 1.0, 6)

  @doc """
  The amount in words. Under a day: hours. Where weekends do not count: working
  days, however many, so that it compares with the plan. Where they do: days,
  weeks or months.
  """
  # One whole phrase, plural-correct ("2 дня", "5 дней"): a number glued to a
  # bare "hours" read "5 часы" in Russian. A fractional amount ("1.5") takes
  # its own msgid — ru/pl/et put it in a different form than any whole count.
  @spec text(t(), boolean()) :: String.t()
  def text(%{hours: hours, days: days}, _counts_weekends) when days < 1 do
    if hours < 1,
      do: gettext("< 1 hour"),
      else: ngettext("%{count} hour", "%{count} hours", round(hours))
  end

  def text(%{days: days}, false), do: units(days, :working_days)
  def text(%{days: days}, true) when days < 7, do: units(days, :days)
  def text(%{days: days}, true) when days < 30, do: units(days / 7, :weeks)
  def text(%{days: days}, true), do: units(days / 30, :months)

  @doc "`value` of a unit, to one decimal."
  @spec units(number(), :working_days | :days | :weeks | :months) :: String.t()
  def units(value, unit) do
    rounded = Float.round(value * 1.0, 1)

    if rounded == trunc(rounded),
      do: whole(trunc(rounded), unit),
      else: fractional(L10n.format_decimal(rounded), unit)
  end

  defp whole(n, :working_days),
    do: ngettext("%{count} working day", "%{count} working days", n)

  defp whole(n, :days), do: ngettext("%{count} day", "%{count} days", n)
  defp whole(n, :weeks), do: ngettext("%{count} week", "%{count} weeks", n)
  defp whole(n, :months), do: ngettext("%{count} month", "%{count} months", n)

  # "4,6 kuud", not "4.6 kuud": the page's decimal separator.
  defp fractional(v, :working_days),
    do: pgettext("fractional amount", "%{value} working days", value: v)

  defp fractional(v, :days), do: pgettext("fractional amount", "%{value} days", value: v)
  defp fractional(v, :weeks), do: pgettext("fractional amount", "%{value} weeks", value: v)
  defp fractional(v, :months), do: pgettext("fractional amount", "%{value} months", value: v)
end
