defmodule PhoenixKitProjects.Web.CheckTaskFormTest do
  @moduledoc """
  The «Conditions» section of the library task's form: the defaults held
  until Save, written whole (up to the limit), no ticks, the refusals said.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKitProjects.{Checks, Projects}

  setup %{conn: conn} do
    {:ok, _} = PhoenixKitProjects.Features.set_site_default("conditions", true)
    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp add(view, phase, title),
    do: view |> element("#check-add-form-task-#{phase}") |> render_submit(%{"title" => title})

  defp defaults(task),
    do: Enum.map(Projects.get_task(task.uuid).checks, &{&1["phase"], &1["title"]})

  test "a new library task is made with the list typed", %{conn: conn} do
    {:ok, view, _} = live(conn, "/en/admin/projects/tasks/new")

    assert has_element?(view, "#checks-section-task")
    refute has_element?(view, "[id*=-tick-]")

    add(view, "start", "Keys")
    add(view, "finish", "Paid")

    title = "Lib #{System.unique_integer([:positive])}"
    view |> form("#task-form", task: %{title: title}) |> render_submit()

    task = Enum.find(Projects.list_tasks(), &(&1.title == title))
    assert defaults(task) == [{"start", "Keys"}, {"finish", "Paid"}]
  end

  test "an existing task shows its defaults; a rename and a removal are written by Save",
       %{conn: conn} do
    task =
      fixture_task(%{
        "title" => "Edit #{System.unique_integer([:positive])}",
        "checks" => [c("start", "Keys"), c("start", "Plan"), c("finish", "Paid")]
      })

    {:ok, view, _} = live(conn, "/en/admin/projects/tasks/#{task.uuid}/edit")
    assert has_element?(view, "#check-lists-task-start input[value=Keys]")
    assert has_element?(view, "#check-lists-task-finish input[value=Paid]")

    view |> element("#checks-titles-task") |> render_change(%{"titles" => %{"d0" => "Keys back"}})
    render_click(view, "check_remove", %{"key" => "d1"})
    assert defaults(task) == [{"start", "Keys"}, {"start", "Plan"}, {"finish", "Paid"}]

    view |> form("#task-form", task: %{title: task.title}) |> render_submit()
    assert defaults(task) == [{"start", "Keys back"}, {"finish", "Paid"}]
  end

  test "emptied, the list is saved empty (an emptied list posts nothing)", %{conn: conn} do
    task =
      fixture_task(%{
        "title" => "Empty #{System.unique_integer([:positive])}",
        "checks" => [c("start", "Keys")]
      })

    {:ok, view, _} = live(conn, "/en/admin/projects/tasks/#{task.uuid}/edit")
    render_click(view, "check_remove", %{"key" => "d0"})
    view |> form("#task-form", task: %{title: task.title}) |> render_submit()

    assert defaults(task) == []
  end

  test "a save with the list untouched leaves it as it is", %{conn: conn} do
    task =
      fixture_task(%{
        "title" => "Same #{System.unique_integer([:positive])}",
        "checks" => [c("start", "Keys")]
      })

    {:ok, view, _} = live(conn, "/en/admin/projects/tasks/#{task.uuid}/edit")
    view |> form("#task-form", task: %{title: task.title}) |> render_submit()

    assert defaults(task) == [{"start", "Keys"}]
  end

  test "more than the limit is refused with its reason, nothing is saved", %{conn: conn} do
    task = fixture_task(%{"title" => "Many #{System.unique_integer([:positive])}"})
    {:ok, view, _} = live(conn, "/en/admin/projects/tasks/#{task.uuid}/edit")

    for n <- 1..Checks.limit(), do: add(view, "start", "Condition #{n}")
    html = add(view, "start", "One too many")

    assert html =~ "at most"
    view |> form("#task-form", task: %{title: task.title}) |> render_submit()
    assert length(defaults(task)) == Checks.limit()
  end

  test "a text of more than 200 characters is refused on Save, with its reason", %{conn: conn} do
    task = fixture_task(%{"title" => "Long #{System.unique_integer([:positive])}"})
    {:ok, view, _} = live(conn, "/en/admin/projects/tasks/#{task.uuid}/edit")
    add(view, "start", String.duplicate("x", 201))

    html = view |> form("#task-form", task: %{title: task.title}) |> render_submit()

    assert html =~ "every condition needs a phase and a text"
    assert defaults(task) == []
  end
end
