defmodule PhoenixKitProjects.Web.Api.BriefingController do
  @moduledoc """
  `GET /briefing` — what an agent needs to pick a project up in one read:
  the project (its completion mode, whether it is caught up, what an agent
  may do here), the open top-level tasks (each with how many of the tasks
  under it are done) with the direction a person set, the last
  outcome, the latest agent note's summary and next steps, who started
  them, what they wait on, the sub-projects in one line each, and the
  project's own notes since a moment. Bounded: the open tasks are capped
  and the answer says when it was cut.
  """

  use Phoenix.Controller, formats: [:json]

  alias PhoenixKitProjects.{ApiKeys, Extensions, Labels, ProjectEvents, Projects, TaskNotes}
  alias PhoenixKitProjects.Outline.Api, as: OutlineApi
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  alias PhoenixKitProjects.Web.Api.{
    Assignee,
    EventsController,
    ExtController,
    Json,
    NotesController
  }

  @max_tasks 50
  @max_notes 20
  @priority_rank %{"urgent" => 0, "high" => 1, "normal" => 2, "low" => 3}

  def show(conn, params) do
    with {:ok, conn} <- Json.scope_project(conn, params),
         {:ok, conn} <- Json.require_scope(conn, "tasks:read"),
         {:ok, conn} <- Json.require_feature(conn, :tasks),
         {:ok, conn} <- Json.require_action(conn, :view) do
      project = conn.assigns.pk_project
      since = NotesController.parse_since(params["since"])
      limit = limit(params["limit"])

      key = conn.assigns.pk_api_key

      all =
        project.uuid
        |> Projects.list_assignments()
        |> Json.prime_rows()
        |> Enum.filter(&Json.visible_row?/1)

      outline = OutlineApi.info(project.uuid)
      {done, open_any} = Enum.split_with(all, &(&1.status == "done"))

      # What to do next, in order: what this key already has in hand, what
      # is ready, what waits on someone — priority then position inside
      # each; done today last, as a tail of ids and titles.
      #
      # Ready and waiting are the TOP-LEVEL tasks: a task with thirty tasks
      # under it is one line carrying `subtasks: {done, total}`, not thirty
      # that push everything else past the cap. What the key has in hand is
      # listed wherever it sits.
      mine =
        Enum.filter(
          open_any,
          &(&1.status == "in_progress" and &1.started_by_key_uuid == key.uuid)
        )

      open = Enum.filter(open_any, &(Map.get(outline.depths, &1.uuid, 0) == 0 or &1 in mine))
      # Idle (status `waiting`, nobody asked yet) or waiting on someone.
      waiting =
        Enum.filter(
          open,
          &((&1.status == "waiting" or is_binary(&1.waiting_on)) and &1 not in mine)
        )

      ready = Enum.reject(open, &(&1 in mine or &1 in waiting))

      ordered =
        Enum.sort_by(mine, &rank/1) ++
          Enum.sort_by(ready, &rank/1) ++ Enum.sort_by(waiting, &rank/1)

      shown = Enum.take(ordered, limit)

      labels = Labels.labels_for_assignments(Enum.map(shown, & &1.uuid))
      me = Assignee.person_uuid(key)
      # Who holds each row, for the count and the rows: one read for the lot.
      held = Assignee.held_keys_by(open)

      latest = latest_notes(shown)

      briefs =
        Enum.map(
          shown,
          &brief_task(
            &1,
            labels[&1.uuid] || [],
            assigned_to?(held, &1, me),
            outline,
            Map.get(latest, &1.uuid, %{redirect: nil, agent: nil})
          )
        )

      notes =
        if TaskNotes.available?() and Json.may?("notes:read"),
          do: project.uuid |> TaskNotes.list_for_project(since) |> Enum.take(-@max_notes),
          else: []

      day_ago = DateTime.add(DateTime.utc_now(), -86_400)

      done_today =
        done
        |> Enum.filter(&(&1.completed_at && DateTime.compare(&1.completed_at, day_ago) == :gt))
        |> Enum.sort_by(& &1.completed_at, {:desc, DateTime})
        |> Enum.take(20)
        |> Enum.map(
          &%{
            uuid: &1.uuid,
            title: Assignment.label(&1),
            completed_at: &1.completed_at,
            skipped: &1.skipped
          }
        )

      json(conn, %{
        now: DateTime.utc_now() |> DateTime.truncate(:second),
        since: since,
        project: %{
          uuid: project.uuid,
          name: project.name,
          completion: Project.completion(project),
          caught_up: Projects.caught_up?(project),
          caught_up_since: Projects.caught_up_since(project),
          completed_at: project.completed_at,
          workflow_status: project.current_status_slug,
          agent_policy: Project.agent_policy(project)
        },
        open_total: length(open),
        # every open task at any depth, the ones under the listed tasks included
        open_with_subtasks: length(open_any),
        truncated: length(open) > length(shown),
        counts: %{
          mine: length(mine),
          # open tasks assigned to the person this key acts for
          assigned_to_me: Enum.count(open, &assigned_to?(held, &1, me)),
          ready: length(ready),
          waiting: length(waiting),
          overdue: Enum.count(open, &Assignment.overdue?/1)
        },
        resume: resume(briefs, notes, key),
        tasks: briefs,
        done_today: done_today,
        subprojects: brief_subprojects(project, key),
        project_notes: Enum.map(notes, &brief_note/1),
        client: client_lines(conn, since),
        events: if(Json.may?("events:read"), do: upcoming_events(project), else: [])
      })
    else
      {:halt, conn} -> conn
    end
  end

  # The client's latest interactions — the four calls today an agent would
  # otherwise not learn about — through the extension's provider when the
  # Client extension is on and the key may read it; `since` narrows them.
  # The client usually sits on the parent of the sub-project an agent works
  # in, so the briefing looks at the task's project first, then each
  # ancestor within the key's reach — the same walk a task's link makes.
  defp client_lines(conn, since) do
    %{pk_api_key: key, pk_project: project} = conn.assigns

    case Extensions.api_provider("interactions") do
      %{ext: ext, module: provider} ->
        [project | Enum.reverse(Projects.parent_chain(project.uuid))]
        |> Enum.filter(
          &(ApiKeys.allows?(key, &1.uuid, provider.scopes().read) and
              Extensions.enabled?(&1, ext.key))
        )
        |> Enum.find_value(nil, fn p ->
          case list_interactions(provider, Json.rescope(conn, p), since) do
            # one line each: the bodies are the interaction's own read
            {:ok, %{interactions: rows}} ->
              %{
                project_uuid: p.uuid,
                interactions: Enum.map(rows, &Map.drop(&1, [:body, "body"])),
                # what is planned with the client, soonest first — and what is
                # past its time with no outcome said (`overdue`)
                planned: planned_lines(provider, Json.rescope(conn, p))
              }

            _ ->
              nil
          end
        end)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # The provider is another application's module, reached by name.
  defp list_interactions(provider, conn, since) do
    params = %{"limit" => "5"}
    params = if since, do: Map.put(params, "since", DateTime.to_iso8601(since)), else: params
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(provider, :list, [ExtController.ctx(conn), params])
  end

  # A provider that knows no `status` answers its usual list; only rows
  # that say they are planned are taken.
  defp planned_lines(provider, conn) do
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    case apply(provider, :list, [
           ExtController.ctx(conn),
           %{"status" => "planned", "limit" => "5"}
         ]) do
      {:ok, %{interactions: rows}} ->
        rows
        |> Enum.filter(&(Map.get(&1, :status) == "planned"))
        |> Enum.map(&Map.drop(&1, [:body, "body"]))

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp upcoming_events(project) do
    if Extensions.enabled?(project, "events") do
      project.uuid
      |> ProjectEvents.list_for_project(from: DateTime.utc_now(), limit: 5, cancelled: false)
      |> Enum.map(&EventsController.event_json/1)
    else
      []
    end
  rescue
    _ -> []
  end

  defp rank(a), do: {Map.get(@priority_rank, a.priority, 2), a.position}

  # Where this key left off: its latest note, on a task or on the project —
  # the thing to read first after a context reset.
  defp resume(briefs, project_notes, key) do
    from_tasks =
      briefs
      |> Enum.filter(&(&1.latest_agent_note && &1.latest_agent_note.key == key.uuid))
      |> Enum.map(&Map.put(&1.latest_agent_note, :task_uuid, &1.uuid))

    from_project =
      project_notes
      |> Enum.filter(&((&1.metadata || %{})["api_key"] == key.uuid))
      |> Enum.map(fn n -> n |> brief_note() |> Map.put(:task_uuid, nil) end)

    (from_tasks ++ from_project)
    |> Enum.max_by(& &1.at, DateTime, fn -> nil end)
  end

  # Every child summarised in ONE pass (`project_summaries/1`), not a list
  # of tasks per child; a child that fails to summarise is left out rather
  # than taking the briefing down.
  defp brief_subprojects(project, key) do
    children =
      project.uuid |> Projects.child_projects() |> Enum.filter(&Json.within_reach?(key, &1.uuid))

    summaries =
      children
      |> Projects.project_summaries()
      |> Enum.zip(children)
      |> Map.new(fn {sm, c} -> {c.uuid, sm} end)

    Enum.map(children, fn p ->
      sm = Map.get(summaries, p.uuid) || %{}
      total = Map.get(sm, :total, 0)
      done = Map.get(sm, :done, 0)
      caught_up = Project.ongoing?(p) and total > 0 and done == total

      %{
        uuid: p.uuid,
        name: p.name,
        completion: Project.completion(p),
        caught_up: caught_up,
        completed_at: p.completed_at,
        open_count: total - done
      }
    end)
  rescue
    _ -> []
  end

  defp limit(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} when n > 0 -> min(n, @max_tasks)
      _ -> @max_tasks
    end
  end

  defp limit(_), do: @max_tasks

  # The rows' latest notes in one read, never one per row (codex, 2026-11-26).
  defp latest_notes(rows) do
    if TaskNotes.available?() and Json.may?("notes:read"),
      do: TaskNotes.latest_for_assignments(Enum.map(rows, & &1.uuid)),
      else: %{}
  end

  defp brief_task(%Assignment{} = a, labels, assigned_to_me, outline, latest) do
    place = OutlineApi.place(outline, a)

    agent = latest.agent && latest.agent.metadata

    %{
      uuid: a.uuid,
      ref: Assignment.ref(a),
      kind: if(a.child_project_uuid, do: "subproject", else: "task"),
      title: Assignment.label(a),
      status: a.status,
      priority: a.priority,
      position: a.position,
      parent_task: place.parent_task,
      depth: place.depth,
      subtasks: place.subtasks,
      waiting_on: a.waiting_on,
      origin: a.origin,
      start_date: a.start_date,
      end_date: a.end_date,
      overdue: Assignment.overdue?(a),
      labels: Enum.map(labels, & &1.name),
      interactions: if(Json.may_read_interactions?(), do: Projects.interactions_of(a), else: []),
      assignee: Assignee.to_json(a),
      assignees: Assignee.list_json(a),
      assigned_to_me: assigned_to_me,
      created_by: %{person: a.created_by_uuid, key: a.created_by_key_uuid},
      started_by: %{person: a.started_by_uuid, key: a.started_by_key_uuid},
      direction: latest.redirect && brief_note(latest.redirect),
      last_outcome: agent && agent["outcome"],
      latest_agent_note:
        agent &&
          %{
            uuid: latest.agent.uuid,
            key: agent["api_key"],
            summary: agent["summary"],
            outcome: agent["outcome"],
            next_steps: agent["next_steps"],
            at: latest.agent.inserted_at
          },
      updated_at: a.updated_at
    }
  end

  defp brief_note(note) do
    m = note.metadata || %{}

    %{
      uuid: note.uuid,
      kind: m["kind"] || "note",
      key: m["api_key"],
      summary: m["summary"] || String.slice(note.content || "", 0, 240),
      outcome: m["outcome"],
      next_steps: m["next_steps"],
      at: note.inserted_at
    }
  end

  # The key's person among the row's assignees (V29: several; a sub-project
  # row's are its child project's — codex review).
  defp assigned_to?(held, %{uuid: uuid}, me) when is_binary(me),
    do: {"person", me} in Map.get(held, uuid, [])

  defp assigned_to?(_held, _row, _me), do: false
end
