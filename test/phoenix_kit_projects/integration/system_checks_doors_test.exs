defmodule PhoenixKitProjects.Integration.SystemChecksDoorsTest do
  @moduledoc """
  The doors of the system's conditions: where a person (or the API) moves a
  task forward, the application is asked first — outside the write's
  transaction — and the move is judged on what it said; the pages ask in
  the background; and what a refusal says of a condition the system answers.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{ApiKeys, CheckCatalog, Checks, Gate, Projects, SystemChecks}
  alias PhoenixKitProjects.Schemas.AssignmentCheck
  alias PhoenixKitProjects.Test.FakeCheckProvider
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.{AssignmentViewLive, GateHints}

  @base "/api/projects/v1"

  setup %{conn: conn} do
    FakeCheckProvider.install()

    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    %{conn: put_test_scope(conn, fake_scope([])), project: project}
  end

  defp item(phase, mode \\ "system", params \\ %{"percent" => 50}),
    do: %{
      "phase" => phase,
      "title" => "Paid",
      "mode" => mode,
      "check_key" => "host.paid",
      "params" => params
    }

  defp task!(project, checks, title \\ "Measure") do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => "todo"},
        checks: checks,
        system_rights?: true
      )

    a
  end

  defp check_of(a), do: hd(Checks.list(a.uuid))
  defp reload(check), do: Repo.get!(AssignmentCheck, check.uuid)
  defp fresh(a), do: Projects.get_assignment(a.uuid)
  defp status(a), do: fresh(a).status
  defp show(ctx), do: live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}")
  defp dialog(ctx), do: "#project-next-up-#{ctx.project.uuid}"

  defp flush_asked do
    receive do
      {:asked, _} -> flush_asked()
    after
      0 -> :ok
    end
  end

  describe "the status door" do
    test "Start: the application is asked, the tick is written, the move goes through", ctx do
      a = task!(ctx.project, [item("start")])
      assert [_] = Gate.transition_refusals(ctx.project.uuid, fresh(a), "in_progress")

      assert {:ok, %{status: "in_progress"}} =
               Projects.update_assignment_status(fresh(a), %{"status" => "in_progress"})

      assert_receive {:asked, [%{key: "host.paid", params: %{"percent" => 50}}]}
      assert %{checked_by_system: true, checked_at: %DateTime{}} = reload(check_of(a))
    end

    test "a no is refused with the host's code, and the code is stored", ctx do
      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      a = task!(ctx.project, [item("start")])

      assert {:error, {:refused, [%{kind: :check, hint_code: "awaiting"} = reason]}} =
               Projects.update_assignment_status(fresh(a), %{"status" => "in_progress"})

      assert reason.check_state == :enabled
      assert status(a) == "todo"
      assert reload(check_of(a)).system_hint == "awaiting"
    end

    test "Done asks both phases once; a finish-phase condition is judged on its fresh answer",
         ctx do
      a = task!(ctx.project, [item("start"), item("finish")])

      assert {:ok, %{status: "done"}} =
               Projects.update_assignment_status(fresh(a), %{"status" => "done"})

      assert_receive {:asked, questions}
      assert length(questions) == 1
      assert Enum.all?(Checks.list(a.uuid), &reload(&1).checked_by_system)
    end

    test "the tasks closed with it and the tasks above it are asked too", ctx do
      parent = task!(ctx.project, [item("finish", "system", %{"percent" => 10})], "Parent")
      child = task!(ctx.project, [item("finish", "system", %{"percent" => 20})], "Child")
      {:ok, _} = PhoenixKitProjects.Outline.move(fresh(child), parent.uuid, :last)

      assert {:ok, _} = Projects.update_assignment_status(fresh(child), %{"status" => "done"})
      assert_receive {:asked, questions}
      assert Enum.sort(Enum.map(questions, & &1.params["percent"])) == [10, 20]
    end

    test "Done on a parent asks for its open children's conditions too (the tasks that close with it)",
         ctx do
      parent = task!(ctx.project, [], "Parent")
      child = task!(ctx.project, [item("finish", "system", %{"percent" => 20})], "Child")
      {:ok, _} = PhoenixKitProjects.Outline.move(fresh(child), parent.uuid, :last)

      assert {:ok, _} = Projects.update_assignment_status(fresh(parent), %{"status" => "done"})
      assert_receive {:asked, [%{params: %{"percent" => 20}}]}
      assert reload(check_of(child)).checked_by_system
    end

    test "a plain forward move in a project with no system condition costs one statement and asks nobody",
         ctx do
      plain = task!(ctx.project, [%{"phase" => "start", "title" => "Plain"}])

      row = fresh(plain)

      statements =
        PhoenixKitProjects.QueryCounter.statements(fn ->
          assert :ok = SystemChecks.before_move(row, "done")
        end)
        |> Enum.reject(&(&1 =~ "phoenix_kit_settings"))

      # The EXISTS over the project; no outline read, no climb, no capture.
      assert [exists] = statements
      assert exists =~ "phoenix_kit_project_assignment_checks"
      refute_received {:asked, _}

      # The twin: with a system condition in the project the set is built and asked.
      system = task!(ctx.project, [item("finish")], "With system")
      {:ok, _} = PhoenixKitProjects.Outline.move(fresh(system), plain.uuid, :last)
      assert :ok = SystemChecks.before_move(fresh(plain), "done")
      assert_receive {:asked, _}
    end

    test "a move that is not forward, or a manual set, asks nobody", ctx do
      manual = task!(ctx.project, [%{"phase" => "start", "title" => "Plain"}])
      assert {:ok, _} = Projects.update_assignment_status(fresh(manual), %{"status" => "waiting"})

      a = task!(ctx.project, [item("start")])
      assert {:ok, _} = Projects.update_assignment_status(fresh(a), %{"status" => "waiting"})
      assert {:ok, _} = Projects.update_assignment_status(fresh(a), %{"status" => "todo"})
      refute_received {:asked, _}
    end

    test "the form's door: a move forward asks, a save that moves nothing does not", ctx do
      a = task!(ctx.project, [item("start")])
      assert {:ok, _} = Projects.update_assignment_form(fresh(a), %{"progress_pct" => 10})
      refute_received {:asked, _}

      assert {:ok, %{status: "in_progress"}} =
               Projects.update_assignment_form(fresh(a), %{"status" => "in_progress"})

      assert_receive {:asked, _}
    end

    test "inside a transaction the host is NOT asked, and the move is judged on the stored tick",
         ctx do
      a = task!(ctx.project, [item("start")])

      assert {:error, {:refused, [%{kind: :check}]}} =
               Repo.transaction(fn ->
                 Projects.update_assignment_status(fresh(a), %{"status" => "in_progress"})
               end)
               |> elem(1)

      refute_received {:asked, _}
      assert status(a) == "todo"
    end

    test "a host that raises, hangs or answers wrongly: the move is refused, the caller lives",
         ctx do
      a = task!(ctx.project, [item("start")])
      FakeCheckProvider.set_fun(fn _ -> raise "down" end)

      capture_log(fn ->
        assert {:error, {:refused, [%{kind: :check, hint_code: "host_unavailable"}]}} =
                 Projects.update_assignment_status(fresh(a), %{"status" => "in_progress"})
      end)

      # What the page shows for a host that did not answer.
      assert reload(check_of(a)).system_hint == "host_unavailable"
      assert status(a) == "todo"
    end

    test "a system_or_manual condition already ticked by a person is left alone", ctx do
      a = task!(ctx.project, [item("start", "system_or_manual")])
      {:ok, _} = Checks.tick(check_of(a).uuid, assignment_uuid: a.uuid)
      assert {:ok, _} = Projects.update_assignment_status(fresh(a), %{"status" => "in_progress"})
      refute_received {:asked, _}
    end
  end

  describe "the project page" do
    test "Done: the dialog opens on a fresh yes; payment withdrawn while it is open: the confirm is refused",
         ctx do
      a = task!(ctx.project, [item("finish")])
      {:ok, view, _} = show(ctx)
      flush_async(view)
      flush_asked()

      render_click(view, "complete", %{"uuid" => a.uuid})
      assert_receive {:asked, _}
      assert has_element?(view, dialog(ctx))
      assert reload(check_of(a)).checked_by_system

      # The dialog stays open for minutes; the payment is reversed meanwhile.
      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      html = render_submit(view, "next_up_confirm", %{"uuid" => a.uuid})

      assert_receive {:asked, _}
      assert html =~ "Paid at least 50 % — Awaiting payment"
      assert status(a) == "todo"
      assert %{checked_at: nil, system_hint: "awaiting"} = reload(check_of(a))
    end

    test "Done on a no says why, in the host's words, and opens no dialog", ctx do
      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      a = task!(ctx.project, [item("finish")])
      {:ok, view, _} = show(ctx)
      flush_async(view)

      html = render_click(view, "complete", %{"uuid" => a.uuid})
      refute has_element?(view, dialog(ctx))
      assert html =~ "First: Paid at least 50 % — Awaiting payment"
      assert status(a) == "todo"
    end

    test "opening the page asks in the background and ticks; a fresh question is not repeated",
         ctx do
      a = task!(ctx.project, [item("start", "system_or_manual")])
      {:ok, view, _} = show(ctx)
      assert_receive {:asked, _}
      flush_async(view)
      assert %{checked_by_system: true} = reload(check_of(a))

      # Within 20 s: not asked again by another opening.
      {:ok, view2, _} = show(ctx)
      flush_async(view2)
      refute_receive {:asked, _}, 100
    end

    test "a refresh of the page in flight does not stop the door from asking, and its late answer is dropped",
         ctx do
      a = task!(ctx.project, [item("start")])
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      FakeCheckProvider.set_fun(fn q ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0 do
          # The page's question: held until the test lets it go, and then a no.
          receive do
            :go -> Map.new(q, &{&1.ref, {:ok, false, "stale"}})
          end
        else
          FakeCheckProvider.yes(q)
        end
      end)

      page =
        Task.async(fn ->
          SystemChecks.refresh([ctx.project.uuid], max_age: 20_000)
        end)

      assert_receive {:asked, _}
      [host] = Task.Supervisor.children(PhoenixKitProjects.AskSupervisor)

      # The door does not wait for it, nor does it take its answer.
      assert {:ok, %{status: "in_progress"}} =
               Projects.update_assignment_status(fresh(a), %{"status" => "in_progress"})

      assert_receive {:asked, _}
      send(host, :go)
      assert {:ok, %{ticks: [], hints: []}} = Task.await(page)
      assert %{checked_by_system: true, system_hint: nil} = reload(check_of(a))
    end

    test "a question that hangs ends though the page that asked is gone", ctx do
      _ = task!(ctx.project, [item("start")])
      FakeCheckProvider.set_fun(fn _q -> Process.sleep(:infinity) end)

      page = spawn(fn -> SystemChecks.refresh([ctx.project.uuid], max_age: 0) end)
      assert_receive {:asked, _}
      [host] = Task.Supervisor.children(PhoenixKitProjects.AskSupervisor)
      ref = Process.monitor(host)
      Process.exit(page, :kill)

      assert_receive {:DOWN, ^ref, :process, ^host, :killed}, 6_000
    end

    test "the slider to 100 asks like Done: the dialog opens on a fresh yes", ctx do
      a = task!(ctx.project, [item("finish")])
      {:ok, view, _} = show(ctx)
      flush_async(view)
      flush_asked()

      render_change(view, "update_progress", %{"uuid" => a.uuid, "progress_pct" => "100"})
      assert_receive {:asked, _}
      assert has_element?(view, dialog(ctx))
    end

    test "an embedded project page asks too", ctx do
      a = task!(ctx.project, [item("start", "system_or_manual")])
      _owner = window_user!("owner")
      member = window_user!("member")
      {:ok, _} = PhoenixKitProjects.Members.add_member(ctx.project, member.uuid, role: "member")

      {:ok, view, _} =
        live_isolated(ctx.conn, PhoenixKitProjects.Web.ProjectShowLive,
          session: %{"id" => ctx.project.uuid, "current_user_uuid" => member.uuid}
        )

      assert_receive {:asked, _}
      flush_async(view)
      assert reload(check_of(a)).checked_by_system
    end

    test "nothing is started when no check is switched on, or for a template", ctx do
      task!(ctx.project, [item("start")])
      for key <- ["host.paid", "host.kind"], do: CheckCatalog.set_enabled(key, false)
      {:ok, view, _} = show(ctx)
      flush_async(view)
      refute_received {:asked, _}

      for key <- ["host.paid", "host.kind"], do: CheckCatalog.set_enabled(key, true)
      template = fixture_template()
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{template.uuid}")
      flush_async(view)
      refute_received {:asked, _}
    end

    test "the task window asks for its own task only, once", ctx do
      a = task!(ctx.project, [item("start")], "Mine")
      _other = task!(ctx.project, [item("start", "system", %{"percent" => 70})], "Other")
      {view, _session} = open_window!(ctx, a)

      assert_receive {:asked, [%{params: %{"percent" => 50}}]}
      flush_async(view)
      refute_receive {:asked, _}, 100
      assert reload(check_of(a)).checked_by_system
    end

    test "the window's Start: asks first and says the refusal in the window", ctx do
      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      a = task!(ctx.project, [item("start")])

      {view, _session} = open_window!(ctx, a, :owner)

      flush_async(view)
      flush_asked()
      render_click(view, "step", %{"step" => "start_task"})
      assert_receive {:asked, _}
      assert has_element?(view, "#view-step-refusal-#{a.uuid}")
    end
  end

  describe "the API" do
    test "transition with an Idempotency-Key asks the host (the checkout is no transaction)",
         %{conn: conn, project: project} do
      a = task!(project, [item("start")])
      {:ok, _key, token} = ApiKeys.create(project, %{"name" => "Runner", "role" => "member"})

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("accept", "application/json")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("idempotency-key", Ecto.UUID.generate())

      assert %{"task" => %{"status" => "in_progress"}} =
               conn
               |> post(
                 "#{@base}/tasks/#{a.uuid}/transition",
                 JSON.encode!(%{status: "in_progress"})
               )
               |> json_response(200)

      assert_receive {:asked, _}
      assert reload(check_of(a)).checked_by_system
    end

    test "a no is a 409 refusal with the code, no text", %{conn: conn, project: project} do
      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      a = task!(project, [item("start")])
      {:ok, _key, token} = ApiKeys.create(project, %{"name" => "Runner", "role" => "member"})

      body =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("accept", "application/json")
        |> put_req_header("content-type", "application/json")
        |> post("#{@base}/tasks/#{a.uuid}/transition", JSON.encode!(%{status: "in_progress"}))
        |> json_response(409)

      assert [%{"hint_code" => "awaiting"}] = body["error"]["details"]["reasons"]
      refute inspect(body) =~ "Awaiting payment"
    end
  end

  describe "clearing the system's tick" do
    setup ctx do
      a = task!(ctx.project, [item("start", "system_or_manual")])
      assert {:ok, %{ticks: [_]}} = SystemChecks.refresh([ctx.project.uuid])
      assert reload(check_of(a)).checked_by_system
      %{a: a}
    end

    test "with the check switched off, the right to settings takes it back (page)", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      {:ok, view, _} = show(ctx)

      render_click(view, "clear_system_tick", %{
        "uuid" => ctx.a.uuid,
        "check_uuid" => check_of(ctx.a).uuid
      })

      assert %{checked_at: nil, checked_by_system: false} = reload(check_of(ctx.a))
    end

    test "with the check still on, nothing is cleared", ctx do
      {:ok, view, _} = show(ctx)

      html =
        render_click(view, "clear_system_tick", %{
          "uuid" => ctx.a.uuid,
          "check_uuid" => check_of(ctx.a).uuid
        })

      assert html =~ "The system ticks this condition"
      assert reload(check_of(ctx.a)).checked_by_system
    end

    test "without the right to settings, nothing is cleared, and it is said", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      conn = put_test_scope(ctx.conn, fake_scope(permissions: ["projects", "projects.admin_all"]))
      {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.project.uuid}")

      html =
        render_click(view, "clear_system_tick", %{
          "uuid" => ctx.a.uuid,
          "check_uuid" => check_of(ctx.a).uuid
        })

      assert html =~ "Only someone who may change the module"
      assert reload(check_of(ctx.a)).checked_by_system
    end

    # The embedded window builds its scope from the session's user alone, and
    # a test database has no role grants, so the allowed path cannot be driven
    # here: the page's handler (above) carries the same two checks.
    test "the window refuses without the right to settings and clears nothing", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      {view, _} = open_window!(ctx, ctx.a, :member)
      render_click(view, "clear_system_tick", %{"check_uuid" => check_of(ctx.a).uuid})
      assert reload(check_of(ctx.a)).checked_by_system
      # The embedded window draws no flash: the refusal is in the window.
      assert has_element?(view, "#view-check-error-#{ctx.a.uuid}", "Only someone who may change")
    end
  end

  describe "what a refusal says of a system condition" do
    setup ctx do
      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      a = task!(ctx.project, [item("start")])
      assert {:ok, _} = SystemChecks.refresh([ctx.project.uuid])
      reasons = Gate.transition_refusals(ctx.project.uuid, fresh(a), "in_progress")
      %{a: a, reasons: reasons}
    end

    test "refusal_text names the condition with the host's text, in the viewer's process",
         %{reasons: reasons} do
      text = Projects.refusal_text(reasons, :unrestricted)
      assert text =~ "First: Paid at least 50 % — Awaiting payment"
      refute text =~ "Tick the conditions"
    end

    test "a text that fails is «did not confirm»; a code with no text too", %{reasons: reasons} do
      for code <- ["boom", "never_heard"] do
        capture_log(fn ->
          text = Projects.refusal_text([%{hd(reasons) | hint_code: code}], :unrestricted)
          assert text =~ "Paid at least 50 % — The check did not confirm"
        end)
      end
    end

    test "no answer yet says it is waited for; switched off, undeclared, unavailable say so",
         %{reasons: [reason]} do
      waiting = %{reason | hint_code: nil}
      assert Projects.refusal_text([waiting], :unrestricted) =~ "Waiting for the system's check"

      for {state, said} <- [
            disabled: "switched off",
            undeclared: "not offered any more",
            unavailable: "not available just now"
          ] do
        assert Projects.refusal_text([%{waiting | check_state: state}], :unrestricted) =~ said
      end
    end

    test "a manual condition says its title only", %{reasons: [reason]} do
      manual = %{reason | mode: "manual", hint_code: nil, check_state: nil}

      assert Projects.refusal_text([manual], :unrestricted) =~
               "Tick the conditions first: Paid at least 50 %"

      refute Projects.refusal_text([manual], :unrestricted) =~ "—"
    end

    test "masking leaves the reasons as they were: no text is put into a reason", %{
      reasons: reasons
    } do
      assert Projects.mask_refusals(reasons, :unrestricted) == reasons
      masked = Projects.mask_refusals(reasons, fn _ -> false end)
      refute inspect(masked) =~ "Awaiting payment"
    end

    test "the caption under a button names it with the text", %{reasons: reasons} do
      assert GateHints.caption(reasons, %{}) =~ "Paid at least 50 % — Awaiting payment"
    end
  end

  describe "the supervisors" do
    test "children/0 is the task supervisors and what holds a Done, named" do
      ids =
        PhoenixKitProjects.children()
        |> Enum.map(&Supervisor.child_spec(&1, []).id)
        |> Enum.sort()

      assert ids == [
               PhoenixKitProjects.AskSupervisor,
               PhoenixKitProjects.DoneSupervisor,
               PhoenixKitProjects.QuickDone,
               PhoenixKitProjects.SignalSupervisor
             ]
    end
  end

  # The task window as a plain member of the project sees it (the first
  # account of a database is made Owner and may open everything: one goes first).
  defp open_window!(ctx, a, who \\ :member) do
    owner = window_user!("owner")
    member = window_user!("member")
    {:ok, _} = PhoenixKitProjects.Members.add_member(ctx.project, member.uuid, role: "member")
    user = if who == :owner, do: owner, else: member

    session = %{
      "project_id" => ctx.project.uuid,
      "id" => a.uuid,
      "current_user_uuid" => user.uuid,
      "mode" => "emit",
      "pubsub_topic" => "doors-#{System.unique_integer([:positive])}",
      "frame_ref" => 1,
      "step_intents" => "1"
    }

    {:ok, view, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
    {view, session}
  end

  defp window_user!(n) do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "doors-#{n}-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    user
  end

  # The page's background question has finished (and what it wrote is read).
  defp flush_async(view), do: render_async(view)
end
