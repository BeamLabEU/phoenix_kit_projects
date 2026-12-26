defmodule PhoenixKitProjects.ProjectEvents do
  @moduledoc """
  Project events (Step 12): CRUD for the V6 `phoenix_kit_project_events`
  table — the Events extension tab's data layer. Every write logs
  activity, tells the project's members through their notification rules
  (`notify_members/2`) and broadcasts on the project topic.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.Members
  alias PhoenixKitProjects.PubSub
  alias PhoenixKitProjects.Schemas.ProjectEvent

  @doc """
  Events for a project ordered by start. Options: `:from` (`starts_at` at
  or after), `:until` (at or before), `:before` (strictly before — the
  API's `until`), `:limit`, `cancelled: false` (leave out the events
  called off).
  """
  @spec list_for_project(binary(), keyword()) :: [ProjectEvent.t()]
  def list_for_project(project_uuid, opts \\ []) do
    from(e in ProjectEvent,
      where: e.project_uuid == ^project_uuid,
      order_by: [asc: e.starts_at, asc: e.inserted_at]
    )
    |> maybe_bound(:from, Keyword.get(opts, :from))
    |> maybe_bound(:until, Keyword.get(opts, :until))
    |> maybe_bound(:before, Keyword.get(opts, :before))
    |> maybe_live_only(Keyword.get(opts, :cancelled))
    |> maybe_limit(Keyword.get(opts, :limit))
    |> RepoHelper.repo().all()
  rescue
    _ -> []
  end

  @doc "Fetches an event scoped to its project (nil on cross-project uuids)."
  @spec get(binary(), binary()) :: ProjectEvent.t() | nil
  def get(project_uuid, event_uuid) do
    RepoHelper.repo().one(
      from(e in ProjectEvent,
        where: e.uuid == ^event_uuid and e.project_uuid == ^project_uuid
      )
    )
  rescue
    _ -> nil
  end

  @doc "Creates an event for a project. `opts[:actor_uuid]` for the trail."
  @spec create(map(), map(), keyword()) ::
          {:ok, ProjectEvent.t()} | {:error, Ecto.Changeset.t()}
  def create(project, attrs, opts \\ []) do
    actor_uuid = Keyword.get(opts, :actor_uuid)

    %ProjectEvent{}
    |> ProjectEvent.changeset(
      attrs
      |> Map.put(:project_uuid, project.uuid)
      |> Map.put_new(:created_by_uuid, actor_uuid)
    )
    |> RepoHelper.repo().insert()
    |> tap_event("projects.event_created", :project_event_created, actor_uuid)
  end

  @doc "Updates an event."
  @spec update(ProjectEvent.t(), map(), keyword()) ::
          {:ok, ProjectEvent.t()} | {:error, Ecto.Changeset.t()}
  def update(%ProjectEvent{} = event, attrs, opts \\ []) do
    event
    |> ProjectEvent.changeset(attrs)
    |> RepoHelper.repo().update()
    |> tap_event("projects.event_updated", :project_event_updated, Keyword.get(opts, :actor_uuid),
      # A moved event says where it moved FROM: the feed then reads
      # "moved from 13:00 to 14:00", not just "updated".
      moved_from: event.starts_at
    )
  end

  @doc """
  Calls an event off (`cancelled_at`, V31). The row stays — it says the
  day was planned and did not happen — and is logged and announced like
  any change. Calling off an event already called off changes nothing.
  """
  @spec cancel(ProjectEvent.t(), keyword()) ::
          {:ok, ProjectEvent.t()} | {:error, Ecto.Changeset.t()}
  def cancel(event, opts \\ [])

  def cancel(%ProjectEvent{cancelled_at: %DateTime{}} = event, _opts), do: {:ok, event}

  def cancel(%ProjectEvent{} = event, opts) do
    event
    |> Ecto.Changeset.change(cancelled_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> RepoHelper.repo().update()
    |> tap_event(
      "projects.event_cancelled",
      :project_event_updated,
      Keyword.get(opts, :actor_uuid)
    )
  end

  @doc "Puts a called-off event back on. A live event is left as it is."
  @spec restore(ProjectEvent.t(), keyword()) ::
          {:ok, ProjectEvent.t()} | {:error, Ecto.Changeset.t()}
  def restore(event, opts \\ [])

  def restore(%ProjectEvent{cancelled_at: nil} = event, _opts), do: {:ok, event}

  def restore(%ProjectEvent{} = event, opts) do
    event
    |> Ecto.Changeset.change(cancelled_at: nil)
    |> RepoHelper.repo().update()
    |> tap_event(
      "projects.event_restored",
      :project_event_updated,
      Keyword.get(opts, :actor_uuid)
    )
  end

  @doc "Deletes an event."
  @spec delete(ProjectEvent.t(), keyword()) :: :ok | {:error, term()}
  def delete(%ProjectEvent{} = event, opts \\ []) do
    # `stale_error_field`: an event somebody else just deleted (two tabs)
    # is gone, which is what was asked — not a raise into the page.
    case RepoHelper.repo().delete(event, stale_error_field: :uuid) do
      {:ok, deleted} ->
        {:ok, _} =
          tap_event(
            {:ok, deleted},
            "projects.event_deleted",
            :project_event_deleted,
            Keyword.get(opts, :actor_uuid)
          )

        :ok

      {:error, %Ecto.Changeset{errors: [uuid: {_, [stale: true]}]}} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp tap_event(result, action, broadcast, actor_uuid, extra \\ [])

  defp tap_event({:ok, event} = result, action, broadcast, actor_uuid, extra) do
    metadata =
      %{
        "title" => event.title,
        "event_uuid" => event.uuid,
        "starts_at" => DateTime.to_iso8601(event.starts_at)
      }
      |> put_moved_from(Keyword.get(extra, :moved_from), event.starts_at)

    log_result =
      Activity.log(action,
        actor_uuid: actor_uuid,
        resource_type: "project",
        resource_uuid: event.project_uuid,
        metadata: metadata
      )

    notify_members(log_result, event.project_uuid)
    PubSub.broadcast_project(broadcast, %{uuid: event.project_uuid})
    result
  end

  defp tap_event({:error, _} = error, _action, _broadcast, _actor, _extra), do: error

  defp put_moved_from(metadata, %DateTime{} = before, now) do
    if DateTime.compare(before, now) == :eq,
      do: metadata,
      else: Map.put(metadata, "moved_from", DateTime.to_iso8601(before))
  end

  defp put_moved_from(metadata, _before, _now), do: metadata

  # Fan the ONE feed entry out to every project member's notification
  # rules (Max's call: events notify all members). Core's
  # fan_out_from_activity/2 re-routes the committed entry per recipient
  # (prefs, channels, digests, actor self-skip) without extra feed rows.
  defp notify_members({:ok, entry}, project_uuid) do
    recipients =
      project_uuid
      |> Members.list_members()
      |> Enum.map(& &1.user_uuid)

    if recipients != [] do
      PhoenixKit.Notifications.fan_out_from_activity(entry, recipients)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp notify_members(_log_result, _project_uuid), do: :ok

  defp maybe_bound(query, _key, nil), do: query
  defp maybe_bound(query, :from, dt), do: where(query, [e], e.starts_at >= ^dt)
  defp maybe_bound(query, :until, dt), do: where(query, [e], e.starts_at <= ^dt)
  defp maybe_bound(query, :before, dt), do: where(query, [e], e.starts_at < ^dt)

  defp maybe_live_only(query, false), do: where(query, [e], is_nil(e.cancelled_at))
  defp maybe_live_only(query, _), do: query

  defp maybe_limit(query, nil), do: query
  defp maybe_limit(query, n) when is_integer(n) and n > 0, do: limit(query, ^n)
end
