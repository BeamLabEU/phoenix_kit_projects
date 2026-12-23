defmodule PhoenixKitProjects.Web.TemplateRouteTest do
  @moduledoc """
  A route copied from a template, walked to its end. The copy is the module's
  own: block rows are born "can be started", steps "waiting", and no status
  is set by hand. Under `assignee_access` the turn enters each block as it
  becomes ready.

      Contract     survey → sign
      Measurement  [Site: visit] → drawing
      Assembly     fit
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{ApiKeys, Members, Projects}
  alias PhoenixKitProjects.Test.Repo

  @steps ~w(survey sign visit drawing fit)

  defp workers do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")

    Map.new(@steps, fn step ->
      user = user!(step)
      {step, %{user: user, person: person!(user)}}
    end)
  end

  defp step!(project, step, who),
    do: task!(project, step, [{"person", who[step].person.uuid}])

  defp after!(row, before) do
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    row
  end

  defp block!(parent, name) do
    {child, link} = subproject!(parent, name)
    {child, Projects.get_assignment(link.uuid)}
  end

  defp copy!(template) do
    {:ok, project} =
      Projects.create_project_from_template(template.uuid, %{
        "name" => "Order #{uniq()}",
        "start_mode" => "immediate"
      })

    Projects.get_project(project.uuid)
  end

  defp tree(project) do
    project.uuid
    |> Projects.list_assignments()
    |> Enum.flat_map(fn
      %{child_project_uuid: nil} = row ->
        [{row.task.title, row}]

      link ->
        child = Projects.get_project(link.child_project_uuid)
        [{String.replace(child.name, ~r/ \d+$/, ""), link} | tree(child)]
    end)
  end

  defp route(flag) do
    who = workers()
    template = fixture_template()

    if flag do
      flag!(template)
      passing!(template)
    end

    {contract, contract_link} = block!(template, "Contract")
    survey = step!(contract, "survey", who)
    step!(contract, "sign", who) |> after!(survey)

    {measurement, measurement_link} = block!(template, "Measurement")
    {site, site_link} = block!(measurement, "Site")
    step!(site, "visit", who)
    step!(measurement, "drawing", who) |> after!(site_link)
    after!(measurement_link, contract_link)

    {assembly, assembly_link} = block!(template, "Assembly")
    step!(assembly, "fit", who)
    after!(assembly_link, measurement_link)

    project = copy!(template)
    rows = Map.new(tree(project))
    Repo.delete_all(PhoenixKit.Activity.Entry)
    %{who: who, project: project, rows: rows}
  end

  defp statuses(ctx),
    do: Map.new(@steps, &{&1, Projects.get_assignment(ctx.rows[&1].uuid).status})

  # The steps whose people have been told "your turn", once per notice.
  defp told(ctx) do
    by_user = Map.new(ctx.who, fn {step, %{user: user}} -> {user.uuid, step} end)

    from(e in PhoenixKit.Activity.Entry,
      where: e.action == "projects.assignment_ready",
      select: e.target_uuid
    )
    |> Repo.all()
    |> Enum.map(&by_user[&1])
    |> Enum.sort()
  end

  # Done on the step's own page, the dialogs confirmed as they come.
  defp done(conn, ctx, step, scope) do
    row = Projects.get_assignment(ctx.rows[step].uuid)
    {:ok, lv, _} = conn |> put_test_scope(scope) |> live("/en/admin/projects/#{row.project_uuid}")

    render_click(lv, "complete", %{"uuid" => row.uuid})
    render_submit(lv, "next_up_confirm", %{"uuid" => row.uuid})

    for {_name, link} <- ctx.rows, link.child_project_uuid == row.project_uuid do
      if has_element?(lv, "[id^=next-up-form-] input[value='#{link.uuid}']"),
        do: render_submit(lv, "next_up_confirm", %{"uuid" => link.uuid})
    end
  end

  defp as_worker(ctx, step), do: worker_scope(ctx.who[step].user)

  defp open(ctx), do: for({step, status} <- statuses(ctx), status == "todo", do: step)

  test "the copy is born as the module makes it" do
    ctx = route(true)

    assert Enum.uniq(Map.values(statuses(ctx))) == ["waiting"]

    for block <- ~w(Contract Measurement Assembly Site),
        do: assert(ctx.rows[block].status == "todo")
  end

  test "the workers walk it: after each Done the right step is open and told", %{conn: conn} do
    ctx = route(true)

    for {step, open, told} <- [
          {"survey", ["sign"], ["sign"]},
          {"sign", ["visit"], ["sign", "visit"]},
          {"visit", ["drawing"], ["drawing", "sign", "visit"]},
          {"drawing", ["fit"], ["drawing", "fit", "sign", "visit"]},
          {"fit", [], ["drawing", "fit", "sign", "visit"]}
        ] do
      done(conn, ctx, step, as_worker(ctx, step))

      assert {step, statuses(ctx)[step]} == {step, "done"}
      assert {step, open(ctx)} == {step, open}
      assert {step, told(ctx)} == {step, told}
    end

    assert Projects.get_project(ctx.project.uuid).completed_at
  end

  test "a manager's Done on the last step opens the next block", %{conn: conn} do
    ctx = route(true)
    boss = user!("boss")
    contract = ctx.rows["Contract"].child_project_uuid
    {:ok, _} = Members.add_member(Projects.get_project(contract), boss.uuid, role: "manager")
    scope = worker_scope(boss)

    done(conn, ctx, "survey", scope)
    assert statuses(ctx)["visit"] == "waiting"
    done(conn, ctx, "sign", scope)

    assert statuses(ctx)["visit"] == "todo"
    assert "visit" in told(ctx)
  end

  test "a Done through the API on the last step opens the next block", %{conn: conn} do
    ctx = route(true)
    boss = PhoenixKitProjects.Test.Access.grant_projects!(user!("boss"))
    contract = Projects.get_project(ctx.rows["Contract"].child_project_uuid)

    {:ok, _key, token} =
      ApiKeys.create(
        contract,
        %{"name" => "Runner", "role" => "member", "scopes" => ["tasks:read", "status:write"]},
        actor_uuid: boss.uuid
      )

    for step <- ~w(survey sign) do
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("content-type", "application/json")
      |> post("/api/projects/v1/tasks/#{ctx.rows[step].uuid}/complete", "{}")
      |> json_response(200)
    end

    assert statuses(ctx)["visit"] == "todo"
    # The API has no dialog: the step inside the block is passed on too.
    assert told(ctx) == ["sign", "visit"]
  end

  # As the pages and the API do it: the row, then what rolls up from it.
  defp finish!(row) do
    row = Projects.get_assignment(row.uuid)
    {:ok, _} = Projects.complete_assignment(row, nil)
    Projects.recompute_project_completion(row.project_uuid)
  end

  defp reopen!(row) do
    row = Projects.get_assignment(row.uuid)
    {:ok, _} = Projects.reopen_assignment(row)
    Projects.recompute_project_completion(row.project_uuid)
  end

  test "a block with two predecessors opens after the second, and only once" do
    who = workers()
    template = fixture_template()
    flag!(template)
    passing!(template)

    {one, one_link} = block!(template, "One")
    step!(one, "survey", who)
    {two, two_link} = block!(template, "Two")
    step!(two, "sign", who)
    {both, both_link} = block!(template, "Both")
    step!(both, "visit", who)
    step!(both, "drawing", who)
    both_link |> after!(one_link) |> after!(two_link)

    project = copy!(template)
    ctx = %{who: who, project: project, rows: Map.new(tree(project))}
    Repo.delete_all(PhoenixKit.Activity.Entry)
    status = &Projects.get_assignment(ctx.rows[&1].uuid).status

    finish!(ctx.rows["survey"])
    assert status.("visit") == "waiting"
    assert told(ctx) == []

    finish!(ctx.rows["sign"])
    assert {status.("visit"), status.("drawing")} == {"todo", "todo"}
    assert told(ctx) == ["drawing", "visit"]

    finish!(ctx.rows["visit"])
    reopen!(ctx.rows["sign"])
    finish!(ctx.rows["sign"])

    assert {status.("visit"), status.("drawing")} == {"done", "todo"}
    # The open step is told it can go on as a ready row always is; the one
    # already done is told nothing.
    assert Enum.count(told(ctx), &(&1 == "visit")) == 1
    assert Enum.count(told(ctx), &(&1 == "drawing")) == 1
  end

  test "without the flag the blocks stay as they were copied" do
    ctx = route(false)

    finish!(ctx.rows["survey"])
    finish!(ctx.rows["sign"])

    assert statuses(ctx)["visit"] == "waiting"
    assert statuses(ctx)["drawing"] == "waiting"
    assert told(ctx) == []
  end
end
