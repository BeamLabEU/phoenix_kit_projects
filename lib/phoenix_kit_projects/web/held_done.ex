defmodule PhoenixKitProjects.Web.HeldDone do
  @moduledoc """
  What the pages say of a held Done (`PhoenixKitProjects.QuickDone`): the
  "Done · Undo" in the place of a step's status, and the words for what became
  of it. The project page and My Projects draw the same.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitProjects.Web.Components.AssignmentStatusBadge,
    only: [assignment_status_badge: 1]

  alias PhoenixKitProjects.{Authz, L10n, People, Projects, QuickDone}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  attr(:a, :map, required: true)
  attr(:id, :string, required: true)

  @doc """
  A Done that is not written yet; Undo sends `undo_done` with the task's uuid.
  Says how long the Undo stays, so nobody wonders when the Done is written.
  """
  def held_done(assigns) do
    assigns = assign(assigns, :seconds, max(div(QuickDone.window_ms() + 999, 1000), 1))

    ~H"""
    <span id={@id} class="inline-flex flex-wrap items-center gap-2" role="status">
      <.assignment_status_badge status="done" subproject={Assignment.subproject?(@a)} />
      <button
        type="button"
        id={"#{@id}-undo"}
        phx-click="undo_done"
        phx-value-uuid={@a.uuid}
        class="btn btn-outline btn-sm max-sm:min-h-11 max-sm:px-4 shrink-0"
      >
        {gettext("Undo")}
      </button>
      <span id={"#{@id}-window"} class="text-xs text-base-content/60">
        {ngettext("%{count} second to undo", "%{count} seconds to undo", @seconds)}
      </span>
    </span>
    """
  end

  @doc """
  What to tell the person who pressed Done of `uuid`, now that it is over:
  `outcome` is what the write returned. `nil` when there is nothing to add: the
  step was closed by another Done of their own (a parent with its subtasks).
  """
  @spec said(binary(), term(), term(), binary() | nil) :: {:info | :error, String.t()} | nil
  def said(_uuid, {:done, result}, scope, _user_uuid) do
    {:info, Enum.join([done_line(result.next, scope) | List.wrap(result.said)], " ")}
  end

  def said(uuid, :already, _scope, user_uuid) do
    case Projects.get_assignment(uuid) do
      %Assignment{status: "done", completed_by_uuid: ^user_uuid} when is_binary(user_uuid) -> nil
      %Assignment{} = a -> {:info, already_text(a)}
      _ -> {:error, changed_text()}
    end
  end

  def said(_uuid, {:refused, message}, _scope, _user_uuid), do: {:error, message}
  def said(_uuid, :changed, _scope, _user_uuid), do: {:error, changed_text()}

  # The write broke off. After the step was closed is not a failed write: the
  # step is done, only what comes next is not known here.
  def said(uuid, _failed, _scope, user_uuid) do
    case Projects.get_assignment(uuid) do
      %Assignment{status: "done", completed_by_uuid: ^user_uuid} when is_binary(user_uuid) ->
        {:info, gettext("Done.")}

      _ ->
        {:error, gettext("Could not update task.")}
    end
  end

  @doc "What an Undo that came too late says; `nil` when nothing is written and nothing will be."
  @spec too_late_text(binary(), binary() | nil) :: String.t() | nil
  def too_late_text(uuid, user_uuid) do
    cond do
      match?(%Assignment{status: "done"}, Projects.get_assignment(uuid)) ->
        gettext("It is done already. Reopen it if that was a mistake.")

      MapSet.member?(QuickDone.held_for(user_uuid), uuid) ->
        gettext("This task is being marked done.")

      true ->
        nil
    end
  end

  @doc "Who closed a task, and when."
  @spec already_text(Assignment.t()) :: String.t()
  def already_text(%Assignment{completed_by_uuid: by, completed_at: at}) do
    case is_binary(by) && People.user_display_names([by])[by] do
      name when is_binary(name) and not is_nil(at) ->
        gettext("Already done by %{name}, %{time}",
          name: name,
          time: L10n.format_month_day_time(at)
        )

      _ ->
        gettext("Already done.")
    end
  end

  @spec changed_text() :: String.t()
  def changed_text, do: gettext("This task changed meanwhile. Have a look and try again.")

  @named_next 3

  # Who is next, among the steps of projects this viewer may open.
  defp done_line(next, scope) do
    steps = next |> Enum.map(&Projects.get_assignment/1) |> Enum.reject(&is_nil/1)

    open =
      for project_uuid <- steps |> Enum.map(& &1.project_uuid) |> Enum.uniq(),
          Authz.can?(scope, Projects.get_project(project_uuid), :view),
          do: project_uuid

    case Enum.filter(steps, &(&1.project_uuid in open)) do
      [] ->
        gettext("Done.")

      named ->
        {first, more} = Enum.split(named, @named_next)
        more = if more == [], do: [], else: ["+#{length(more)}"]

        gettext("Done. Next: %{steps}",
          steps: Enum.join(Enum.map(first, &next_name/1) ++ more, ", ")
        )
    end
  end

  defp next_name(a) do
    title = Assignment.label(a, L10n.current_content_lang())

    case a |> holder() |> People.assignee_name() do
      name when is_binary(name) and name != "" -> "#{title} (#{name})"
      _ -> title
    end
  end

  # Whose a row is: a task's own fields, a sub-project's project's.
  defp holder(%Assignment{child_project: %Project{} = child}), do: child
  defp holder(row), do: row
end
