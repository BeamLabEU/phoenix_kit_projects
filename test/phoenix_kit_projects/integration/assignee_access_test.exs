defmodule PhoenixKitProjects.Integration.AssigneeAccessTest do
  @moduledoc """
  The `assignee_access` flag at the resolver: someone on a task of a flagged
  project's tree — themselves, or through a team or department named on it —
  may see that tree and work their own tasks, and nothing else.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKitProjects.{AssigneeAccess, Authz, Features, Members, Projects}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitStaff.Schemas.Person

  import PhoenixKitProjects.AssigneeFixtures
  import PhoenixKitProjects.LiveCase, only: [fake_scope: 1]

  @own_actions [:update_status, :log_time, :comment]
  @granted [:view | @own_actions]

  defp scope(user, permissions \\ []),
    do: fake_scope(user_uuid: user.uuid, permissions: permissions, roles: [])

  defp refused_actions, do: Authz.actions() -- @granted

  defp set_assignees!(assignment, keys) do
    {:ok, _} = Projects.update_assignment_form(assignment, %{"assignees" => keys})
  end

  for kind <- [:person, :team, :department] do
    describe "assigned by #{kind}" do
      setup do: tree!(unquote(kind))

      test "sees the flagged project and the block in it", ctx do
        s = scope(ctx.user)
        assert Authz.can?(s, ctx.route, :view)
        assert Authz.can?(s, ctx.block, :view)
        assert Authz.can?(s, ctx.block.uuid, :view)
      end

      test "does not see the parent or a sibling of the flagged project", ctx do
        s = scope(ctx.user)
        refute Authz.can?(s, ctx.top, :view)
        refute Authz.can?(s, ctx.sibling, :view)
      end

      test "works their own task and the subtask with nobody of its own", ctx do
        s = scope(ctx.user)

        for action <- @own_actions, row <- [ctx.mine, ctx.sub_inherits] do
          assert Authz.can?(s, ctx.block, action, row), "#{action} on #{row.uuid}"
        end
      end

      test "is refused on another's task, an unassigned one, and without a task", ctx do
        s = scope(ctx.user)

        for action <- @own_actions do
          refute Authz.can?(s, ctx.block, action, ctx.others), "#{action} others"
          refute Authz.can?(s, ctx.block, action, ctx.nobody), "#{action} nobody"
          refute Authz.can?(s, ctx.route, action, ctx.root_task), "#{action} root task"
          refute Authz.can?(s, ctx.block, action), "#{action} on the project"
        end

        # A task asked about under a project it is not in. (A person named on
        # a task has the older grant, which never looked at the project.)
        unless unquote(kind) == :person do
          for action <- @own_actions do
            refute Authz.can?(s, ctx.sibling, action, ctx.mine), "#{action} via sibling"
          end
        end
      end

      test "a subtask that has its own assignee is not inherited", ctx do
        sub = subtask!(ctx.mine, "Sub other", [{"person", ctx.other.uuid}])

        refute Authz.can?(scope(ctx.user), ctx.block, :update_status, sub)
      end

      test "is refused everything else, and holds no role", ctx do
        s = scope(ctx.user, ["projects"])

        for action <- refused_actions(), project <- [ctx.route, ctx.block] do
          refute Authz.can?(s, project, action), "#{action}"
          refute Authz.can?(s, project, action, ctx.mine), "#{action} on own task"
        end

        assert Authz.effective_role(ctx.route, ctx.user.uuid) == nil
        assert Authz.effective_role(ctx.block, s) == nil

        assert Authz.effective_roles([ctx.route, ctx.block], ctx.user.uuid) ==
                 %{ctx.route.uuid => nil, ctx.block.uuid => nil}
      end

      test "nothing in the public context", ctx do
        s = scope(ctx.user)

        for action <- @granted do
          refute Authz.can?(s, ctx.block, action, ctx.mine, context: :public)
        end

        refute Authz.can?(s, ctx.route, :view, nil, context: :public)
      end

      test "taken off the task, loses access at once", ctx do
        s = scope(ctx.user)
        assert Authz.can?(s, ctx.route, :view)

        set_assignees!(ctx.mine, [{"person", ctx.other.uuid}])

        refute Authz.can?(s, ctx.route, :view)
        # asked with the row as it was read before: the stored one decides
        refute Authz.can?(s, ctx.block, :comment, ctx.mine)
        refute Authz.can?(s, ctx.block, :update_status, Projects.get_assignment(ctx.mine.uuid))
      end

      # They may have to reopen it, and hear when it is on hold.
      test "keeps it when their only task is done, until they are taken off it", ctx do
        for uuid <- [ctx.sub_inherits.uuid, ctx.mine.uuid],
            do: {:ok, _} = uuid |> Projects.get_assignment() |> Projects.complete_assignment(nil)

        done = Projects.get_assignment(ctx.mine.uuid)
        assert done.status == "done"
        s = scope(ctx.user)

        for project <- [ctx.route, ctx.block], do: assert(Authz.can?(s, project, :view))
        for action <- @granted, do: assert(Authz.can?(s, ctx.block, action, done))
        assert [%{uuid: listed}] = AssigneeAccess.projects_for(ctx.user.uuid)
        assert listed == ctx.route.uuid

        set_assignees!(done, [{"person", ctx.other.uuid}])
        refute Authz.can?(s, ctx.route, :view)
      end

      test "an inactive account gets nothing", ctx do
        ctx.user |> Ecto.Changeset.change(is_active: false) |> Repo.update!()
        s = scope(ctx.user)

        refute Authz.can?(s, ctx.route, :view)
        refute Authz.can?(s, ctx.block, :comment, ctx.mine)

        unless unquote(kind) == :person do
          refute Authz.can?(s, ctx.block, :update_status, ctx.mine)
        end
      end

      test "a trashed staff record gets no view", ctx do
        Repo.get!(Person, ctx.person.uuid)
        |> Ecto.Changeset.change(status: "trashed")
        |> Repo.update!()

        refute Authz.can?(scope(ctx.user), ctx.route, :view)
      end

      test "flag off: what it was before — nothing new", ctx do
        flag!(ctx.route, false)
        s = scope(ctx.user)

        refute Authz.can?(s, ctx.route, :view)
        refute Authz.can?(s, ctx.block, :view)
        refute Authz.can?(s, ctx.block, :comment, ctx.mine)
        refute Authz.can?(s, ctx.block, :update_status, ctx.sub_inherits)

        # the one grant there already was: a person named on the task itself
        for action <- [:update_status, :log_time] do
          assert Authz.can?(s, ctx.block, action, ctx.mine) == (unquote(kind) == :person)
        end
      end

      test "a task still waiting for review grants nothing", ctx do
        Repo.update!(Ecto.Changeset.change(ctx.mine, review_status: "pending"))
        s = scope(ctx.user)

        refute Authz.can?(s, ctx.route, :view)
        refute Authz.can?(s, ctx.block, :comment, ctx.mine)
      end

      test "can_each answers as can? does, row by row", ctx do
        s = scope(ctx.user)
        rows = [ctx.mine, ctx.others, ctx.nobody, ctx.sub_inherits]

        for action <- @own_actions ++ [:edit_tasks] do
          expected =
            for row <- rows,
                Authz.can?(s, ctx.block, action, row),
                into: MapSet.new(),
                do: row.uuid

          assert Authz.can_each(s, ctx.block, action, rows) == expected, "#{action}"
        end

        assert Authz.can_each(s, ctx.block, :update_status, rows) ==
                 MapSet.new([ctx.mine.uuid, ctx.sub_inherits.uuid])
      end
    end
  end

  describe "assigning inside a flagged tree adds nobody to the project" do
    for kind <- [:person, :team, :department] do
      test "by #{kind}: no membership, so no role" do
        ctx = tree!(unquote(kind))

        for project <- [ctx.route, ctx.block] do
          assert Members.role_of(project, ctx.user.uuid) == nil
        end

        set_assignees!(ctx.nobody, [ctx.key])
        assert Members.role_of(ctx.block, ctx.user.uuid) == nil
        refute Authz.can?(scope(ctx.user), ctx.block, :edit_tasks)
        # still theirs to work, and they count as able to open the project
        assert Authz.can?(scope(ctx.user), ctx.block, :update_status, ctx.nobody)
        assert [%{status: :ok}] = Members.assignee_reach([{"person", ctx.person.uuid}], ctx.block)
      end
    end

    test "without the flag it adds a member, as before" do
      ctx = tree!(:team, flag: :none)
      assert Members.role_of(ctx.block, ctx.user.uuid) == :member
    end
  end

  describe "where the flag is read" do
    test "from a project above: its whole tree opens" do
      ctx = tree!(:team, flag: :top)
      s = scope(ctx.user)

      assert Authz.can?(s, ctx.top, :view)
      assert Authz.can?(s, ctx.sibling, :view)
      assert Authz.can?(s, ctx.block, :update_status, ctx.mine)
    end

    test "a flagged tree with no task of theirs stays shut" do
      ctx = tree!(:team)
      stranger = worker!(:team)

      refute Authz.can?(scope(stranger.user), ctx.route, :view)
      refute Authz.can?(scope(stranger.user), ctx.block, :update_status, ctx.mine)
    end

    test "a template is never opened" do
      %{user: user, key: key} = worker!(:team)

      template = fixture_template()
      template = flag!(template)
      row = task!(template, "Template task", [key], %{"status" => "waiting"})
      s = scope(user)

      refute Authz.can?(s, template, :view)
      refute Authz.can?(s, template, :comment, row)
      refute Authz.can?(s, template, :update_status, row)
    end

    test "is declared off by default, off in the lean presets and not in Full" do
      assert %{default: false} = Features.catalog()["assignee_access"]
      refute Features.on?(fixture_project(), "assignee_access")

      full = Features.get_preset("full")
      refute Map.has_key?(full.flags, "assignee_access")

      for key <- ~w(simple embedded) do
        assert Map.fetch!(Features.get_preset(key).flags, "assignee_access") == false
      end
    end
  end
end
