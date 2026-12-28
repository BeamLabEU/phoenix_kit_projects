defmodule PhoenixKitProjects.Web.SystemChecksFormTest do
  @moduledoc """
  The events that touch what the system answers in a condition (`check_mode`,
  `check_pick`, `check_param`) are a right of their own: a person without
  `projects.settings` who sends one anyway changes nothing — the draft stays,
  and what Save writes is checked once more. (The look of the forms is the
  next block's.)
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Checks, Projects}
  alias PhoenixKitProjects.Test.FakeCheckCatalog
  alias PhoenixKitProjects.Web.CheckDraft

  @plain_rights ["projects", "projects.admin_all", "projects.manage_library"]

  setup %{conn: conn} do
    FakeCheckCatalog.use_catalog(%{"host.paid" => :enabled})

    {:ok, user} =
      Auth.register_user(%{
        "email" => "sys-form-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)

    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => "Measure", "ad_hoc" => true},
        %{"status" => "todo"},
        checks: [
          %{"phase" => "start", "title" => "Keys"},
          %{
            "phase" => "finish",
            "title" => "Paid",
            "mode" => "system",
            "check_key" => "host.paid",
            "params" => %{"percent" => 50}
          }
        ],
        system_rights?: true
      )

    [keys, paid] = Checks.list(a.uuid)

    {:ok, conn: conn, user: user, project: project, a: a, keys: keys, paid: paid}
  end

  defp as(ctx, permissions) do
    scope = fake_scope(user_uuid: ctx.user.uuid, permissions: permissions)
    put_test_scope(ctx.conn, scope)
  end

  defp admin(ctx), do: put_test_scope(ctx.conn, fake_scope(user_uuid: ctx.user.uuid))

  defp edit(conn, ctx),
    do: live(conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{ctx.a.uuid}/edit")

  defp save(view), do: view |> form("#assignment-form", assignment: %{}) |> render_submit()

  defp shape(a),
    do: Enum.map(Checks.list(a.uuid), &{&1.title, &1.mode, &1.check_key, &1.params})

  @system_row {"Paid at least 50 %", "system", "host.paid", %{"percent" => 50}}

  # The library task's condition was left on the form, where only the settings
  # right could take it off, and Save was refused.
  test "a task of one's own does not keep the conditions of a library pick", ctx do
    {:ok, _} = PhoenixKitProjects.Features.set_flags(ctx.project, %{"conditions" => true})

    {:ok, library} =
      Projects.create_task(
        %{
          "title" => "Library one",
          "checks" => [
            %{
              "phase" => "finish",
              "title" => "Paid",
              "mode" => "system",
              "check_key" => "host.paid",
              "params" => %{"percent" => 50}
            }
          ]
        },
        system_rights?: true
      )

    {:ok, view, _} =
      live(as(ctx, @plain_rights), "/en/admin/projects/#{ctx.project.uuid}/assignments/new")

    draft = fn -> :sys.get_state(view.pid).socket.assigns.check_draft end

    render_click(view, "set_task_mode", %{"tab" => "existing"})
    render_click(view, "library_toggle", %{"uuid" => library.uuid})
    assert [%{mode: "system"}] = draft.()

    render_click(view, "set_task_mode", %{"tab" => "new"})
    assert draft.() == []
    assert :sys.get_state(view.pid).socket.assigns.library_picked == []
  end

  # What LiveView sends by itself after a dropped connection: every small form
  # as it was. The window asked "Close without saving?" though nobody typed.
  describe "events that change nothing" do
    defp dirty?(view), do: :sys.get_state(view.pid).socket.assigns.dirty?

    defp same_again(view, paid, keys) do
      render_click(view, "check_titles", %{"titles" => %{keys => "Keys"}})
      render_click(view, "check_mode", %{"key" => keys, "mode" => "manual"})
      render_click(view, "check_mode", %{"key" => paid, "mode" => "system"})
      render_click(view, "check_pick", %{"key" => paid, "check_key" => "host.paid"})

      render_click(view, "check_param", %{"key" => paid, "param" => "percent", "value" => "50"})
    end

    test "do not mark the task's form as changed; a real change does", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx)
      same_again(view, ctx.paid.uuid, ctx.keys.uuid)
      refute dirty?(view)

      render_click(view, "check_param", %{
        "key" => ctx.paid.uuid,
        "param" => "percent",
        "value" => "60"
      })

      assert dirty?(view)
    end

    test "nor the library task's", ctx do
      {:ok, task} =
        Projects.create_task(
          %{
            "title" => "Lib",
            "checks" => [
              %{"phase" => "start", "title" => "Keys"},
              %{
                "phase" => "finish",
                "title" => "Paid",
                "mode" => "system",
                "check_key" => "host.paid",
                "params" => %{"percent" => 50}
              }
            ]
          },
          system_rights?: true
        )

      {:ok, view, _} = live(admin(ctx), "/en/admin/projects/tasks/#{task.uuid}/edit")
      same_again(view, "d1", "d0")
      refute dirty?(view)
      # Known by their place in the list: not put back over a newer record.
      for box <- ["input[name='titles[d0]']", "select[name='mode'][form$='-d1']"],
          do: assert(has_element?(view, "li[data-pkp-loose] #{box}"))

      render_click(view, "check_titles", %{"titles" => %{"d0" => "Other keys"}})
      assert dirty?(view)
    end
  end

  describe "after a dropped connection" do
    defp version(conn, ctx) do
      {:ok, _view, html} = edit(conn, ctx)
      [version] = Regex.run(~r/data-pkp-version="([^"]+)"/, html, capture: :all_but_first)
      version
    end

    # LiveView sent them as they were, over what somebody else had saved; the
    # `PkpKeepStack` hook finds them by the part.
    test "LiveView sends none of the small forms by itself", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx)
      {keys, paid} = {ctx.keys.uuid, ctx.paid.uuid}

      for {event, part} <- [
            {"check_titles", "titles"},
            {"check_mode", "mode:#{keys}"},
            {"check_mode", "mode:#{paid}"},
            {"check_pick", "pick:#{paid}"},
            {"check_param", "param:#{paid}:percent"}
          ] do
        assert has_element?(
                 view,
                 "form[phx-change='#{event}'][data-pkp-part='#{part}'][phx-auto-recover='ignore']"
               ),
               part
      end

      refute has_element?(view, "form[phx-change^='check_']:not([phx-auto-recover='ignore'])")
    end

    # A page of its own keeps the box in focus as it was typed: the hook reads
    # here what the server has.
    test "each box says what the server has, a stored condition is known by its own key", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx)
      paid = ctx.paid.uuid

      assert has_element?(view, "fieldset[id^='checks-section-'][phx-hook='PkpCheckBoxes']")
      assert has_element?(view, "input[name='titles[#{ctx.keys.uuid}]'][data-pkp-value='Keys']")
      assert has_element?(view, "form[data-pkp-part='mode:#{paid}'][data-pkp-value='system']")
      assert has_element?(view, "form[data-pkp-part='pick:#{paid}'][data-pkp-value='host.paid']")
      assert has_element?(view, "input[id^='check-param-'][data-pkp-value='50']")
      refute has_element?(view, "[data-pkp-loose]")
    end

    test "somebody's change of a condition makes the record a newer one, a tick does not", ctx do
      conn = admin(ctx)
      before = version(conn, ctx)
      assert version(conn, ctx) == before

      {:ok, _} =
        Checks.tick(ctx.keys.uuid, assignment_uuid: ctx.a.uuid, actor_uuid: ctx.user.uuid)

      assert version(conn, ctx) == before

      {:ok, _} =
        Checks.replace(
          ctx.a,
          [
            %{"uuid" => ctx.keys.uuid, "phase" => "start", "title" => "Keys"},
            %{
              "uuid" => ctx.paid.uuid,
              "phase" => "finish",
              "title" => "Paid",
              "mode" => "system",
              "check_key" => "host.paid",
              "params" => %{"percent" => 80}
            }
          ],
          system_rights?: true
        )

      refute version(conn, ctx) == before
    end
  end

  describe "the task's form, without the settings right" do
    test "a forged event changes nothing, says why, and Save writes the list as it was", ctx do
      {:ok, view, _} = edit(as(ctx, @plain_rights), ctx)

      for {event, params} <- [
            {"check_mode", %{"key" => ctx.paid.uuid, "mode" => "manual"}},
            {"check_pick", %{"key" => ctx.paid.uuid, "check_key" => "host.other"}},
            {"check_param", %{"key" => ctx.paid.uuid, "param" => "percent", "value" => "1"}},
            {"check_mode", %{"key" => ctx.keys.uuid, "mode" => "system"}}
          ] do
        html = render_click(view, event, params)
        assert html =~ "Only someone who may change the module"
      end

      save(view)
      assert shape(ctx.a) == [{"Keys", "manual", nil, %{}}, @system_row]
    end

    test "a system condition is not removed from the draft, the refusal is said at once",
         ctx do
      {:ok, view, _} = edit(as(ctx, @plain_rights), ctx)
      html = render_click(view, "check_remove", %{"key" => ctx.paid.uuid})
      assert html =~ "Only someone who may change the module"

      save(view)
      assert shape(ctx.a) == [{"Keys", "manual", nil, %{}}, @system_row]
    end

    test "the plain edits of the list still go through, the system's condition kept", ctx do
      {:ok, view, _} = edit(as(ctx, @plain_rights), ctx)

      view
      |> element("#checks-titles-#{ctx.a.uuid}")
      |> render_change(%{"titles" => %{ctx.keys.uuid => "Keys back", ctx.paid.uuid => "Hacked"}})

      save(view)
      assert shape(ctx.a) == [{"Keys back", "manual", nil, %{}}, @system_row]
    end
  end

  describe "the task's form, with the settings right" do
    test "check_mode changes the held list and Save writes it, dropping the mark", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx)
      render_click(view, "check_mode", %{"key" => ctx.paid.uuid, "mode" => "manual"})
      save(view)

      assert [{"Keys", "manual", nil, %{}}, {_, "manual", nil, %{}}] = shape(ctx.a)
    end
  end

  describe "the library task's form" do
    setup ctx do
      {:ok, task} =
        Projects.create_task(
          %{
            "title" => "Library",
            "checks" => [
              %{"phase" => "start", "title" => "Keys"},
              %{
                "phase" => "finish",
                "title" => "Paid",
                "mode" => "system",
                "check_key" => "host.paid",
                "params" => %{"percent" => 50}
              }
            ]
          },
          system_rights?: true
        )

      {:ok, Map.put(ctx, :task, task)}
    end

    test "a forged event is refused without the right; Save keeps the defaults", ctx do
      {:ok, view, _} =
        live(as(ctx, @plain_rights), "/en/admin/projects/tasks/#{ctx.task.uuid}/edit")

      html = render_click(view, "check_mode", %{"key" => "d1", "mode" => "manual"})
      assert html =~ "Only someone who may change the module"

      view |> form("#task-form", task: %{title: "Library"}) |> render_submit()

      assert [%{"title" => "Keys"}, %{"mode" => "system", "check_key" => "host.paid"}] =
               Projects.get_task(ctx.task.uuid).checks
    end

    test "with the right the held default can be changed and saved", ctx do
      {:ok, view, _} = live(admin(ctx), "/en/admin/projects/tasks/#{ctx.task.uuid}/edit")
      render_click(view, "check_mode", %{"key" => "d1", "mode" => "system_or_manual"})
      view |> form("#task-form", task: %{title: "Library"}) |> render_submit()

      assert [_, %{"mode" => "system_or_manual", "check_key" => "host.paid"}] =
               Projects.get_task(ctx.task.uuid).checks
    end
  end

  describe "the draft" do
    test "carries what the system answers, round-trips it, and keeps a stored text out of reach",
         ctx do
      draft = CheckDraft.from_checks(Checks.list(ctx.a.uuid))
      [keys, paid] = draft

      assert CheckDraft.items(draft) == [
               %{"phase" => "start", "title" => "Keys", "uuid" => ctx.keys.uuid},
               %{
                 "phase" => "finish",
                 "title" => paid.title,
                 "uuid" => ctx.paid.uuid,
                 "mode" => "system",
                 "check_key" => "host.paid",
                 "params" => %{"percent" => 50}
               }
             ]

      # A text typed over a system condition's is not taken into the draft.
      {:ok, d} =
        CheckDraft.handle(
          "check_titles",
          %{"titles" => %{paid.key => "x", keys.key => "k"}},
          draft
        )

      assert [%{title: "k"}, %{title: title}] = d
      assert title == paid.title

      # A stored system condition made manual says so: not "left as it is".
      {:ok, d} = CheckDraft.handle("check_mode", %{"key" => paid.key, "mode" => "manual"}, draft)
      assert %{"mode" => "manual", "uuid" => _} = List.last(CheckDraft.items(d))
    end
  end
end
