defmodule PhoenixKitProjects.Web.NewTaskDescriptionTest do
  @moduledoc """
  The description editor of a task not saved yet. The browser's editor (Leaf)
  keeps its own text for as long as its id stays, and writes it back into the
  form: the task before was stored with the next one, and a library task's
  text was in the form but not on the screen. So a text that is not a
  continuation of the one shown gets an editor of its own.
  """
  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Modules.Languages
  alias PhoenixKitProjects.Projects
  alias PhoenixKitProjects.Schemas.Assignment
  alias Plug.Conn.Query

  setup %{conn: conn} do
    scope = fake_scope(user_uuid: embed_user_uuid!())
    {:ok, conn: put_test_scope(conn, scope), project: fixture_project()}
  end

  defp languages do
    {:ok, _} = Languages.enable_system()
    {:ok, _} = Languages.add_language("fr-FR")
    :ok
  end

  defp open(conn, project, query \\ "") do
    {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}/assignments/new#{query}")
    view
  end

  # The editor on the page: its id, and what the form posts for it.
  defp editor(view, base \\ "assignment-description") do
    html = render(view)
    [input] = Regex.run(~r/<input[^>]*data-leaf-sync-input="#{base}--[^"]*"[^>]*>/, html)
    [_, id] = Regex.run(~r/data-leaf-sync-input="([^"]+)"/, input)
    value = with [_, v] <- Regex.run(~r/ value="([^"]*)"/, input), do: v
    {id, value || ""}
  end

  # A language tab, without the wait of the event's debounce.
  defp open_tab(view, lang) do
    send(view.pid, {:__multilang_apply_lang__, lang})
    render(view)
  end

  # What the browser's editor says when its text has changed.
  defp write(view, id, text) do
    send(view.pid, {:leaf_changed, %{editor_id: id, markdown: text, html: ""}})
    render(view)
  end

  defp add(view, title, params \\ %{"then" => "next"}) do
    {_id, description} = editor(view)

    view
    |> form("#assignment-form", assignment: %{status: "todo"}, task: %{title: title})
    |> render_submit(Map.merge(%{"assignment" => %{"description" => description}}, params))
  end

  # The text on the screen: the browser's editor draws the one it was mounted
  # with, and the server's later values do not reach it.
  defp shows?(view, id, text) do
    has_element?(view, ~s([data-editor-id="#{id}"][data-initial-markdown="#{text}"]))
  end

  # The page after a dropped connection: a new process, to which LiveView
  # posts the form as the browser had it.
  defp reconnect(conn, project, view) do
    params = posted(view)
    view = open(conn, project)
    render_change(view, "validate", params)
    view
  end

  defp posted(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#assignment-form input[name]")
    |> Enum.flat_map(fn input ->
      attr = fn name -> input |> LazyHTML.attribute(name) |> List.first() end

      if attr.("type") in ["radio", "checkbox"] and is_nil(attr.("checked")),
        do: [],
        else: [{attr.("name"), attr.("value") || ""}]
    end)
    |> URI.encode_query()
    |> Query.decode()
  end

  defp stored(project, title) do
    a = Enum.find(Projects.list_assignments(project.uuid), &(Assignment.label(&1) == title))
    assert a, "no task #{title}"
    {a.description || a.task.description, a.translations}
  end

  describe "the next task after Add" do
    test "starts with an editor of its own, empty", %{conn: conn, project: p} do
      view = open(conn, p)
      {first, ""} = editor(view)
      write(view, first, "text one")
      assert {^first, "text one"} = editor(view)

      add(view, "One")
      assert {second, ""} = editor(view)
      refute second == first
    end

    test "is stored without the first one's text, which arrives late", %{conn: conn, project: p} do
      view = open(conn, p)
      {first, _} = editor(view)
      write(view, first, "text one")
      add(view, "One")

      write(view, first, "text one")
      add(view, "Two")

      assert {"text one", _} = stored(p, "One")
      assert {nil, _} = stored(p, "Two")
    end

    test "is stored with its own text alone", %{conn: conn, project: p} do
      view = open(conn, p)
      {first, _} = editor(view)
      write(view, first, "text one")
      add(view, "One")

      {second, _} = editor(view)
      write(view, second, "text two")
      write(view, first, "text one")
      add(view, "Two")
      assert {third, ""} = editor(view)
      refute third in [first, second]

      assert {"text two", _} = stored(p, "Two")
    end

    test "the same on a second language", %{conn: conn, project: p} do
      languages()
      view = open(conn, p)
      {first, _} = editor(view)
      write(view, first, "text one")
      open_tab(view, "fr-FR")
      {first_fr, ""} = editor(view)
      write(view, first_fr, "texte un")
      open_tab(view, "en-US")
      add(view, "One")

      write(view, first_fr, "texte un")
      write(view, first, "text one")
      add(view, "Two")
      assert {"text one", %{"fr-FR" => %{"description" => "texte un"}}} = stored(p, "One")
      assert {nil, translations} = stored(p, "Two")
      assert translations in [nil, %{}]

      open_tab(view, "fr-FR")
      {third_fr, ""} = editor(view)
      write(view, third_fr, "texte trois")
      write(view, first_fr, "texte un")
      open_tab(view, "en-US")
      add(view, "Three")
      assert {nil, %{"fr-FR" => %{"description" => "texte trois"}}} = stored(p, "Three")
    end
  end

  describe "a library task picked" do
    setup do
      {:ok, lib} = Projects.create_task(%{"title" => "Lib", "description" => "from the library"})
      {:ok, bare} = Projects.create_task(%{"title" => "Bare"})
      {:ok, lib: lib, bare: bare}
    end

    test "its text gets an editor that shows it", %{conn: conn, project: p, lib: lib, bare: bare} do
      view = open(conn, p)
      {typed, _} = editor(view)
      write(view, typed, "typed before")
      render_click(view, "set_task_mode", %{"tab" => "existing"})
      render_click(view, "library_toggle", %{"uuid" => lib.uuid})

      assert {picked, "from the library"} = editor(view)
      refute picked == typed
      assert shows?(view, picked, "from the library")
      # The editor taken away speaks last: it is not heard.
      write(view, typed, "typed before")
      assert {^picked, "from the library"} = editor(view)

      # Another one instead, without a text.
      render_click(view, "library_toggle", %{"uuid" => lib.uuid})
      render_click(view, "library_toggle", %{"uuid" => bare.uuid})
      assert {other, ""} = editor(view)
      refute other == picked
    end

    test "a form changed in another field keeps the editor", %{conn: conn, project: p, lib: lib} do
      view = open(conn, p)
      render_click(view, "set_task_mode", %{"tab" => "existing"})
      render_click(view, "library_toggle", %{"uuid" => lib.uuid})
      {picked, _} = editor(view)

      view |> form("#assignment-form", assignment: %{status: "todo"}) |> render_change()
      assert {^picked, _} = editor(view)
    end

    test "is stored with its text and what was typed", %{conn: conn, project: p, lib: lib} do
      view = open(conn, p)
      render_click(view, "set_task_mode", %{"tab" => "existing"})
      render_click(view, "library_toggle", %{"uuid" => lib.uuid})
      {picked, _} = editor(view)
      write(view, picked, "from the library, and more")

      view |> form("#assignment-form") |> render_submit()
      assert {"from the library, and more", _} = stored(p, "Lib")
    end

    test "from the title's suggestions, the same", %{conn: conn, project: p, lib: lib} do
      view = open(conn, p)
      {typed, _} = editor(view)
      view |> form("#assignment-form", task: %{title: "Lib"}) |> render_change()

      view
      |> element("#assignment-title-suggestions button[phx-value-uuid='#{lib.uuid}']")
      |> render_click()

      assert {picked, "from the library"} = editor(view)
      refute picked == typed
      assert shows?(view, picked, "from the library")

      view |> form("#assignment-form") |> render_submit()
      assert {"from the library", _} = stored(p, "Lib")
    end

    test "is back after a dropped connection with what was typed",
         %{conn: conn, project: p, lib: lib} do
      view = open(conn, p)
      render_click(view, "set_task_mode", %{"tab" => "existing"})
      render_click(view, "library_toggle", %{"uuid" => lib.uuid})
      {picked, _} = editor(view)
      write(view, picked, "from the library, and more")

      view = reconnect(conn, p, view)
      assert {id, "from the library, and more"} = editor(view)
      assert shows?(view, id, "from the library, and more")

      view |> form("#assignment-form") |> render_submit()
      assert {"from the library, and more", _} = stored(p, "Lib")
    end
  end

  test "a branch unticked under a library task stays unticked after a dropped connection",
       %{conn: conn, project: p} do
    {:ok, lib} = Projects.create_task(%{"title" => "Lib"})
    {:ok, pulled} = Projects.create_task(%{"title" => "Pulled in"})
    {:ok, unticked} = Projects.create_task(%{"title" => "Unticked"})
    {:ok, _} = Projects.add_task_dependency(lib.uuid, pulled.uuid)
    {:ok, _} = Projects.add_task_dependency(lib.uuid, unticked.uuid)

    view = open(conn, p)
    render_click(view, "set_task_mode", %{"tab" => "existing"})
    render_click(view, "library_toggle", %{"uuid" => lib.uuid})
    render_click(view, "toggle_closure_task", %{"uuid" => unticked.uuid})

    view = reconnect(conn, p, view)
    view |> form("#assignment-form") |> render_submit()

    assert ["Lib", "Pulled in"] =
             p.uuid |> Projects.list_assignments() |> Enum.map(&Assignment.label/1) |> Enum.sort()
  end

  test "a refused save keeps the editor and its text", %{conn: conn, project: p} do
    view = open(conn, p)
    {id, _} = editor(view)
    write(view, id, "typed")

    add(view, "")
    assert has_element?(view, "#flash-error")
    assert {^id, "typed"} = editor(view)
  end

  test "the second task is back after a dropped connection", %{conn: conn, project: p} do
    view = open(conn, p)
    {first, _} = editor(view)
    write(view, first, "text one")
    add(view, "One")
    {second, _} = editor(view)
    view |> form("#assignment-form", task: %{title: "Two"}) |> render_change()
    write(view, second, "text two")

    view = reconnect(conn, p, view)
    assert {id, "text two"} = editor(view)
    assert shows?(view, id, "text two")
    assert has_element?(view, "input[name='task[title]'][value='Two']")

    # Its own editor is still heard, and the next task's is a new one.
    write(view, id, "text two, longer")
    add(view, "Two")
    assert {"text two, longer", _} = stored(p, "Two")
    assert {third, ""} = editor(view)
    refute third in [first, second, id]
  end

  test "a number the form never posts is not taken", %{conn: conn, project: p} do
    view = open(conn, p)
    {id, _} = editor(view)

    for n <- ["-1", "x", "1 onclick", "99999999999999999999", %{"a" => "1"}] do
      render_change(view, "validate", %{"assignment" => %{}, "editor_seq" => n})
      assert {^id, _} = editor(view)
    end
  end

  test "a new sub-project hears its own editor and no other", %{conn: conn, project: p} do
    view = open(conn, p, "?kind=subproject")
    {id, ""} = editor(view, "subproject-description")

    write(view, id <> "-9", "somebody else's")
    assert {^id, ""} = editor(view, "subproject-description")
    write(view, id, "its own")
    assert {^id, "its own"} = editor(view, "subproject-description")

    view |> form("#subproject-form", subproject: %{name: "Child"}) |> render_submit()
    child = Enum.find(Projects.list_assignments(p.uuid), & &1.child_project_uuid)
    assert Projects.get_project(child.child_project_uuid).description == "its own"
  end
end
