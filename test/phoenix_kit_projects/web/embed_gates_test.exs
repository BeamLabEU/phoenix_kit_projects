defmodule PhoenixKitProjects.Web.EmbedGatesTest do
  @moduledoc """
  Every embeddable page, mounted with a forged session for someone who only
  has a task in one project and no `projects` permission. Any of them can be
  opened from a project page on My Projects, so each asks for itself: what
  such a viewer may not open is neither shown nor answered to their events.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Projects}
  alias PhoenixKitProjects.Web, as: W

  setup do
    ctx = tree!(:person)
    tag = uniq()

    other = fixture_project(%{"name" => "Secretproject#{tag}"})
    stranger = person!(user!("stranger"), %{name: "Secretperson#{tag}"})
    theirs = task!(other, "Secrettask#{tag}", [{"person", stranger.uuid}])

    template = fixture_template(%{"name" => "Secrettemplate#{tag}"})
    in_template = task!(template, "Secretstep#{tag}")

    {:ok, library} = Projects.create_task(%{"title" => "Secretlibrary#{tag}"})

    Map.merge(ctx, %{
      other: other,
      theirs: theirs,
      template: template,
      in_template: in_template,
      library: library,
      stranger: stranger,
      tag: tag
    })
  end

  defp embed(conn, ctx, lv, session) do
    session =
      Map.merge(
        %{
          "mode" => "emit",
          "pubsub_topic" => "gates-#{uniq()}",
          "frame_ref" => 1,
          "current_user_uuid" => ctx.user.uuid
        },
        session
      )

    live_isolated(put_test_scope(conn, fake_scope(permissions: [], roles: [])), lv,
      session: session
    )
  end

  defp picked(view),
    do: Enum.map(:sys.get_state(view.pid).socket.assigns.assignee_selected, & &1.uuid)

  defp secrets(html), do: Regex.scan(~r/Secret[a-z]+\d+/, html) |> List.flatten() |> Enum.uniq()

  defp pages(ctx) do
    [
      {W.OverviewLive, %{}},
      {W.ProjectsLive, %{}},
      {W.TemplatesLive, %{}},
      {W.TasksLive, %{}},
      {W.TasksLive, %{"view" => "groups"}},
      {W.ProjectShowLive, %{"id" => ctx.other.uuid}},
      {W.ProjectShowLive, %{"id" => ctx.template.uuid}},
      {W.ProjectGanttLive, %{"id" => ctx.other.uuid}},
      {W.ProjectGanttLive, %{"id" => ctx.template.uuid}},
      {W.ProjectCalendarLive, %{"id" => ctx.other.uuid}},
      {W.ProjectCalendarLive, %{"id" => ctx.template.uuid}},
      {W.ProjectFormLive, %{"live_action" => "new"}},
      {W.ProjectFormLive, %{"live_action" => "edit", "id" => ctx.other.uuid}},
      {W.ProjectFormLive, %{"live_action" => "edit", "id" => ctx.template.uuid}},
      {W.TaskFormLive, %{"live_action" => "edit", "id" => ctx.library.uuid}},
      {W.TemplateFormLive, %{"live_action" => "new"}},
      {W.TemplateFormLive, %{"live_action" => "edit", "id" => ctx.template.uuid}},
      {W.AssignmentFormLive, %{"live_action" => "new", "project_id" => ctx.other.uuid}},
      {W.AssignmentFormLive, %{"live_action" => "new", "project_id" => ctx.template.uuid}},
      {W.AssignmentFormLive,
       %{"live_action" => "edit", "project_id" => ctx.other.uuid, "id" => ctx.theirs.uuid}},
      {W.AssignmentFormLive,
       %{
         "live_action" => "edit",
         "project_id" => ctx.template.uuid,
         "id" => ctx.in_template.uuid
       }},
      # A foreign task named under the viewer's own project.
      {W.AssignmentFormLive,
       %{"live_action" => "edit", "project_id" => ctx.route.uuid, "id" => ctx.theirs.uuid}},
      {W.AssignmentViewLive, %{"project_id" => ctx.other.uuid, "id" => ctx.theirs.uuid}},
      {W.AssignmentViewLive, %{"project_id" => ctx.template.uuid, "id" => ctx.in_template.uuid}},
      {W.AssignmentViewLive, %{"project_id" => ctx.route.uuid, "id" => ctx.theirs.uuid}}
    ]
  end

  test "no page shows a forged session's record, or a list it may not", %{conn: conn} = ctx do
    open =
      for {lv, session} <- pages(ctx),
          {:ok, view, html} <- [embed(conn, ctx, lv, session)],
          found = secrets(html <> render(view)),
          found != [],
          do: {lv, session["live_action"], found}

    assert open == []
  end

  describe "the events of a page that lists or searches" do
    test "the overview counts no library and finds no one outside the viewer's projects",
         %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.OverviewLive, %{})

      assert Projects.count_templates() > 0
      refute has_element?(view, "div.text-xl.font-bold", ~r/[1-9]/)

      render_click(view, "assignee_search", %{"q" => ""})
      assert_push_event(view, "assignee_results", %{results: rows})
      refute Enum.any?(rows, &(&1.uuid == ctx.stranger.uuid))
    end

    test "a forged pick names no one outside the viewer's projects", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.OverviewLive, %{})

      render_click(view, "assignee_pick", %{"uuid" => ctx.stranger.uuid})
      assert picked(view) == []

      # Someone on a task of a project the viewer is a member of still is.
      {:ok, _} = PhoenixKitProjects.Members.add_member(ctx.route, ctx.user.uuid, role: "member")
      {:ok, view, _} = embed(conn, ctx, W.OverviewLive, %{})
      render_click(view, "assignee_pick", %{"uuid" => ctx.person.uuid})
      assert picked(view) == [ctx.person.uuid]
    end

    test "a refused calendar finds no one", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.ProjectCalendarLive, %{"id" => ctx.other.uuid})
      render_click(view, "assignee_search", %{"q" => ""})

      refute_push_event(view, "assignee_results", %{results: [_ | _]})
    end

    test "a refused new-project form previews no template", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.ProjectFormLive, %{"live_action" => "new"})

      html =
        render_change(view, "validate", %{
          "project" => %{"name" => "x"},
          "template_uuid" => ctx.template.uuid
        })

      assert secrets(html) == []
    end

    test "a refused task form suggests no library task", %{conn: conn} = ctx do
      Features.set_site_default("library", true)

      {:ok, view, _} =
        embed(conn, ctx, W.AssignmentFormLive, %{
          "live_action" => "new",
          "project_id" => ctx.other.uuid
        })

      html =
        render_change(view, "validate", %{
          "assignment" => %{},
          "task" => %{"title" => "Secretlibrary"},
          "task_mode" => "new"
        })

      assert secrets(html) == []
    end
  end
end
