defmodule PhoenixKitProjects.Integration.ConditionMetNoticeTest do
  @moduledoc """
  A condition the application had answered "no" to is met: the people of the
  step are told, when nothing else holds its next move.
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Checks, Features, History, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentCheck}
  alias PhoenixKitProjects.Test.FakeCheckCatalog

  setup do
    FakeCheckCatalog.use_catalog(%{"host.paid" => :enabled})
    user!("first")
    user = user!("worker")
    person = person!(user)
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    %{project: project, user: user, person: person}
  end

  defp paid(percent \\ 50, phase \\ "start"),
    do: %{
      "phase" => phase,
      "title" => "Paid #{percent}",
      "mode" => "system",
      "check_key" => "host.paid",
      "params" => %{"percent" => percent}
    }

  defp step!(ctx, title, checks, attrs \\ %{}) do
    task!(
      ctx.project,
      title,
      [{"person", ctx.person.uuid}],
      attrs,
      checks: checks,
      system_rights?: true
    )
  end

  # The application's answer to each condition of the task.
  defp answer(a, outcome) do
    a.uuid
    |> Checks.list()
    # The application is asked about its own conditions only.
    |> Enum.filter(&(&1.mode == "system"))
    |> Enum.map(&answer_for(a, &1, outcome))
    |> Checks.apply_system()
  end

  defp answer_for(a, check, outcome) do
    %{
      check_uuid: check.uuid,
      assignment_uuid: a.uuid,
      project_uuid: a.project_uuid,
      asked_at: DateTime.utc_now(),
      snapshot: Map.take(check, [:mode, :check_key, :params, :phase]),
      outcome: outcome
    }
  end

  defp no, do: {:ok, false, "not_paid"}
  defp yes, do: {:ok, true}

  defp told(ctx) do
    Repo.all(
      from(e in PhoenixKit.Activity.Entry,
        where: e.action == "projects.assignment_ready" and e.target_uuid == ^ctx.user.uuid,
        select: e.metadata["notification_text"]
      )
    )
    |> Enum.filter(&(&1 =~ "is met"))
  end

  test "after a no, the step's people hear it once", ctx do
    a = step!(ctx, "Buy boards", [paid()])
    answer(a, no())
    assert told(ctx) == []

    answer(a, yes())
    assert [line] = told(ctx)
    assert line =~ "“Buy boards”: “Paid at least 50 %” is met"

    answer(a, yes())
    assert [_] = told(ctx)
  end

  test "a question that failed does not lose the notice", ctx do
    a = step!(ctx, "Buy boards", [paid()])
    answer(a, no())
    answer(a, :no_answer)
    answer(a, yes())

    assert [_] = told(ctx)
  end

  # Put in progress as if the condition had been met when it was started.
  defp started!(a) do
    from(x in Assignment, where: x.uuid == ^a.uuid)
    |> Repo.update_all(set: [status: "in_progress"])

    Projects.get_assignment(a.uuid)
  end

  describe "a step in progress" do
    test "is not told of a condition of starting", ctx do
      a = started!(step!(ctx, "Buy boards", [paid()]))
      answer(a, no())
      answer(a, yes())

      assert told(ctx) == []
    end

    test "hears of the condition of closing alone", ctx do
      a = started!(step!(ctx, "Buy boards", [paid(10), paid(20, "finish")]))

      answer(a, no())
      answer(a, yes())

      assert [line] = told(ctx)
      assert line =~ "Paid at least 20 %"
      refute line =~ "Paid at least 10 %"
    end
  end

  test "a step to start hears of both phases", ctx do
    a = step!(ctx, "Buy boards", [paid(10), paid(20, "finish")])
    answer(a, no())
    answer(a, yes())

    assert [line] = told(ctx)
    assert line =~ "Paid at least 10 %, Paid at least 20 %"
  end

  describe "a project that is not under way" do
    defp told_in(ctx, project) do
      a = step!(%{ctx | project: project}, "Buy boards", [paid()])
      answer(a, no())
      answer(a, yes())
      assert Enum.all?(Checks.list(a.uuid), & &1.checked_by_system)
      told(ctx)
    end

    # The system leaves it alone, so there is nothing to tell either.
    test "archived", ctx do
      {:ok, project} = Projects.archive_project(ctx.project)
      a = step!(%{ctx | project: project}, "Buy boards", [paid()])
      answer(a, no())
      answer(a, yes())

      assert [%{checked_at: nil, system_hint: nil}] = Checks.list(a.uuid)
      assert told(ctx) == []
    end

    test "not started", ctx do
      assert told_in(ctx, fixture_project(%{"start_mode" => "immediate"})) == []
    end

    test "a block under an archived project", ctx do
      {block, _} = subproject!(ctx.project, "Closed")
      {:ok, _} = Projects.archive_project(ctx.project)
      assert told_in(ctx, block) == []
    end

    test "a block of a project not started", ctx do
      {block, _} = subproject!(fixture_project(%{"start_mode" => "immediate"}), "Later")
      assert told_in(ctx, block) == []
    end

    test "but a block of a started one is", ctx do
      {block, _} = subproject!(ctx.project, "Now")
      assert [_] = told_in(ctx, block)
    end

    test "and so is a project with no start to wait for", ctx do
      {:ok, project} =
        Features.set_flags(fixture_project(%{"start_mode" => "immediate"}), %{
          "lifecycle" => false
        })

      assert [_] = told_in(ctx, project)
    end
  end

  test "several conditions met by one answer are one notice", ctx do
    a = step!(ctx, "Buy boards", [paid(10), paid(20)])
    answer(a, no())
    answer(a, yes())

    assert [line] = told(ctx)
    assert line =~ "Paid at least 10 %, Paid at least 20 %"
  end

  test "nothing when the application had not said no", ctx do
    never = step!(ctx, "never asked", [paid()])
    answer(never, yes())

    assert told(ctx) == []
  end

  test "nothing while another condition holds the next move", ctx do
    a = step!(ctx, "Buy boards", [paid(), %{"phase" => "start", "title" => "Measured"}])
    answer(a, no())
    answer(a, yes())

    assert told(ctx) == []
  end

  test "a condition of closing does not hold the start", ctx do
    a = step!(ctx, "Buy boards", [paid(), %{"phase" => "finish", "title" => "Signed"}])
    answer(a, no())
    answer(a, yes())

    assert [_] = told(ctx)
  end

  test "nothing for a waiting step", ctx do
    a = step!(ctx, "Buy boards", [paid()], %{"status" => "waiting"})
    answer(a, no())
    answer(a, yes())

    assert told(ctx) == []
  end

  test "nothing while an open step stands before it", ctx do
    {:ok, project} = Features.set_flags(ctx.project, %{"strict_order" => true})
    ctx = %{ctx | project: project}
    first = task!(project, "first")
    a = step!(ctx, "Buy boards", [paid()])
    {:ok, _} = Projects.add_dependency(a.uuid, first.uuid)

    answer(a, no())
    answer(a, yes())

    assert told(ctx) == []
  end

  test "the history holds it as a line about a met condition", ctx do
    a = step!(ctx, "Buy boards", [paid()])
    answer(a, no())
    answer(a, yes())

    assert Enum.any?(
             History.list(ctx.project).entries,
             &(&1.action == "projects.assignment_ready" and &1.meta["met"] != nil)
           )
  end

  test "the notice does not count as the step having been let go", ctx do
    a = step!(ctx, "Buy boards", [paid()])
    answer(a, no())
    answer(a, yes())

    refute PhoenixKitProjects.Handoffs.moved_before?(a.uuid)
  end

  test "the tick stands when the notice cannot be written", ctx do
    a = step!(ctx, "Buy boards", [paid()])
    answer(a, no())

    Repo.query!(
      "ALTER TABLE phoenix_kit_activities ADD CONSTRAINT no_more CHECK (false) NOT VALID"
    )

    assert {:ok, %{ticks: [_], failed: []}} = answer(a, yes())
    assert [%AssignmentCheck{checked_by_system: true}] = Checks.list(a.uuid)
  end
end
