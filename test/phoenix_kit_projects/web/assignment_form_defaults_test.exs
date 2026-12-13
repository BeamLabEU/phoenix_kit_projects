defmodule PhoenixKitProjects.Web.AssignmentFormDefaultsTest do
  @moduledoc """
  The add-task form's defaults (Max, 2026-09-05): Create new is the first
  and default tab, "Add to the task library" is off, the library tab only
  exists once the library has an entry, the new task's title is
  translatable like the description, and no user-facing copy calls a
  task a "template".
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKitProjects.Projects
  alias PhoenixKitProjects.Web.AssignmentFormLive

  setup %{conn: conn} do
    scope = fake_scope()
    conn = put_test_scope(conn, scope)
    {:ok, conn: conn, project: fixture_project()}
  end

  defp new_form_html(conn, project) do
    # No layout: the sidebar's "Templates" subtab must not pollute the
    # wording assertion below.
    {:ok, view, html} =
      live_isolated(conn, AssignmentFormLive,
        session: %{
          "project_id" => project.uuid,
          "live_action" => "new",
          "current_user_uuid" => embed_user_uuid!()
        }
      )

    {view, html}
  end

  test "with an empty library there is no tab strip — just the Create-new form",
       %{conn: conn, project: p} do
    {_view, html} = new_form_html(conn, p)

    refute html =~ ~s(phx-value-tab="existing")
    assert html =~ ~s(name="task_mode" value="new")
    assert html =~ ~s(name="task[title]")
    refute html =~ ~s(name="assignment[task_uuid]")
  end

  test "once the library has an entry, Create new is first and default; From library second",
       %{conn: conn, project: p} do
    _ = fixture_task()
    {view, html} = new_form_html(conn, p)

    {new_at, _} = :binary.match(html, "Create new")
    {lib_at, _} = :binary.match(html, "From library")
    assert new_at < lib_at
    assert html =~ ~s(name="task_mode" value="new")
    assert html =~ ~s(name="task[title]")

    html = view |> element("button[phx-value-tab='existing']") |> render_click()
    assert html =~ ~s(name="assignment[task_uuid]")
    refute html =~ ~s(name="task[title]")
  end

  test "no user-facing copy calls a task a template", %{conn: conn, project: p} do
    _ = fixture_task()
    {view, html} = new_form_html(conn, p)

    refute copy(html) =~ ~r/template/i
    assert html =~ "Add to the task library"

    html = view |> element("button[phx-value-tab='existing']") |> render_click()
    refute copy(html) =~ ~r/template/i
    assert html =~ "Search the library"
  end

  # What a reader sees: the text between tags, and the attributes that are
  # read out or shown (labels, titles, placeholders). Markup is not copy —
  # core's date field draws its calendar in an HTML `<template>` element —
  # and neither is a stylesheet or a script: Leaf 0.15's inline `<style>`
  # has a `grid-template-columns` rule.
  defp copy(html) do
    html = Regex.replace(~r/<(style|script)\b[^>]*>.*?<\/\1>/is, html, " ")

    attrs =
      ~r/(?:placeholder|title|aria-label|alt)="([^"]*)"/
      |> Regex.scan(html)
      |> Enum.map_join(" ", &List.last/1)

    Regex.replace(~r/<[^>]*>/, html, " ") <> " " <> attrs
  end

  describe "the project's Task library flag" do
    alias PhoenixKitProjects.Features

    test "off: no library tab, no checkbox, and a forged pick or promote is refused",
         %{conn: conn, project: p} do
      _ = fixture_task(%{"title" => "In the library"})
      {:ok, p} = Features.set_flags(p, %{"library" => false})
      {view, html} = new_form_html(conn, p)

      refute html =~ ~s(phx-value-tab="existing")
      refute html =~ "Add to the task library"
      assert html =~ ~s(name="task[title]")

      # A stale/forged tab switch stays on Create new.
      html = render_click(view, "set_task_mode", %{"tab" => "existing"})
      refute html =~ ~s(name="assignment[task_uuid]")

      title = "Checklist-#{System.unique_integer([:positive])}"

      # Smuggled params: neither the library pick nor "add to library" land.
      render_submit(view, "save", %{
        "assignment" => %{"status" => "todo"},
        "task_mode" => "existing",
        "add_to_library" => "true",
        "task" => %{"title" => title}
      })

      [task] = Enum.filter(Projects.list_tasks(ad_hoc: :all), &(&1.title == title))
      assert task.ad_hoc
    end

    test "the Simple checklist preset turns it off; Team project keeps it on" do
      p = fixture_project()
      assert Features.gates(p).library

      {:ok, p} = Features.apply_preset(p, "simple")
      refute Features.gates(p).library

      {:ok, p} = Features.apply_preset(p, "full")
      assert Features.gates(p).library
    end
  end

  test "the new task's title is translatable; its translations merge with the description's",
       %{conn: conn, project: p} do
    {view, _} = new_form_html(conn, p)
    title = "Titled-#{System.unique_integer([:positive])}"

    # Raw params — the secondary-language inputs only render with the
    # workspace's multilang on, but the save path is the same.
    render_submit(view, "save", %{
      "assignment" => %{
        "status" => "todo",
        "description" => "Primary text",
        "translations" => %{"et" => %{"description" => "Eesti kirjeldus"}}
      },
      "task_mode" => "new",
      "task" => %{
        "title" => title,
        "translations" => %{"et" => %{"title" => "Eesti pealkiri"}, "fr" => %{"title" => ""}}
      }
    })

    [task] = Enum.filter(Projects.list_tasks(ad_hoc: :all), &(&1.title == title))

    assert task.translations["et"] == %{
             "title" => "Eesti pealkiri",
             "description" => "Eesti kirjeldus"
           }

    refute Map.has_key?(task.translations, "fr")
    # Off by default: a one-off, out of the library.
    assert task.ad_hoc
  end
end
