defmodule PhoenixKitProjects.Web.LocalizedProjectNamesTest do
  @moduledoc """
  A project's name reaches the reader in their language wherever it is printed:
  the stored `name` is the site's primary language, the others are in
  `translations`.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKit.Modules.Languages
  alias PhoenixKitProjects.{DashboardWidgets, Extensions, Hours, Ledger, Portal, Projects}
  alias PhoenixKitProjects.Hours.Report
  alias PhoenixKitProjects.Schemas.ApiKey
  alias PhoenixKitProjects.Web.{ApiKeysFilters, PortalHeaders}

  setup %{conn: conn} do
    {:ok, _} = Languages.enable_system()
    {:ok, _} = Languages.add_language("et")
    Extensions.Registry.refresh()
    before = Gettext.get_locale(PhoenixKitWeb.Gettext)
    Gettext.put_locale(PhoenixKitWeb.Gettext, "et")
    on_exit(fn -> Gettext.put_locale(PhoenixKitWeb.Gettext, before) end)

    project = named!("Kitchen", "Köök")

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: user!("reader").uuid)), project: project}
  end

  defp named!(name, et) do
    {:ok, project} =
      %{"name" => name, "start_mode" => "immediate"}
      |> fixture_project()
      |> Projects.update_project(%{"translations" => %{"et" => %{"name" => et}}})

    project
  end

  test "the project setting of a dashboard widget", %{project: project} do
    assert {"Köök", project.uuid} in DashboardWidgets.project_options()
  end

  test "the portal page and its preview", %{project: project} do
    {:ok, _} = Extensions.enable(project, "portal")
    slug = "board-#{System.unique_integer([:positive])}"
    {:ok, _} = Portal.set_access_mode(project.uuid, "public", slug: slug)

    assert {:ok, %{project_name: "Köök"}} = Portal.public_view(slug)

    conn =
      :get
      |> Plug.Test.conn("/portal/#{slug}")
      |> Map.put(:path_params, %{"slug" => slug})
      |> PortalHeaders.call([])

    assert conn.assigns.og.title == "Köök"
  end

  test "the way back from the task form", %{conn: conn, project: project} do
    path = "/en/admin/projects/#{project.uuid}/assignments/new"
    {:ok, view, _} = conn |> with_request_locale("et") |> live(path)
    assert has_element?(view, ~s|a[title="Köök"][aria-label="Köök"]|)
  end

  test "the project filter of the API keys", %{project: project} do
    other = named!("Hall", "Esik")
    grants = Enum.map([project, other], &%{project_uuid: &1.uuid})
    projects = Projects.get_projects([project.uuid, other.uuid])

    assert %{project: [{"Esik", _}, {"Köök", _}]} =
             ApiKeysFilters.options([%{key: %ApiKey{}, grants: grants}], projects: projects)
  end

  test "the hours: the summary, the text and the CSV", %{project: project} do
    other = named!("Hall", "Esik")
    {:ok, _} = Ledger.log_time(project.uuid, 60)
    {:ok, _} = Ledger.log_time(other.uuid, 30)

    filters = Hours.filters(project_uuids: [project.uuid, other.uuid])
    summary = Hours.summary(filters)
    assert Enum.sort(for row <- summary.by_project, do: row.project.name) == ["Esik", "Köök"]

    report = Report.build(%{by_project: summary.by_project, entries: Hours.list(filters).entries})
    assert Report.csv(report) =~ "Köök"
    assert Report.text(report) =~ "Esik"
    refute Report.csv(report) =~ "Kitchen"
  end
end
