defmodule PhoenixKitProjects.Web.CheckDraftSystemTest do
  @moduledoc """
  The held list's events for a condition the system answers
  (`CheckDraft.handle/3,4`), the text a form shows for one before the save,
  and the rule that tells the screens whether a tick can be pressed.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKitProjects.{CheckCatalog, Checks}
  alias PhoenixKitProjects.Test.FakeCheckProvider
  alias PhoenixKitProjects.Web.CheckDraft

  setup do
    FakeCheckProvider.install(&FakeCheckProvider.yes/1, enable: ["host.paid"])
    :ok
  end

  defp add!(entries, phase \\ "start", key \\ "host.paid") do
    assert {:ok, entries} =
             CheckDraft.handle(
               "check_add_system",
               %{"phase" => phase, "check_key" => key},
               entries
             )

    entries
  end

  describe "check_add_system" do
    test "adds a condition of the check, in the mode that leaves it to the system" do
      assert [e] = add!([])

      assert %{
               phase: "start",
               mode: "system",
               check_key: "host.paid",
               params: %{"percent" => 100},
               title: "Paid at least 100 %",
               uuid: nil
             } = e
    end

    test "a param with no default starts at what its box shows first" do
      assert [e] = add!([], "finish", "host.kind")
      assert e.params == %{"level" => 1}
      assert e.title == "Kind 1"
    end

    test "a blank key or a phase that does not exist adds nothing" do
      assert {:ok, []} =
               CheckDraft.handle(
                 "check_add_system",
                 %{"phase" => "start", "check_key" => " "},
                 []
               )

      assert {:ok, []} =
               CheckDraft.handle(
                 "check_add_system",
                 %{"phase" => "later", "check_key" => "host.paid"},
                 []
               )
    end

    test "stops at the limit of conditions" do
      full = for n <- 1..Checks.limit(), do: %{key: "n#{n}"}

      assert {:error, message} =
               CheckDraft.handle(
                 "check_add_system",
                 %{"phase" => "start", "check_key" => "host.paid"},
                 Enum.map(full, &Map.merge(add!([]) |> hd(), &1))
               )

      assert message == Checks.error_message(:limit)
    end
  end

  # LiveView sends the small forms of a condition again after a dropped
  # connection, as they were.
  describe "an event with what the condition has already" do
    test "leaves the list exactly as it was" do
      {:ok, [e]} =
        CheckDraft.handle(
          "check_add_system",
          %{"phase" => "start", "check_key" => "host.paid"},
          []
        )

      stored = %{e | params: %{"percent" => 50}, title: "Paid at least 50 %"}
      manual = %{stored | key: "m", mode: "manual", check_key: nil, params: %{}, title: "Keys"}
      list = [stored, manual]

      for {event, params} <- [
            {"check_mode", %{"key" => e.key, "mode" => "system"}},
            {"check_mode", %{"key" => "m", "mode" => "manual"}},
            {"check_pick", %{"key" => e.key, "check_key" => "host.paid"}},
            {"check_param", %{"key" => e.key, "param" => "percent", "value" => "50"}},
            {"check_titles", %{"titles" => %{"m" => "Keys"}}}
          ] do
        assert {event, CheckDraft.handle(event, params, list)} == {event, {:ok, list}}
      end
    end
  end

  describe "check_param, check_pick, check_mode" do
    test "a param makes the text again" do
      [e] = add!([])

      assert {:ok, [e]} =
               CheckDraft.handle(
                 "check_param",
                 %{"key" => e.key, "param" => "percent", "value" => "70"},
                 [e]
               )

      assert e.title == "Paid at least 70 %"
    end

    test "a value that is no text changes nothing" do
      [e] = add!([])

      for value <- [%{"a" => "b"}, ["70"], nil] do
        assert {:ok, [^e]} =
                 CheckDraft.handle(
                   "check_param",
                   %{"key" => e.key, "param" => "percent", "value" => value},
                   [e]
                 )
      end
    end

    test "a new check takes its own defaults and text" do
      [e] = add!([])

      assert {:ok, [e]} =
               CheckDraft.handle("check_pick", %{"key" => e.key, "check_key" => "host.kind"}, [e])

      assert {e.check_key, e.title} == {"host.kind", "Kind 1"}
    end

    test "manual and back: manual has no check; the system's mode takes one that is on" do
      [e] = add!([])

      assert {:ok, [m]} =
               CheckDraft.handle("check_mode", %{"key" => e.key, "mode" => "manual"}, [e])

      assert {m.mode, m.check_key, m.params} == {"manual", nil, %{}}
      assert m.title == "Paid at least 100 %"

      assert {:ok, [s]} =
               CheckDraft.handle("check_mode", %{"key" => e.key, "mode" => "system_or_manual"}, [
                 m
               ])

      assert {s.mode, s.check_key} == {"system_or_manual", "host.paid"}
    end

    test "the text typed for a manual condition comes back when it is made manual again" do
      {:ok, [m]} =
        CheckDraft.handle("check_add", %{"phase" => "start", "title" => "Keys in the office"}, [])

      {:ok, [s]} = CheckDraft.handle("check_mode", %{"key" => m.key, "mode" => "system"}, [m])
      assert s.mode == "system"
      refute s.title == "Keys in the office"

      {:ok, [s2]} =
        CheckDraft.handle("check_mode", %{"key" => m.key, "mode" => "system_or_manual"}, [s])

      {:ok, [back]} = CheckDraft.handle("check_mode", %{"key" => m.key, "mode" => "manual"}, [s2])
      assert {back.mode, back.check_key, back.title} == {"manual", nil, "Keys in the office"}
    end

    test "a manual condition ignores a param or a pick" do
      [e] = add!([])
      {:ok, [m]} = CheckDraft.handle("check_mode", %{"key" => e.key, "mode" => "manual"}, [e])

      assert {:ok, [^m]} =
               CheckDraft.handle(
                 "check_param",
                 %{"key" => m.key, "param" => "percent", "value" => "9"},
                 [m]
               )

      assert {:ok, [^m]} =
               CheckDraft.handle("check_pick", %{"key" => m.key, "check_key" => "host.kind"}, [m])
    end
  end

  describe "handle/4 without the right" do
    test "the events that make or change what the system answers are refused outright" do
      [e] = add!([])

      for {event, params} <- [
            {"check_add_system", %{"phase" => "start", "check_key" => "host.paid"}},
            {"check_mode", %{"key" => e.key, "mode" => "manual"}},
            {"check_pick", %{"key" => e.key, "check_key" => "host.kind"}},
            {"check_param", %{"key" => e.key, "param" => "percent", "value" => "1"}}
          ] do
        assert {:error, :system_rights} = CheckDraft.handle(event, params, [e], false)
        assert {:ok, _} = CheckDraft.handle(event, params, [e], true)
      end
    end

    test "a condition the system answers is neither removed nor moved" do
      [e] = add!([])

      for {event, params} <- [
            {"check_remove", %{"key" => e.key}},
            {"check_move", %{"key" => e.key, "to" => "up"}}
          ] do
        assert {:error, :system_rights} = CheckDraft.handle(event, params, [e], false)
        assert {:ok, _} = CheckDraft.handle(event, params, [e], true)
      end
    end

    test "a manual one is" do
      [e] = add!([])
      {:ok, [m]} = CheckDraft.handle("check_mode", %{"key" => e.key, "mode" => "manual"}, [e])
      assert {:ok, []} = CheckDraft.handle("check_remove", %{"key" => m.key}, [m], false)
    end
  end

  describe "pickable/0" do
    test "the checks that are switched on, by name" do
      assert [%{key: "host.paid", name: "Paid at least N %"}] = CheckDraft.pickable()
      {:ok, _} = CheckCatalog.set_enabled("host.kind", true)

      assert ["host.kind", "host.paid"] ==
               CheckDraft.pickable() |> Enum.map(& &1.key) |> Enum.sort()
    end
  end

  describe "Checks.person_may?/2" do
    test "the state a screen already asked for is used, the catalog is not asked again" do
      c = %{mode: "system", check_key: "host.paid", checked_by_system: false}
      # The catalog says «on»; the screen says «off» — the screen's word counts.
      assert CheckCatalog.state("host.paid") == :enabled
      assert Checks.person_may?(:tick, c, :disabled)
      refute Checks.person_may?(:tick, c, :enabled)
    end

    test "a manual condition: always" do
      assert Checks.person_may?(:tick, %{mode: "manual"})
      assert Checks.person_may?(:untick, %{mode: "manual"})
    end

    test "a system condition whose check is on: never; off or gone: as system_or_manual" do
      c = %{mode: "system", check_key: "host.paid", checked_by_system: false}
      refute Checks.person_may?(:tick, c)
      refute Checks.person_may?(:untick, c)

      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      assert Checks.person_may?(:tick, c)
      refute Checks.person_may?(:untick, %{c | checked_by_system: true})
    end

    test "a system_or_manual condition: tick yes; untick only a person's tick" do
      c = %{mode: "system_or_manual", check_key: "host.paid", checked_by_system: true}
      assert Checks.person_may?(:tick, c)
      refute Checks.person_may?(:untick, c)
      assert Checks.person_may?(:untick, %{c | checked_by_system: false})
    end
  end
end
