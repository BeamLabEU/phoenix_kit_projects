defmodule PhoenixKitProjects.Integration.InsertTemplateCopyTest do
  @moduledoc """
  A block from a template (`Projects.insert_template_copy/3`): a root
  template copied whole under a template or a project, the original left
  where it is, and `Projects.depth_room/2`, the batch of the depth question
  the picker asks. The copy runs on the clone's code, so the tests also pin
  what the clone itself still does (`clone_template`'s settings and owners).
  """

  # Not async: projects take keys from their names, and the link lock is
  # one for the whole site.
  use PhoenixKitProjects.DataCase, async: false

  import PhoenixKitProjects.LiveCase, only: [fake_scope: 1]

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Authz, Checks, Extensions, Features, History, Members, Projects}
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.QueryCounter
  alias PhoenixKitProjects.Schemas.{AssignmentCheck, Project, ProjectMember}
  alias PhoenixKitStaff.Schemas.Person

  # The first account a database gets is its Owner, who opens everything:
  # made here so the people below are ordinary accounts.
  setup do
    {:ok, _owner} =
      Auth.register_user(%{
        "email" => "site-owner-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    {:ok, actor: user!("actor")}
  end

  defp user!(name) do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "#{name}-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!",
        "first_name" => name
      })

    user
  end

  defp person!(name) do
    n = System.unique_integer([:positive])
    user = user!(name)

    {:ok, person} =
      Repo.insert(%Person{user_uuid: user.uuid, status: "active", name: "#{name} #{n}"})

    %{user: user.uuid, person: person.uuid}
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  # Everything a template can carry in `settings`, so a copy shows which
  # keys it kept.
  defp full_settings do
    %{
      "features" => %{"strict_order" => true},
      "outline" => %{"complete_parent" => false},
      "use_status_translations" => false,
      "authz" => %{"create_tasks" => "owner"},
      "visibility" => "members",
      "agents" => %{"delete_tasks" => true},
      "header" => %{"link_show" => "never"},
      "cover_file_uuid" => Ecto.UUID.generate(),
      "created_from_template_uuid" => Ecto.UUID.generate()
    }
  end

  @kept ["features", "outline", "use_status_translations"]

  defp row!(project, title, attrs \\ %{}, checks \\ []) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        Map.merge(%{"status" => "todo"}, attrs),
        checks: checks
      )

    a
  end

  defp sub!(parent, name, settings) do
    {:ok, %{child_project: child, assignment: link}} =
      Projects.create_subproject(parent.uuid, %{"name" => name, "settings" => settings})

    {child, link}
  end

  # Root `Kitchen` with two rows (the second depends on the first, both with
  # conditions), a block `Install` under it with a row of its own and a
  # block `Tiles` under that. Every level has the full settings.
  defp build_template(attrs \\ %{}) do
    template =
      fixture_template(
        Map.merge(%{"settings" => full_settings(), "counts_weekends" => "true"}, attrs)
      )

    a1 = row!(template, "Measure", %{}, [c("start", "Keys"), c("finish", "Signed")])
    a2 = row!(template, "Order", %{}, [c("start", "Prepaid")])
    {:ok, _} = Projects.add_dependency(a2.uuid, a1.uuid)

    {install, install_link} = sub!(template, "Install", full_settings())
    i1 = row!(install, "Mount", %{}, [c("finish", "Checked")])

    {tiles, tiles_link} = sub!(install, "Tiles", full_settings())
    t1 = row!(tiles, "Lay", %{}, [c("start", "Grout bought")])

    %{
      template: template,
      install: install,
      tiles: tiles,
      rows: [a1, a2, i1, t1],
      links: [install_link, tiles_link]
    }
  end

  # Source rows with a stale tick (a template's rows cannot be ticked, so it
  # is written under the context): a copy must not carry it.
  defp tick_in_source!(rows) do
    uuids = Enum.map(rows, & &1.uuid)

    Repo.update_all(from(k in AssignmentCheck, where: k.assignment_uuid in ^uuids),
      set: [checked_at: DateTime.utc_now(), checked_by_uuid: Ecto.UUID.generate()]
    )
  end

  defp copy!(parent, template, opts \\ []) do
    assert {:ok, %{child_project: copy, assignment: link}} =
             Projects.insert_template_copy(parent.uuid, template.uuid, opts)

    {copy, link}
  end

  defp tree(copy), do: Enum.map(Projects.subtree_uuids(copy.uuid), &Projects.get_project/1)

  defp rows_of(project),
    do: project.uuid |> Projects.list_assignments() |> Enum.filter(&is_nil(&1.child_project_uuid))

  defp child_of(project) do
    [link] = project.uuid |> Projects.list_assignments() |> Enum.filter(& &1.child_project_uuid)
    Projects.get_project(link.child_project_uuid)
  end

  defp members_of(projects) do
    uuids = Enum.map(projects, & &1.uuid)
    Repo.all(from(m in ProjectMember, where: m.project_uuid in ^uuids))
  end

  describe "into a template" do
    test "a copy of the whole block, the original untouched, the link last", %{actor: actor} do
      %{template: src} = build_template()
      target = fixture_template()
      first = row!(target, "Own row")
      before_rows = Projects.list_assignments(src.uuid) |> Enum.map(& &1.uuid)

      {copy, link} = copy!(target, src, actor_uuid: actor.uuid)

      assert copy.is_template
      assert copy.uuid != src.uuid
      assert copy.name == src.name
      assert copy.start_mode == "immediate"
      assert copy.counts_weekends == src.counts_weekends

      # the link: last on the top level, no parent, no dependencies
      assert link.project_uuid == target.uuid
      assert link.child_project_uuid == copy.uuid
      assert is_nil(link.parent_uuid)
      assert link.position > first.position
      assert List.last(Projects.list_assignments(target.uuid)).uuid == link.uuid
      assert Projects.list_all_dependencies(target.uuid) == []

      # the whole tree, one project per level, all templates
      assert [kitchen, install, tiles] = tree(copy)
      assert Enum.all?([kitchen, install, tiles], & &1.is_template)
      assert Enum.map(rows_of(install), &Checks.list(&1.uuid)) |> List.flatten() |> length() == 1
      assert [_] = rows_of(tiles)

      # the original stays: same rows, still a root, still nobody's block
      assert Projects.list_assignments(src.uuid) |> Enum.map(& &1.uuid) == before_rows
      assert Projects.get_project(src.uuid).is_template
      assert src.uuid in Enum.map(Projects.list_templates(), & &1.uuid)
      refute copy.uuid in Enum.map(Projects.list_templates(), & &1.uuid)
    end

    test "the copy's rows are waiting, with the same dependencies and conditions" do
      %{template: src} = build_template()
      target = fixture_template()

      {copy, _} = copy!(target, src)

      [m, o] = rows_of(copy)
      assert Enum.all?([m, o], &(&1.status == "waiting"))
      assert [dep] = Projects.list_all_dependencies(copy.uuid)
      assert dep.assignment_uuid == o.uuid and dep.depends_on_uuid == m.uuid

      assert for(k <- Checks.list(m.uuid), do: {k.phase, k.title}) ==
               [{"start", "Keys"}, {"finish", "Signed"}]
    end

    test "the same block goes into a second template, each copy of its own" do
      %{template: src} = build_template()
      one = fixture_template()
      two = fixture_template()

      {c1, _} = copy!(one, src)
      {c2, _} = copy!(two, src)

      assert c1.uuid != c2.uuid
      assert length(Projects.list_assignments(src.uuid)) == 3
      assert length(tree(c1)) == 3 and length(tree(c2)) == 3
    end

    test "a block can go in twice into one template" do
      %{template: src} = build_template()
      target = fixture_template()

      {c1, _} = copy!(target, src)
      {c2, l2} = copy!(target, src)

      assert c1.uuid != c2.uuid
      assert length(Projects.list_assignments(target.uuid)) == 2
      assert List.last(Projects.list_assignments(target.uuid)).uuid == l2.uuid
    end

    test "nobody becomes a member of a template, the inserter included", %{actor: actor} do
      %{template: src} = build_template()
      target = fixture_template()

      {copy, _} = copy!(target, src, actor_uuid: actor.uuid)

      assert members_of([target | tree(copy)]) == []
    end
  end

  describe "into a project" do
    test "the copy is a real project at every level, its rows waiting", %{actor: actor} do
      %{template: src} = build_template()
      target = fixture_project()

      {copy, link} = copy!(target, src, actor_uuid: actor.uuid)

      refute copy.is_template
      assert copy.start_mode == "immediate"
      assert [kitchen, install, tiles] = tree(copy)
      assert Enum.all?([kitchen, install, tiles], &(not &1.is_template))
      assert link.project_uuid == target.uuid

      for p <- [kitchen, install, tiles], row <- Projects.list_assignments(p.uuid) do
        # a block's link row follows its child, a task row waits
        if is_nil(row.child_project_uuid), do: assert(row.status == "waiting")
      end

      # still a template, still unused
      assert Projects.get_project(src.uuid).is_template
      assert Projects.template_usage([src.uuid]) == %{}
    end

    test "the inserter is the owner of every project of the copy", %{actor: actor} do
      %{template: src} = build_template()
      target = fixture_project()

      {copy, _} = copy!(target, src, actor_uuid: actor.uuid)

      projects = tree(copy)
      assert length(projects) == 3

      for p <- projects do
        assert Members.role_of(p, actor.uuid) == :owner, "no owner seat on #{p.name}"
      end

      # nothing for the target (it is not the copy's) and nobody else
      assert Members.role_of(target, actor.uuid) == nil
      assert members_of(projects) |> Enum.map(& &1.user_uuid) |> Enum.uniq() == [actor.uuid]
    end

    test "the inserter may start a row in the copy; someone who is not in it may not", %{
      actor: actor
    } do
      stranger = user!("stranger")
      template = fixture_template()
      row!(template, "Plain")
      target = fixture_project()
      {:ok, _} = Projects.start_project(target)

      {copy, _} = copy!(target, template, actor_uuid: actor.uuid)

      [m] = rows_of(copy)
      scope = fn user -> fake_scope(user_uuid: user.uuid, permissions: ["projects"]) end

      assert Authz.can?(scope.(actor), copy, :update_status, m)
      refute Authz.can?(scope.(stranger), copy, :update_status, m)
    end

    test "no actor, no seat" do
      %{template: src} = build_template()
      target = fixture_project()

      {copy, _} = copy!(target, src)
      assert members_of(tree(copy)) == []
    end

    test "the people the rows are given to are admitted, at every level", %{actor: actor} do
      anna = person!("Anna")
      bert = person!("Bert")
      %{template: src, install: install} = build_template()
      row!(src, "Top given", %{"assigned_person_uuid" => anna.person})
      row!(install, "Nested given", %{"assigned_person_uuid" => bert.person})
      target = fixture_project()

      {copy, _} = copy!(target, src, actor_uuid: actor.uuid)

      [kitchen, install_copy, _tiles] = tree(copy)
      assert Members.role_of(kitchen, anna.user) == :member
      assert Members.role_of(install_copy, bert.user) == :member
      # only where their row is
      assert Members.role_of(kitchen, bert.user) == nil
    end

    test "nobody is admitted into a template block", %{actor: actor} do
      anna = person!("Anna")
      %{template: src} = build_template()
      row!(src, "Top given", %{"assigned_person_uuid" => anna.person})
      target = fixture_template()

      {copy, _} = copy!(target, src, actor_uuid: actor.uuid)

      assert members_of(tree(copy)) == []
    end

    test "the copy is made while the target's strict order is on, and nothing is refused" do
      %{template: src} = build_template()
      target = fixture_project()
      {:ok, _} = Features.set_flags(target, %{"strict_order" => true})

      {copy, link} = copy!(target, src)

      assert Enum.all?(rows_of(copy), &(&1.status == "waiting"))
      assert link.status == "todo"
    end
  end

  describe "a row that is not waiting in the copy" do
    # The only such rows: the link of a block that is ongoing work. The
    # rollup of a link (`child_project_rollup/1`, as for any sub-project made
    # ongoing) reads it "in progress" from the day it exists, and it is
    # written as a link, not moved by a person: no condition, no strict order.
    test "an ongoing copy's own link is in progress at once, under a strict target too" do
      %{template: src} =
        build_template(%{"settings" => Map.put(full_settings(), "completion", "manual")})

      target = fixture_project()
      {:ok, _} = Features.set_flags(target, %{"strict_order" => true})
      row!(target, "First, still open")

      {copy, link} = copy!(target, src)

      assert %DateTime{} = copy.started_at
      assert link.status == "in_progress"
      assert Projects.get_assignment(link.uuid).status == "in_progress"
      # only the link says so: the copy's rows are all waiting
      assert Enum.all?(rows_of(copy), &(&1.status == "waiting"))
    end

    test "an ongoing block's link is in progress at once, even behind an open row" do
      %{template: src} = build_template()
      {ongoing, link} = sub!(src, "Ongoing", %{"completion" => "manual"})
      row!(ongoing, "Keep going", %{}, [c("start", "Ready")])
      first = Projects.list_assignments(src.uuid) |> hd()
      {:ok, _} = Projects.add_dependency(link.uuid, first.uuid)

      target = fixture_project()
      {:ok, _} = Features.set_flags(target, %{"strict_order" => true})

      {copy, _} = copy!(target, src)

      links = copy.uuid |> Projects.list_assignments() |> Enum.filter(& &1.child_project_uuid)

      ongoing_link =
        Enum.find(links, &(Projects.get_project(&1.child_project_uuid).name == "Ongoing"))

      assert ongoing_link.status == "in_progress"
      assert [%{status: "waiting"} | _] = Projects.list_assignments(copy.uuid)
      # its rows still wait, and their conditions still hold them
      [inner] = rows_of(Projects.get_project(ongoing_link.child_project_uuid))
      assert inner.status == "waiting"

      assert {:error, {:refused, _}} =
               Projects.update_assignment_status(inner, %{status: "in_progress"})
    end
  end

  describe "completion" do
    test "a manual target gives the copy its manual completion" do
      %{template: src} = build_template()
      target = fixture_project(%{"settings" => %{"completion" => "manual"}})

      {copy, _} = copy!(target, src)

      assert Project.completion(copy) == "manual"
      # the nested levels keep the block's own settings: no key
      assert Enum.all?(tail(tree(copy)), &(Project.completion(&1) == "auto"))
    end

    test "a template's own completion stays; an automatic target adds none" do
      %{template: src} =
        build_template(%{"settings" => Map.put(full_settings(), "completion", "manual")})

      auto = fixture_project()
      manual = fixture_project(%{"settings" => %{"completion" => "manual"}})

      {from_auto, _} = copy!(auto, src)
      {from_manual, _} = copy!(manual, src)

      assert Project.completion(from_auto) == "manual"
      assert Project.completion(from_manual) == "manual"

      %{template: plain} = build_template()
      {plain_copy, _} = copy!(auto, plain)
      refute Map.has_key?(plain_copy.settings, "completion")
    end

    test "an ongoing copy starts, the blocks inside it do not" do
      %{template: src} =
        build_template(%{"settings" => Map.put(full_settings(), "completion", "manual")})

      target = fixture_project()

      {copy, _} = copy!(target, src)

      assert %DateTime{} = Projects.get_project(copy.uuid).started_at
      assert %DateTime{} = copy.started_at

      # the nested blocks are ongoing too (a sub-project takes its parent's
      # manual completion when it is made) and are left as the clone leaves them
      nested = tail(tree(copy))
      assert length(nested) == 2
      assert Enum.all?(nested, &(Project.completion(&1) == "manual"))
      for n <- nested, do: assert(is_nil(n.started_at))
    end

    test "an ongoing block copied into a template is not started there" do
      %{template: src} =
        build_template(%{"settings" => Map.put(full_settings(), "completion", "manual")})

      target = fixture_template()

      {copy, _} = copy!(target, src)
      assert is_nil(copy.started_at)
    end

    test "the target is reopened by its new, unfinished row" do
      done_project = fixture_project()
      {:ok, _} = Projects.start_project(done_project)
      a = row!(done_project, "Only", %{"status" => "todo"})
      {:ok, _} = Projects.complete_assignment(a, nil)
      Projects.recompute_project_completion(done_project.uuid)
      assert %DateTime{} = Projects.get_project(done_project.uuid).completed_at

      %{template: src} = build_template()
      {_copy, _} = copy!(done_project, src)

      assert is_nil(Projects.get_project(done_project.uuid).completed_at)
    end
  end

  describe "settings are the block's, not the template's rights and looks" do
    test "only the whitelist is carried, on every level" do
      %{template: src} = build_template()
      target = fixture_project()

      {copy, _} = copy!(target, src)

      for p <- tree(copy) do
        assert p.settings |> Map.keys() |> Enum.sort() == Enum.sort(@kept), p.name
        assert p.settings["features"] == %{"strict_order" => true}
        assert p.settings["outline"] == %{"complete_parent" => false}
        assert p.settings["use_status_translations"] == false
      end
    end

    test "not carried: authz, visibility, agents, header, cover, the clone's back-link" do
      %{template: src} = build_template()

      for target <- [fixture_project(), fixture_template()] do
        {copy, _} = copy!(target, src)

        for p <- tree(copy), key <- ~w(authz visibility agents header cover_file_uuid
                                       created_from_template_uuid) do
          refute Map.has_key?(p.settings, key), "#{key} on #{p.name}"
        end
      end
    end

    test "the nested blocks keep their own start mode and name" do
      %{template: src, install: install} = build_template()
      target = fixture_project()

      {copy, _} = copy!(target, src)
      nested = child_of(copy)

      assert nested.name == install.name
      assert nested.start_mode == install.start_mode
    end
  end

  describe "conditions" do
    test "copied from every level, none ticked" do
      %{template: src, rows: rows} = build_template()
      tick_in_source!(rows)
      target = fixture_project()

      {copy, _} = copy!(target, src)

      titles =
        for p <- tree(copy),
            row <- rows_of(p),
            k <- Checks.list(row.uuid),
            do: {k.title, k.checked_at}

      assert titles |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
               ["Checked", "Grout bought", "Keys", "Prepaid", "Signed"]

      assert Enum.all?(titles, fn {_, at} -> is_nil(at) end)

      # the source's ticks are where they were
      assert Repo.aggregate(
               from(k in AssignmentCheck,
                 where:
                   k.assignment_uuid in ^Enum.map(rows, & &1.uuid) and not is_nil(k.checked_at)
               ),
               :count
             ) == 5
    end

    test "the copy's rows are held back by their conditions, which come unticked" do
      %{template: src} = build_template()
      target = fixture_project()
      {:ok, _} = Projects.start_project(target)

      {copy, _} = copy!(target, src)

      [m | _] = rows_of(copy)

      assert {:error, {:refused, [_ | _]}} =
               Projects.update_assignment_status(m, %{status: "in_progress"})
    end

    test "the twin: with the copy's conditions ticked the same row starts" do
      %{template: src} = build_template()
      target = fixture_project()
      {:ok, _} = Projects.start_project(target)

      {copy, _} = copy!(target, src)

      [m | _] = rows_of(copy)

      for k <- Checks.list(m.uuid), k.phase == "start" do
        assert {:ok, _} = Checks.tick(k.uuid, assignment_uuid: m.uuid)
      end

      assert {:ok, started} = Projects.update_assignment_status(m, %{status: "in_progress"})
      assert started.status == "in_progress"
    end
  end

  describe "what is not carried" do
    test "the template's extensions stay with the template" do
      %{template: src} = build_template()
      {:ok, _} = Extensions.enable(src, "whiteboards")
      assert Extensions.enabled?(src, "whiteboards")
      target = fixture_project()

      {copy, _} = copy!(target, src)

      assert Extensions.list_rows(copy.uuid)
             |> Enum.filter(& &1.enabled)
             |> Enum.map(& &1.ext_key) ==
               Extensions.list_rows(target.uuid)
               |> Enum.filter(& &1.enabled)
               |> Enum.map(& &1.ext_key)

      refute Extensions.enabled?(copy, "whiteboards")
    end

    test "template_usage does not count a block" do
      %{template: src} = build_template()
      target = fixture_project()

      copy!(target, src)

      assert Projects.template_usage([src.uuid]) == %{}
    end
  end

  describe "history and events" do
    test "projects.block_inserted: source, target and copy, on the link row", %{actor: actor} do
      %{template: src} = build_template()
      target = fixture_project()

      {copy, link} = copy!(target, src, actor_uuid: actor.uuid)

      row =
        assert_activity_logged("projects.block_inserted",
          resource_uuid: link.uuid,
          actor_uuid: actor.uuid,
          metadata_has: %{
            "project_uuid" => target.uuid,
            "template_uuid" => src.uuid,
            "template_name" => src.name,
            "child_project_uuid" => copy.uuid
          }
        )

      assert row.resource_type == "assignment"

      assert %{entries: entries} = History.list(target)

      assert Enum.any?(
               entries,
               &(&1.action == "projects.block_inserted" and &1.task.uuid == link.uuid)
             )
    end

    test "the page of the target is told: assignment created, once, for the link" do
      %{template: src} = build_template()
      target = fixture_project()
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(target.uuid))

      {_copy, link} = copy!(target, src)

      link_uuid = link.uuid
      target_uuid = target.uuid

      assert_receive {:projects, :assignment_created,
                      %{uuid: ^link_uuid, project_uuid: ^target_uuid}}

      refute_receive {:projects, :assignment_created, _}, 50
    end

    test "the copy is a new project: :project_created for its root, once, and the nested levels are not told" do
      %{template: src} = build_template()
      target = fixture_project()
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_all())

      {copy, _link} = copy!(target, src)

      copy_uuid = copy.uuid
      assert_receive {:projects, :project_created, %{uuid: ^copy_uuid, is_template: false}}
      refute_receive {:projects, :project_created, _}, 50
    end

    test "a refusal writes no history and no row" do
      %{template: src} = build_template()
      target = fixture_project()
      {:ok, _} = Features.set_flags(target, %{"subprojects" => false})

      assert {:error, :subprojects_off} = Projects.insert_template_copy(target.uuid, src.uuid, [])

      refute_activity_logged("projects.block_inserted")
      assert Projects.list_assignments(target.uuid) == []
    end
  end

  describe "refusals" do
    setup do
      %{template: src} = build_template()
      %{src: src, target: fixture_project(), before: project_count()}
    end

    defp nothing_made(before), do: assert(project_count() == before)

    test ":parent_not_found", %{src: src, before: before} do
      assert {:error, :parent_not_found} =
               Projects.insert_template_copy(UUIDv7.generate(), src.uuid, [])

      assert {:error, :parent_not_found} = Projects.insert_template_copy("nope", src.uuid, [])
      nothing_made(before)
    end

    test ":parent_archived", %{src: src, target: target, before: before} do
      {:ok, _} = Projects.archive_project(target)
      assert {:error, :parent_archived} = Projects.insert_template_copy(target.uuid, src.uuid, [])
      nothing_made(before)
    end

    test ":template_not_found", %{target: target, before: before} do
      assert {:error, :template_not_found} =
               Projects.insert_template_copy(target.uuid, UUIDv7.generate(), [])

      nothing_made(before)
    end

    test ":not_root_template: a project, and a block that is somebody's sub-template", ctx do
      assert {:error, :not_root_template} =
               Projects.insert_template_copy(ctx.target.uuid, fixture_project().uuid, [])

      %{install: install} = build_template()
      target = fixture_template()
      count = project_count()

      assert {:error, :not_root_template} =
               Projects.insert_template_copy(target.uuid, install.uuid, [])

      assert project_count() == count
    end

    test ":template_archived", %{src: src, target: target, before: before} do
      {:ok, _} = Projects.archive_project(src)

      assert {:error, :template_archived} =
               Projects.insert_template_copy(target.uuid, src.uuid, [])

      nothing_made(before)
    end

    test ":self: a template into itself, and into a block of its own tree" do
      %{template: src, install: install, tiles: tiles} = build_template()
      before = project_count()

      assert {:error, :self} = Projects.insert_template_copy(src.uuid, src.uuid, [])
      assert {:error, :self} = Projects.insert_template_copy(install.uuid, src.uuid, [])
      assert {:error, :self} = Projects.insert_template_copy(tiles.uuid, src.uuid, [])
      nothing_made(before)
    end

    test ":self is only for a template target: a project target has no such case", ctx do
      assert {:ok, _} = Projects.insert_template_copy(ctx.target.uuid, ctx.src.uuid, [])
    end

    test ":too_deep: a block three levels deep does not fit under level 7, a flat one does" do
      %{template: src} = build_template()
      root = fixture_project()

      deepest =
        Enum.reduce(1..7, root, fn n, parent ->
          {:ok, %{child_project: child}} =
            Projects.create_subproject(parent.uuid, %{"name" => "Level #{n}"})

          child
        end)

      # the block is three levels deep itself: it does not fit under level 7
      before = project_count()
      assert {:error, :too_deep} = Projects.insert_template_copy(deepest.uuid, src.uuid, [])
      nothing_made(before)

      # a flat block fits there
      flat = fixture_template()
      assert {:ok, _} = Projects.insert_template_copy(deepest.uuid, flat.uuid, [])
    end

    test ":subprojects_off", %{src: src, target: target, before: before} do
      {:ok, _} = Features.set_flags(target, %{"subprojects" => false})
      assert {:error, :subprojects_off} = Projects.insert_template_copy(target.uuid, src.uuid, [])
      nothing_made(before)
    end

    test "a write that fails deep in the copy takes the whole copy back", %{actor: actor} do
      %{template: src, install: install} = build_template()
      target = fixture_project()
      # a translations map the changeset refuses, on the nested block only:
      # the copy fails after the root and its rows were written
      Repo.update_all(from(p in Project, where: p.uuid == ^install.uuid),
        set: [translations: %{"xx" => "not a map of fields"}]
      )

      before = project_count()
      rows = Repo.aggregate(PhoenixKitProjects.Schemas.Assignment, :count)
      checks = Repo.aggregate(AssignmentCheck, :count)
      seats = Repo.aggregate(ProjectMember, :count)

      assert {:error, %Ecto.Changeset{}} =
               Projects.insert_template_copy(target.uuid, src.uuid, actor_uuid: actor.uuid)

      assert project_count() == before
      assert Repo.aggregate(PhoenixKitProjects.Schemas.Assignment, :count) == rows
      assert Repo.aggregate(AssignmentCheck, :count) == checks
      assert Repo.aggregate(ProjectMember, :count) == seats
      refute_activity_logged("projects.block_inserted")
    end
  end

  describe "clone_template is as it was" do
    test "the nested projects keep their whole settings and get no owner", %{actor: actor} do
      %{template: src} = build_template()

      {:ok, project} =
        Projects.create_project_from_template(
          src.uuid,
          %{"name" => "From template", "start_mode" => "immediate"},
          actor_uuid: actor.uuid
        )

      [root, install, tiles] =
        Enum.map(Projects.subtree_uuids(project.uuid), &Projects.get_project/1)

      # the root: the template's settings with the back-link; the owner seat as always
      assert root.settings["created_from_template_uuid"] == src.uuid
      assert Members.role_of(root, actor.uuid) == :owner

      # the nested: the template's own whole settings, none owned
      for nested <- [install, tiles] do
        for key <- ~w(authz visibility agents header cover_file_uuid created_from_template_uuid) do
          assert Map.has_key?(nested.settings, key), "#{key} gone from #{nested.name}"
        end

        assert Members.role_of(nested, actor.uuid) == nil
      end

      assert members_of([install, tiles]) == []
      assert Projects.template_usage([src.uuid])[src.uuid].count == 1
    end

    test "the clone's rows are as they were: waiting, with conditions, unticked", _ctx do
      %{template: src, rows: rows} = build_template()
      tick_in_source!(rows)

      {:ok, project} =
        Projects.create_project_from_template(src.uuid, %{
          "name" => "Plain clone",
          "start_mode" => "immediate"
        })

      all = for p <- tree(project), r <- rows_of(p), do: r
      assert length(all) == 4
      assert Enum.all?(all, &(&1.status == "waiting"))

      assert for(r <- all, k <- Checks.list(r.uuid), do: k.checked_at) |> Enum.all?(&is_nil/1)
    end
  end

  describe "depth_room/2" do
    # A chain of `n` sub-projects under a root: the root is level 0.
    defp chain(root, n) do
      Enum.reduce(1..n//1, root, fn k, parent ->
        {:ok, %{child_project: child}} =
          Projects.create_subproject(parent.uuid, %{"name" => "Level #{k}"})

        child
      end)
    end

    # A root template with `n` blocks nested one in the other.
    defp template_of_depth(n) do
      root = fixture_template()
      chain(root, n)
      root
    end

    test "says, per template, what inserting it would say about the depth" do
      for parent_levels <- [0, 3, 6] do
        parent = chain(fixture_template(), parent_levels)
        templates = for n <- [0, 1, 2, 4, 6, 8], do: {n, template_of_depth(n)}

        room = Projects.depth_room(parent, Enum.map(templates, &elem(&1, 1).uuid))

        assert map_size(room) == length(templates)

        for {n, t} <- templates do
          result = Projects.insert_template_copy(parent.uuid, t.uuid, [])
          fits? = match?({:ok, _}, result)

          assert Map.fetch!(room, t.uuid) == fits?,
                 "parent at level #{parent_levels}, block #{n} deep: #{inspect(result)}"

          unless fits?, do: assert(result == {:error, :too_deep})
        end

        # not a vacuous run
        assert true in Map.values(room)
      end

      assert false in Map.values(
               Projects.depth_room(chain(fixture_template(), 6), [template_of_depth(8).uuid])
             )
    end

    test "an empty list is an empty answer, and reads nothing" do
      parent = fixture_template()
      assert {%{}, 0} = QueryCounter.count(fn -> Projects.depth_room(parent, []) end)
    end

    test "the number of reads does not grow with the number of templates" do
      parent = chain(fixture_template(), 2)
      few = for _ <- 1..2, do: template_of_depth(3).uuid
      many = few ++ for _ <- 1..8, do: template_of_depth(3).uuid

      {room_few, reads_few} = QueryCounter.count(fn -> Projects.depth_room(parent, few) end)
      {room_many, reads_many} = QueryCounter.count(fn -> Projects.depth_room(parent, many) end)

      assert map_size(room_few) == 2 and map_size(room_many) == 10
      assert reads_few == reads_many

      # and a template of its own single depth is not read once per template
      assert reads_many < length(many) * 3
    end

    test "a deeper template among shallow ones is the only one without room" do
      parent = chain(fixture_template(), 6)
      shallow = template_of_depth(1)
      deep = template_of_depth(3)

      assert %{} = room = Projects.depth_room(parent, [shallow.uuid, deep.uuid])
      assert room[shallow.uuid] == true
      assert room[deep.uuid] == false
    end
  end

  defp project_count, do: Repo.aggregate(Project, :count)

  defp tail([_ | rest]), do: rest
end
