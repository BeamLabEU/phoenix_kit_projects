defmodule PhoenixKitProjects.Integration.TurnPassingFlagTest do
  @moduledoc """
  `assignee_access` (see the tree, work own tasks) and `turn_passing` (the
  next step opens by itself): two flags, each without the other.
  """

  use PhoenixKitProjects.DataCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Authz, Features, Handoffs, Projects}

  for access? <- [false, true], passing? <- [false, true] do
    test "access #{access?}, passing #{passing?}" do
      combination(unquote(access?), unquote(passing?))
    end
  end

  # A function, so each case's values are not literals to the type checker.
  defp combination(access?, passing?) do
    PhoenixKitProjects.Extensions.Registry.refresh()
    worker = worker!(:person)
    project = fixture_project(%{"start_mode" => "immediate"})
    flag!(project, access?)
    passing!(project, passing?)

    first = task!(project, "First", [worker.key])

    second =
      task!(project, "Second", [worker.key], %{"status" => "waiting"})

    {:ok, _} = Projects.add_dependency(second.uuid, first.uuid)
    {block, link} = subproject!(project, "Block")
    {:ok, _} = Projects.add_dependency(link.uuid, first.uuid)
    step = task!(block, "Step", [worker.key], %{"status" => "waiting"})

    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(first.uuid), nil)

    released = if passing?, do: "todo", else: "waiting"
    assert Projects.get_assignment(second.uuid).status == released
    assert Projects.get_assignment(step.uuid).status == released
    assert Handoffs.passes?(block) == passing?
    assert Authz.assignee_access?(block) == access?

    assert Authz.can?(worker.user.uuid, project, :view) ==
             (access? or Authz.effective_role(project, worker.user.uuid) != nil)
  end

  test "turn passing needs dependencies, and is no part of Full" do
    PhoenixKitProjects.Extensions.Registry.refresh()
    project = fixture_project()
    refute Features.on?(project, "turn_passing")
    project = passing!(project)
    assert Features.on?(project, "turn_passing")

    {:ok, project} = Features.set_flags(project, %{"dependencies" => false})
    refute Features.on?(project, "turn_passing")
    refute Map.has_key?(Features.get_preset("full").flags, "turn_passing")
  end
end
