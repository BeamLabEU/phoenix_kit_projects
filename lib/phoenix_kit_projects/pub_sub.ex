defmodule PhoenixKitProjects.PubSub do
  @moduledoc """
  Real-time updates for the projects module, backed by
  `PhoenixKit.PubSub.Manager`.

  ## Topics

    * `"projects:all"` — any project/template/task/assignment mutation
    * `"projects:tasks"` — task library mutations
    * `"projects:templates"` — template project mutations
    * `"projects:project:<uuid>"` — updates scoped to one project
    * `"projects:popup:<socket id>"` — a router-mounted project page's
      private host topic for the forms it opens as frames over itself
      (`topic_popup/1`); UI-intent verbs only, never content verbs
    * `"projects:done:<user uuid>"` — one person's own held Dones
      (`QuickDone`): held, taken back, written

  ## Events

  Messages are `{:projects, event_atom, payload_map}` tuples.

  ## Tenant scoping (deferred)

  Topics are global today. PhoenixKit core does not currently expose
  a per-tenant `Scope.organization_id` or equivalent, and no other
  feature module (`locations`, `staff`, `sync`, …) does multi-tenant
  PubSub partitioning either — so this is a framework-wide gap, not
  a projects-specific one.

  When core grows tenant scoping, the right shape here is to thread
  the org/tenant key into every topic
  (`"projects:org:<org_id>:all"`, etc.) and have `subscribe/1` raise
  if the scope is missing. Until then, the `:project:<uuid>` topic
  is the only one safe against cross-tenant fan-out (you need the
  UUID to subscribe), and the `:all` / `:tasks` / `:templates`
  topics deliberately broadcast across all subscribers.
  """

  alias PhoenixKit.PubSub.Manager

  @doc """
  The private host topic of one router-mounted project page: the forms it
  opens as frames over itself emit their UI-intent verbs here. Per socket,
  so two tabs of one project never cross.
  """
  @spec topic_popup(String.t()) :: String.t()
  def topic_popup(socket_id) when is_binary(socket_id), do: "projects:popup:#{socket_id}"

  @doc "Topic for any project, template, task, or assignment mutation."
  @spec topic_all() :: String.t()
  def topic_all, do: "projects:all"
  @doc "Topic for task-library mutations."
  @spec topic_tasks() :: String.t()
  def topic_tasks, do: "projects:tasks"
  @doc "Topic for template-project mutations."
  @spec topic_templates() :: String.t()
  def topic_templates, do: "projects:templates"
  @doc "Topic scoped to a single project."
  @spec topic_project(binary()) :: String.t()
  def topic_project(uuid), do: "projects:project:#{uuid}"

  @doc "Topic of one person's held Dones (`PhoenixKitProjects.QuickDone`)."
  @spec topic_done(binary()) :: String.t()
  def topic_done(user_uuid), do: "projects:done:#{user_uuid}"

  @doc "Says on `topic_done/1` what became of the person's Done of a task."
  @spec broadcast_done(binary(), map()) :: :ok | {:error, term()}
  def broadcast_done(user_uuid, payload) when is_binary(user_uuid) and is_map(payload),
    do: send_msg(topic_done(user_uuid), {:projects, :quick_done, payload})

  @deferred :projects_pubsub_after_commit

  @doc """
  Runs `fun` in one transaction and holds every broadcast made inside it
  until the transaction commits; a rollback drops them, so no page reloads
  for a change that never happened, nor before the change is visible.
  `fun` returns `{:ok, value}` or `{:error, reason}` (which rolls back);
  the answer is the transaction's. Inside another `after_commit/1` it
  joins the outer one. It must be the outermost transaction otherwise:
  inside a plain `Repo.transaction` (or `Outline.with_project_lock/2`) its
  commit is only a savepoint's, and it would announce a change the outer
  transaction can still roll back.
  """
  @spec after_commit((-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def after_commit(fun) when is_function(fun, 0) do
    repo = PhoenixKit.RepoHelper.repo()
    outer = Process.get(@deferred)
    Process.put(@deferred, [])

    result =
      try do
        repo.transaction(fn ->
          case fun.() do
            {:ok, value} -> value
            {:error, reason} -> repo.rollback(reason)
          end
        end)
      catch
        kind, reason ->
          restore_deferred(outer)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    held = Process.get(@deferred, [])
    restore_deferred(outer)

    cond do
      not match?({:ok, _}, result) ->
        :ok

      is_list(outer) ->
        Process.put(@deferred, held ++ outer)

      true ->
        held
        |> Enum.reverse()
        |> Enum.uniq()
        |> Enum.each(fn {t, m} -> Manager.broadcast(t, m) end)
    end

    result
  end

  defp restore_deferred(nil), do: Process.delete(@deferred)
  defp restore_deferred(outer), do: Process.put(@deferred, outer)

  defp send_msg(topic, msg) do
    case Process.get(@deferred) do
      held when is_list(held) ->
        Process.put(@deferred, [{topic, msg} | held])
        :ok

      _ ->
        Manager.broadcast(topic, msg)
    end
  end

  @doc "Subscribes the calling process to the given PubSub topic."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(topic), do: Manager.subscribe(topic)

  @doc "Unsubscribes the calling process from the given PubSub topic."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(topic), do: Manager.unsubscribe(topic)

  @doc "Broadcasts a project event. Templates also fan out to the templates topic."
  @spec broadcast_project(atom(), map()) :: :ok | {:error, term()}
  def broadcast_project(event, %{uuid: uuid, is_template: true} = payload) do
    msg = {:projects, event, payload}
    send_msg(topic_all(), msg)
    send_msg(topic_templates(), msg)
    send_msg(topic_project(uuid), msg)
  end

  def broadcast_project(event, %{uuid: uuid} = payload) do
    msg = {:projects, event, payload}
    send_msg(topic_all(), msg)
    send_msg(topic_project(uuid), msg)
  end

  @doc """
  Broadcasts on ONE project's topic only — for news that concerns the pages
  of that project (its History tab) and nobody listening to `projects:all`
  (the dashboards reload on everything there).
  """
  @spec broadcast_to_project(binary(), atom(), map()) :: :ok | {:error, term()}
  def broadcast_to_project(project_uuid, event, payload) when is_binary(project_uuid),
    do: send_msg(topic_project(project_uuid), {:projects, event, payload})

  @doc "Broadcasts a task-library event to the all-projects and tasks topics."
  @spec broadcast_task(atom(), map()) :: :ok | {:error, term()}
  def broadcast_task(event, %{uuid: _uuid} = payload) do
    msg = {:projects, event, payload}
    send_msg(topic_all(), msg)
    send_msg(topic_tasks(), msg)
  end

  @doc "Broadcasts an assignment event to the all-projects and the parent project's topic."
  @spec broadcast_assignment(atom(), map()) :: :ok | {:error, term()}
  def broadcast_assignment(event, %{project_uuid: project_uuid} = payload) do
    msg = {:projects, event, payload}
    send_msg(topic_all(), msg)
    send_msg(topic_project(project_uuid), msg)
  end

  @doc "Broadcasts a dependency event to the all-projects and the parent project's topic."
  @spec broadcast_dependency(atom(), map()) :: :ok | {:error, term()}
  def broadcast_dependency(event, %{project_uuid: project_uuid} = payload) do
    msg = {:projects, event, payload}
    send_msg(topic_all(), msg)
    send_msg(topic_project(project_uuid), msg)
  end

  @doc """
  Broadcasts an emit-mode UI-intent event to a host-supplied topic.

  Used by `PhoenixKitProjects.Web.Helpers` when an embedded LV is in
  emit mode (`session["mode"] = "emit"`). The host topic is registered
  by whoever mounts `PhoenixKitProjects.Web.PopupHostLive` (or any
  custom host that subscribes directly). Unlike the other broadcast
  helpers in this module, the topic is NOT one of the canonical
  `projects:*` namespaces — it's caller-supplied and opaque to us.

  UI-intent verbs (`:opened` / `:closed` / `:saved` / `:deleted`, and
  `:dirty` — `%{frame_ref:, dirty: boolean}`, a form telling its host
  whether it holds unsaved input, so the host's frame can refuse a
  careless close) are deliberately distinct from the content verbs above
  (`:project_created` etc.) so `handle_info` clauses subscribed to
  the canonical topics never collide with handlers subscribed to a
  host topic.
  """
  @spec broadcast_embed(String.t(), atom(), map()) :: :ok
  def broadcast_embed(topic, event, payload)
      when is_binary(topic) and is_atom(event) and is_map(payload) do
    Manager.broadcast(topic, {:projects, event, payload})
  end
end
