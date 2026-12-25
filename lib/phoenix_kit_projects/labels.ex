defmodule PhoenixKitProjects.Labels do
  @moduledoc """
  Per-project labels (Phase C): registry CRUD (managed in the project's
  Modules panel) + assignment tagging through the V7 join table. Rides
  the `labels` feature flag at the CALLER layer, like every context here.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.PubSub
  alias PhoenixKitProjects.Schemas.Label

  @join_table "phoenix_kit_project_assignment_labels"

  # Schemaless queries do NOT inherit @schema_prefix (that's a schema
  # attribute) — resolve the SAME prefix source PhoenixKit.SchemaPrefix
  # compiles into every schema, or a prefixed install would hit an
  # unprefixed join table while the Label registry lives under the
  # prefix (panel round, Grok — the house --prefix bug family).
  @prefix Application.compile_env(:phoenix_kit, :prefix)

  @doc "A project's labels, position-then-name ordered."
  @spec list_for_project(binary()) :: [Label.t()]
  def list_for_project(project_uuid) do
    RepoHelper.repo().all(
      from(l in Label,
        where: l.project_uuid == ^project_uuid,
        order_by: [asc: l.position, asc: l.name]
      )
    )
  rescue
    _ -> []
  end

  @doc "Creates a label in a project."
  @spec create(map(), map(), keyword()) :: {:ok, Label.t()} | {:error, Ecto.Changeset.t()}
  def create(project, attrs, opts \\ []) do
    %Label{}
    |> Label.changeset(Map.put(attrs, :project_uuid, project.uuid))
    |> RepoHelper.repo().insert()
    |> tap_label("projects.label_created", project.uuid, opts)
  end

  @doc """
  The label uuids for `names` on a project — existing ones by name (case
  folded), the rest created. Blank names are dropped; at most 20 names.
  """
  @spec ensure_by_names(map(), [String.t()], keyword()) :: [binary()]
  def ensure_by_names(project, names, opts \\ []) when is_list(names) do
    wanted =
      names
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq_by(&String.downcase/1)
      |> Enum.take(20)

    existing = Map.new(list_for_project(project.uuid), &{String.downcase(&1.name), &1.uuid})

    Enum.flat_map(wanted, fn name ->
      case Map.get(existing, String.downcase(name)) do
        nil ->
          case create(project, %{name: name}, opts) do
            {:ok, label} ->
              [label.uuid]

            # the other request won the race: the row is there now
            {:error, _} ->
              project.uuid
              |> list_for_project()
              |> Enum.filter(&(String.downcase(&1.name) == String.downcase(name)))
              |> Enum.map(& &1.uuid)
          end

        uuid ->
          [uuid]
      end
    end)
  end

  @doc "Deletes a label (join rows cascade)."
  @spec delete(Label.t(), keyword()) :: :ok | {:error, term()}
  def delete(%Label{} = label, opts \\ []) do
    # `stale_error_field`: a label somebody else just deleted is gone, which
    # is what was asked — not a raise into the page.
    case RepoHelper.repo().delete(label, stale_error_field: :uuid) do
      {:ok, deleted} ->
        {:ok, _} = tap_label({:ok, deleted}, "projects.label_deleted", label.project_uuid, opts)
        :ok

      {:error, %Ecto.Changeset{errors: [uuid: {_, [stale: true]}]}} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Brings the labels of rows that moved to another project along: each label
  the rows wear from a project they left becomes the destination's label of
  the same name (case folded; created with the same colour when there is
  none), and the rows wear that one instead.

  Left alone, the rows kept showing labels the destination cannot manage,
  and the next label save on a row dropped them without a word
  (`set_assignment_labels/2` keeps only the row's own project's labels).

  For a caller's transaction: it raises rather than answer an error.
  """
  @spec rehome_assignment_labels!([binary()], binary()) :: :ok
  def rehome_assignment_labels!([], _project_uuid), do: :ok

  def rehome_assignment_labels!(assignment_uuids, project_uuid)
      when is_list(assignment_uuids) and is_binary(project_uuid) do
    repo = RepoHelper.repo()

    worn =
      repo.all(
        from(j in @join_table,
          join: l in Label,
          on: l.uuid == j.label_uuid,
          where:
            j.assignment_uuid in type(^assignment_uuids, {:array, Ecto.UUID}) and
              l.project_uuid != ^project_uuid,
          select: {type(j.assignment_uuid, Ecto.UUID), l}
        )
        |> with_prefix()
      )

    if worn != [] do
      foreign = worn |> Enum.map(&elem(&1, 1)) |> Enum.uniq_by(& &1.uuid)
      here = rehomed_labels!(foreign, project_uuid)

      repo.delete_all(
        from(j in @join_table,
          where:
            j.assignment_uuid in type(^assignment_uuids, {:array, Ecto.UUID}) and
              j.label_uuid in type(^Enum.map(foreign, & &1.uuid), {:array, Ecto.UUID})
        )
        |> with_prefix()
      )

      rows =
        worn
        |> Enum.map(fn {assignment_uuid, label} ->
          %{
            assignment_uuid: Ecto.UUID.dump!(assignment_uuid),
            label_uuid: Ecto.UUID.dump!(Map.fetch!(here, label.uuid))
          }
        end)
        |> Enum.uniq()

      repo.insert_all(@join_table, rows, prefix: @prefix, on_conflict: :nothing)
    end

    :ok
  end

  # `%{label uuid in the project left => label uuid in this one}`.
  defp rehomed_labels!(foreign, project_uuid) do
    by_name = Map.new(list_all!(project_uuid), &{String.downcase(&1.name), &1.uuid})

    {map, _by_name} =
      Enum.reduce(foreign, {%{}, by_name}, fn label, {map, by_name} ->
        key = String.downcase(label.name)

        case Map.get(by_name, key) do
          nil ->
            created =
              %Label{}
              |> Label.changeset(%{
                project_uuid: project_uuid,
                name: label.name,
                color: label.color,
                position: label.position
              })
              |> RepoHelper.repo().insert!()

            {Map.put(map, label.uuid, created.uuid), Map.put(by_name, key, created.uuid)}

          uuid ->
            {Map.put(map, label.uuid, uuid), by_name}
        end
      end)

    map
  end

  # `list_for_project/1` answers `[]` when the read fails; inside a
  # transaction that would read as "no labels here" and create doubles.
  defp list_all!(project_uuid) do
    RepoHelper.repo().all(from(l in Label, where: l.project_uuid == ^project_uuid))
  end

  @doc """
  Replaces an assignment's labels with `label_uuids` — whitelisted to the
  ASSIGNMENT'S OWN project's registry (a cross-project label uuid is
  silently dropped, not an error: stale panel state must not block a save).
  """
  @spec set_assignment_labels(map(), [binary()]) :: :ok
  def set_assignment_labels(assignment, label_uuids) when is_list(label_uuids) do
    repo = RepoHelper.repo()

    valid_uuids =
      repo.all(
        from(l in Label,
          where: l.project_uuid == ^assignment.project_uuid and l.uuid in ^label_uuids,
          select: l.uuid
        )
      )

    repo.transaction(fn ->
      repo.delete_all(
        from(j in @join_table,
          where: j.assignment_uuid == type(^assignment.uuid, Ecto.UUID)
        )
        |> with_prefix()
      )

      rows =
        Enum.map(valid_uuids, fn label_uuid ->
          %{
            assignment_uuid: Ecto.UUID.dump!(assignment.uuid),
            label_uuid: Ecto.UUID.dump!(label_uuid)
          }
        end)

      if rows != [], do: repo.insert_all(@join_table, rows, prefix: @prefix)
      :ok
    end)

    :ok
  rescue
    _ -> :ok
  end

  @doc "Label lists per assignment uuid for a displayed set (one query)."
  @spec labels_for_assignments([binary()]) :: %{binary() => [Label.t()]}
  def labels_for_assignments([]), do: %{}

  def labels_for_assignments(uuids) when is_list(uuids) do
    # Schemaless join-table reads: the uuid params must be TYPED and the
    # selected raw key LOADED back to a string uuid, or the map keys would
    # be 16-byte binaries that never match the LV's string uuids.
    RepoHelper.repo().all(
      from(j in @join_table,
        join: l in Label,
        on: l.uuid == j.label_uuid,
        where: j.assignment_uuid in type(^uuids, {:array, Ecto.UUID}),
        order_by: [asc: l.position, asc: l.name],
        select: {type(j.assignment_uuid, Ecto.UUID), l}
      )
      |> with_prefix()
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  rescue
    _ -> %{}
  end

  defp with_prefix(query) do
    if is_binary(@prefix), do: Ecto.Query.put_query_prefix(query, @prefix), else: query
  end

  defp tap_label({:ok, label} = result, action, project_uuid, opts) do
    Activity.log(action,
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: "project",
      resource_uuid: project_uuid,
      # The caller's metadata kept (the API's `via`/`api_key`: every entry
      # the API writes names it), the label's own on top.
      metadata:
        Map.merge(Keyword.get(opts, :metadata) || %{}, %{
          "name" => label.name,
          "label_uuid" => label.uuid
        })
    )

    PubSub.broadcast_project(:project_labels_changed, %{uuid: project_uuid})
    result
  end

  defp tap_label({:error, _} = error, _action, _project_uuid, _opts), do: error
end
