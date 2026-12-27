defmodule PhoenixKitProjects.ApiKeys do
  @moduledoc """
  API keys (chain V17, made global in V24): the credentials an outside
  agent presents to work over the JSON API (`PhoenixKitProjects.Web.Api`).

  A key has a `name` (what the agent is called) and reaches projects
  through GRANTS (`ApiKeyGrant`, one per key and project): what it may do
  there per area (`PhoenixKitProjects.ApiAccess`), a role cap, and whether
  the grant covers the project's sub-projects. `access_for/2` is THE rule —
  the nearest grant up a project's tree decides, an empty one means no
  access — and `view/2` is the key as it acts in one project. The key's
  own `project_uuid` is its HOME: where a call that names no project acts.
  The token `pkp_<key_id>_<secret>` is shown once and only the secret's
  SHA-256 is stored; `authenticate/1` finds the row by the public `key_id`,
  compares the secret in constant time, and refuses a revoked or expired
  key.

  A key is **personal** or **shared** (`ApiKey.kind/1`). A personal key acts
  for a person (`user_uuid`): in each project its role is that person's
  current role on the grant's project, capped by the grant's role and never
  above manager — `{:error, :membership_ended}` once they are off it (and
  `Members.remove_member/3` deletes that project's grant). A shared key has
  no person — each grant's role is the authority. Either way the ledger
  names the key as the actor of the usage it reports, and the activity log
  names `ApiKey.accountable_uuid/1` (the person acted for, else the minter)
  with the key in the metadata. `revoke/2` ends a key everywhere;
  `rotate/2` replaces the secret on the same row so its history stays one
  agent. Keys are managed on Projects → API keys (`Web.ApiKeysLive`): a
  person their own, administrators everyone's.

  `idempotent/4` is the retry guard for the API's appends: a response stored
  under (key, `Idempotency-Key`) is answered again on replay, and the same
  header with a different request is refused.
  """

  import Ecto.Query

  require Logger

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Permissions
  alias PhoenixKitProjects.{Activity, Authz, Projects}
  alias PhoenixKitProjects.Schemas.{ApiIdempotency, ApiKey, ApiKeyGrant, Project}

  # Strongest first; anything unrecognised ranks as the weakest.
  @role_rank %{"owner" => 0, "manager" => 1, "member" => 2, "viewer" => 3}

  @token_prefix "pkp"
  @key_id_bytes 9
  @secret_bytes 32
  # `last_used_at` moves at most this often, so a busy agent is not a write
  # on the key row per request.
  @touch_interval_seconds 60
  # How long one idempotent request may hold its connection (and so its lock).
  @lock_timeout :timer.minutes(10)
  # How long a stored Idempotency-Key answer is replayed (`retention_hours/0`).
  @retention_hours 72

  @type token :: String.t()

  @doc "Every key with access set on a project, newest first, revoked ones included."
  @spec list_for_project(binary()) :: [ApiKey.t()]
  def list_for_project(project_uuid) when is_binary(project_uuid) do
    RepoHelper.repo().all(
      from(k in ApiKey,
        join: g in ApiKeyGrant,
        on: g.api_key_uuid == k.uuid,
        where: g.project_uuid == ^project_uuid,
        distinct: k.uuid,
        order_by: [desc: k.uuid]
      )
    )
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  end

  @doc """
  Every key with access set on any of `project_uuids`, newest first,
  revoked ones included — `list_for_project/1` for a list, in one read.
  """
  @spec list_for_projects([binary()]) :: [ApiKey.t()]
  def list_for_projects([]), do: []

  def list_for_projects(project_uuids) when is_list(project_uuids) do
    RepoHelper.repo().all(
      from(k in ApiKey,
        join: g in ApiKeyGrant,
        on: g.api_key_uuid == k.uuid,
        where: g.project_uuid in ^project_uuids,
        distinct: k.uuid
      )
    )
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  end

  @doc "The live keys acting for `user_uuid` with access set on a project, newest first."
  @spec list_for_user(binary(), binary()) :: [ApiKey.t()]
  def list_for_user(project_uuid, user_uuid)
      when is_binary(project_uuid) and is_binary(user_uuid) do
    project_uuid
    |> list_for_project()
    |> Enum.filter(&(&1.user_uuid == user_uuid and is_nil(&1.revoked_at)))
  end

  def list_for_user(_, _), do: []

  @doc "Every key acting for `user_uuid`, newest first, revoked ones included."
  @spec list_mine(binary()) :: [ApiKey.t()]
  def list_mine(user_uuid) when is_binary(user_uuid) do
    RepoHelper.repo().all(
      from(k in ApiKey, where: k.user_uuid == ^user_uuid, order_by: [desc: k.inserted_at])
    )
  end

  def list_mine(_), do: []

  @doc "Every key on the site, newest first — for administrators."
  @spec list_all() :: [ApiKey.t()]
  def list_all, do: RepoHelper.repo().all(from(k in ApiKey, order_by: [desc: k.inserted_at]))

  @doc """
  The keys that reach a project — a grant on it or on a project above it
  that covers its sub-projects — newest first, revoked ones left out. What
  a project's own pages show.
  """
  @spec list_reaching(binary()) :: [ApiKey.t()]
  def list_reaching(project_uuid) when is_binary(project_uuid) do
    chain = [project_uuid | project_uuid |> Projects.parent_chain() |> Enum.map(& &1.uuid)]

    from(k in ApiKey,
      join: g in ApiKeyGrant,
      on: g.api_key_uuid == k.uuid,
      where: g.project_uuid in ^chain and is_nil(k.revoked_at),
      distinct: true,
      select: k
    )
    |> RepoHelper.repo().all()
    |> Enum.filter(&match?({:ok, _}, access_for(&1, project_uuid)))
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  rescue
    _ -> []
  end

  # ── Grants: what a key may do, per project (V24) ──────────────────

  @doc "A key's grants, oldest first."
  @spec grants(ApiKey.t() | binary()) :: [ApiKeyGrant.t()]
  def grants(%ApiKey{uuid: uuid}), do: grants(uuid)

  def grants(key_uuid) when is_binary(key_uuid) do
    RepoHelper.repo().all(
      from(g in ApiKeyGrant, where: g.api_key_uuid == ^key_uuid, order_by: g.inserted_at)
    )
  end

  @doc "The grants of several keys in one read: `%{key_uuid => [grant]}`, each oldest first."
  @spec grants_by_key([ApiKey.t()]) :: %{binary() => [ApiKeyGrant.t()]}
  def grants_by_key([]), do: %{}

  def grants_by_key(keys) when is_list(keys) do
    uuids = Enum.map(keys, & &1.uuid)

    RepoHelper.repo().all(
      from(g in ApiKeyGrant, where: g.api_key_uuid in ^uuids, order_by: g.inserted_at)
    )
    |> Enum.group_by(& &1.api_key_uuid)
  end

  @doc """
  Sets what a key may do in a project: `attrs` carries `"scopes"` (an empty
  list is "no access" — it stops a parent's grant there), `"role"` (the
  cap) and `"inherit"`. Creates the grant or replaces it. A key without a
  home gets this project as its home. Options: `:actor_uuid`.
  """
  @spec put_grant(ApiKey.t(), binary(), map(), keyword()) ::
          {:ok, ApiKeyGrant.t()} | {:error, Ecto.Changeset.t()}
  def put_grant(%ApiKey{} = key, project_uuid, attrs, opts \\ []) do
    attrs =
      attrs
      |> stringify_keys()
      |> Map.put("api_key_uuid", key.uuid)
      |> Map.put("project_uuid", project_uuid)
      |> Map.put_new("role", key.role || "member")

    existing =
      RepoHelper.repo().one(
        from(g in ApiKeyGrant,
          where: g.api_key_uuid == ^key.uuid and g.project_uuid == ^project_uuid
        )
      )

    result =
      (existing || %ApiKeyGrant{})
      |> ApiKeyGrant.changeset(attrs)
      |> RepoHelper.repo().insert_or_update()

    with {:ok, grant} <- result do
      if is_nil(key.project_uuid) do
        from(k in ApiKey, where: k.uuid == ^key.uuid and is_nil(k.project_uuid))
        |> RepoHelper.repo().update_all(set: [project_uuid: project_uuid])
      end

      Activity.log("projects.api_key_access_set",
        actor_uuid: Keyword.get(opts, :actor_uuid),
        resource_type: "project",
        resource_uuid: project_uuid,
        metadata: %{
          "api_key" => key.uuid,
          "name" => key.name,
          "scopes" => grant.scopes,
          "role" => grant.role,
          "inherit" => grant.inherit
        }
      )

      {:ok, grant}
    end
  end

  @doc """
  Takes a key's access to a project away (the grant row goes; a parent's
  grant may then reach the project again). The key's home moves to another
  of its grants that opens something (an empty grant is "no access", and
  `set_home/2` refuses one), or none. Options: `:actor_uuid`.
  """
  @spec delete_grant(ApiKey.t(), binary(), keyword()) :: :ok
  def delete_grant(%ApiKey{} = key, project_uuid, opts \\ []) do
    {n, _} =
      from(g in ApiKeyGrant,
        where: g.api_key_uuid == ^key.uuid and g.project_uuid == ^project_uuid
      )
      |> RepoHelper.repo().delete_all()

    move_home_off(key, project_uuid)

    if n > 0 do
      Activity.log("projects.api_key_access_removed",
        actor_uuid: Keyword.get(opts, :actor_uuid),
        resource_type: "project",
        resource_uuid: project_uuid,
        metadata: %{"api_key" => key.uuid, "name" => key.name}
      )
    end

    :ok
  end

  @doc """
  Takes a project away from a key so that the key has NO access there
  afterwards — what the API keys page's Remove means. Deleting the row is
  not always that: a grant on a project above that covers sub-projects
  would reach this one again, often with more than the row allowed. Then
  the row becomes "no access" (empty scopes), which stops the parent's
  grant there and below; otherwise it is deleted. Answers `{:ok, :deleted}`
  or `{:ok, :blocked}`. Options: `:actor_uuid`.
  """
  @spec take_away(ApiKey.t(), binary(), keyword()) ::
          {:ok, :deleted | :blocked} | {:error, Ecto.Changeset.t()}
  def take_away(%ApiKey{} = key, project_uuid, opts \\ []) do
    if reached_from_above?(key, project_uuid) do
      RepoHelper.repo().transact(fn ->
        with {:ok, _} <- block_grant(key, project_uuid) do
          move_home_off(key, project_uuid)

          Activity.log("projects.api_key_access_removed",
            actor_uuid: Keyword.get(opts, :actor_uuid),
            resource_type: "project",
            resource_uuid: project_uuid,
            metadata: %{"api_key" => key.uuid, "name" => key.name, "blocked" => true}
          )

          {:ok, :blocked}
        end
      end)
    else
      :ok = delete_grant(key, project_uuid, opts)
      {:ok, :deleted}
    end
  end

  defp block_grant(key, project_uuid) do
    %ApiKeyGrant{}
    |> ApiKeyGrant.changeset(%{
      "api_key_uuid" => key.uuid,
      "project_uuid" => project_uuid,
      "scopes" => [],
      "role" => key.role || "member"
    })
    |> RepoHelper.repo().insert(
      conflict_target: [:api_key_uuid, :project_uuid],
      on_conflict: {:replace, [:scopes, :updated_at]}
    )
  end

  # Whether, with no row of its own, the project would be reached by a grant
  # above it: the nearest ancestor's grant, if it opens something and covers
  # sub-projects.
  defp reached_from_above?(key, project_uuid) do
    by_project = Map.new(grants(key.uuid), &{&1.project_uuid, &1})

    ancestors =
      project_uuid |> Projects.parent_chain() |> Enum.reverse() |> Enum.map(& &1.uuid)

    case Enum.find_value(ancestors, fn uuid -> by_project[uuid] end) do
      %ApiKeyGrant{scopes: [_ | _], inherit: true} -> true
      _ -> false
    end
  rescue
    # Unsure: block rather than risk handing the parent's access back.
    _ -> true
  end

  @doc "Makes `project_uuid` — one the key has a grant on — its home (where a call without `project` acts)."
  @spec set_home(ApiKey.t(), binary()) :: {:ok, ApiKey.t()} | {:error, :no_grant}
  def set_home(%ApiKey{} = key, project_uuid) do
    if Enum.any?(grants(key), &(&1.project_uuid == project_uuid and &1.scopes != [])) do
      key |> Ecto.Changeset.change(project_uuid: project_uuid) |> RepoHelper.repo().update()
    else
      {:error, :no_grant}
    end
  end

  # A key whose home was `project_uuid` moves home to another of its grants
  # that opens something (an empty grant is "no access"), or to none.
  defp move_home_off(key, project_uuid) do
    if key.project_uuid == project_uuid do
      next = key |> grants() |> Enum.find(&(&1.scopes != [] and &1.project_uuid != project_uuid))

      from(k in ApiKey, where: k.uuid == ^key.uuid and k.project_uuid == ^project_uuid)
      |> RepoHelper.repo().update_all(set: [project_uuid: next && next.project_uuid])
    end

    :ok
  end

  @doc """
  What `key` may do in a project right now: `{:ok, %{scopes, role, grant}}`,
  or `{:error, :no_access}` / `{:error, :membership_ended}`.

  The NEAREST grant up the project's tree decides — the project's own, else
  its parent's, and so on. A grant on a project above that does not cover
  sub-projects (`inherit: false`), or a nearest grant with no scopes ("no
  access"), means no access; nothing further up is consulted. The role is
  the grant's cap for a shared key; for a personal key the weakest of the
  cap, the person's current role on the GRANT's project and manager — the
  grant's project, because sub-projects usually have no members of their
  own. A person no longer on that project ends the grant
  (`:membership_ended`), not the key.
  """
  @spec access_for(ApiKey.t(), binary() | map()) ::
          {:ok, %{scopes: [String.t()], role: String.t(), grant: ApiKeyGrant.t()}}
          | {:error, :no_access | :membership_ended}
  def access_for(%ApiKey{} = key, %{uuid: uuid}), do: access_for(key, uuid)

  def access_for(%ApiKey{} = key, project_uuid) when is_binary(project_uuid),
    do: key |> access_map([project_uuid]) |> Map.fetch!(project_uuid)

  def access_for(_key, _project), do: {:error, :no_access}

  @access_cache :pk_api_access

  @doc """
  `access_for/2` for many projects at once: `%{project_uuid => result}`, in
  a fixed number of reads whatever the number of projects — the key's
  grants once, the projects once, their ancestry one read per level, and a
  personal key's role once per granting project. A request that lists
  sub-projects (`GET /tasks`, `/hours`, `/me`) asks this, never a walk per
  row.

  The answers are kept for the rest of the request (the process
  dictionary, cleared by `reset_access_cache/0`, which the API's auth plug
  calls for every request), so a later single `access_for/2` on one of
  these projects reads nothing.
  """
  @spec access_map(ApiKey.t(), [binary()]) :: %{
          binary() => {:ok, map()} | {:error, :no_access | :membership_ended}
        }
  def access_map(%ApiKey{uuid: key_uuid} = key, project_uuids) when is_list(project_uuids) do
    # A string that is no uuid reaches nothing and answers for itself: it
    # used to fail the batch's reads, and the rescue then answered "no
    # access" for every project asked with it (codex, 2026-11-26).
    requested =
      for uuid <- project_uuids, is_binary(uuid), into: %{} do
        {uuid, Ecto.UUID.cast(uuid)}
      end

    uuids = for {:ok, canonical} <- Map.values(requested), do: canonical
    access = access_map_valid(key, key_uuid, Enum.uniq(uuids))

    Map.new(requested, fn
      {uuid, {:ok, canonical}} -> {uuid, Map.fetch!(access, canonical)}
      {uuid, :error} -> {uuid, {:error, :no_access}}
    end)
  end

  defp access_map_valid(_key, _key_uuid, []), do: %{}

  defp access_map_valid(key, key_uuid, uuids) do
    case Process.get(@access_cache) do
      # Kept only inside an API request (`reset_access_cache/0` opens it):
      # a LiveView process lives on while grants change under it.
      %{} = cache ->
        known = Map.get(cache, key_uuid, %{})

        case Enum.reject(uuids, &Map.has_key?(known, &1)) do
          [] ->
            Map.take(known, uuids)

          missing ->
            known = Map.merge(known, compute_access(key, missing))
            Process.put(@access_cache, Map.put(cache, key_uuid, known))
            Map.take(known, uuids)
        end

      _ ->
        compute_access(key, uuids)
    end
  end

  @doc """
  Starts an empty per-request cache for `access_map/2` (the API's auth plug,
  once per request: a kept connection serves several requests in one
  process, and rights are never carried from one to the next).
  """
  @spec reset_access_cache() :: :ok
  def reset_access_cache do
    Process.put(@access_cache, %{})
    :ok
  end

  @doc """
  Closes the per-request cache `reset_access_cache/0` opened (the auth
  plug, as the answer goes out): after it `access_map/2` reads afresh.
  """
  @spec clear_access_cache() :: :ok
  def clear_access_cache do
    Process.delete(@access_cache)
    :ok
  end

  defp compute_access(key, uuids) do
    # Templates are not worked in; no grant reaches one.
    worked =
      from(p in Project, where: p.uuid in ^uuids and p.is_template == false, select: p.uuid)
      |> RepoHelper.repo().all()
      |> MapSet.new()

    parents = Projects.parent_map(uuids)
    by_project = Map.new(grants(key.uuid), &{&1.project_uuid, &1})

    nearest =
      Map.new(uuids, fn uuid ->
        {uuid, if(MapSet.member?(worked, uuid), do: nearest_grant(uuid, parents, by_project))}
      end)

    roles = grant_roles(key, nearest |> Map.values() |> Enum.filter(&match?(%ApiKeyGrant{}, &1)))

    Map.new(nearest, fn
      {uuid, nil} -> {uuid, {:error, :no_access}}
      {uuid, :none} -> {uuid, {:error, :no_access}}
      {uuid, grant} -> {uuid, Map.fetch!(roles, grant.project_uuid)}
    end)
  rescue
    _ -> Map.new(uuids, &{&1, {:error, :no_access}})
  end

  # The NEAREST grant up the tree decides (see `access_for/2`): nil when
  # none reaches, `:none` when the one that decides opens nothing.
  defp nearest_grant(project_uuid, parents, by_project) do
    chain = ancestry(project_uuid, parents, [], 9)

    case Enum.find_value(chain, fn uuid -> by_project[uuid] end) do
      nil -> :none
      %ApiKeyGrant{scopes: []} -> :none
      %ApiKeyGrant{project_uuid: ^project_uuid} = grant -> grant
      %ApiKeyGrant{inherit: false} -> :none
      grant -> grant
    end
  end

  # The project, then its parent, and so on (bounded like `parent_chain/1`).
  defp ancestry(nil, _parents, acc, _hops), do: Enum.reverse(acc)
  defp ancestry(_uuid, _parents, acc, 0), do: Enum.reverse(acc)

  defp ancestry(uuid, parents, acc, hops) do
    if uuid in acc,
      do: Enum.reverse(acc),
      else: ancestry(Map.get(parents, uuid), parents, [uuid | acc], hops - 1)
  end

  # Each granting project's answer once: a shared key's is the grant; a
  # personal key's needs its person's role on that project.
  defp grant_roles(%ApiKey{user_uuid: nil}, grants),
    do: Map.new(grants, &{&1.project_uuid, {:ok, %{scopes: &1.scopes, role: &1.role, grant: &1}}})

  defp grant_roles(%ApiKey{user_uuid: user_uuid}, grants) do
    grants = Enum.uniq_by(grants, & &1.project_uuid)
    uuids = Enum.map(grants, & &1.project_uuid)

    projects =
      from(p in Project, where: p.uuid in ^uuids)
      |> RepoHelper.repo().all()
      |> Map.new(&{&1.uuid, &1})

    # The person's role on every granting project in a fixed number of
    # reads, never one resolve per grant (codex, 2026-11-26: 54 statements
    # for eight grants on `GET /me`).
    roles = Authz.effective_roles(Map.values(projects), user_uuid)

    Map.new(grants, fn grant ->
      answer =
        case projects[grant.project_uuid] do
          nil ->
            {:error, :no_access}

          project ->
            case roles[project.uuid] do
              nil ->
                {:error, :membership_ended}

              role ->
                {:ok,
                 %{
                   scopes: grant.scopes,
                   role: weaker(Atom.to_string(role), grant.role),
                   grant: grant
                 }}
            end
        end

      {grant.project_uuid, answer}
    end)
  end

  @doc "Whether `key` may use `scope` in a project right now."
  @spec allows?(ApiKey.t(), binary(), String.t()) :: boolean()
  def allows?(%ApiKey{} = key, project_uuid, scope) do
    case access_for(key, project_uuid) do
      {:ok, %{scopes: scopes}} -> scope in scopes
      _ -> false
    end
  end

  @doc """
  The key as it acts in `project`: its `role` and `scopes` set to that
  project's access (`access_for/2`). What every API check reads, so a key
  never carries one project's rights into another.
  """
  @spec view(ApiKey.t(), map() | binary()) ::
          {:ok, ApiKey.t()} | {:error, :no_access | :membership_ended}
  def view(%ApiKey{} = key, project) do
    with {:ok, %{scopes: scopes, role: role}} <- access_for(key, project),
         do: {:ok, %{key | role: role, scopes: scopes}}
  end

  @doc """
  Every project the key reaches, with its access there: the projects it has
  grants on, and — for grants that cover sub-projects — everything under
  them. `[%{project, scopes, role, source}]`, `source` `:direct` or
  `{:inherited, from_project_uuid}`. What `GET /me` lists.
  """
  @spec reachable(ApiKey.t()) :: [map()]
  def reachable(%ApiKey{} = key) do
    grants = grants(key)
    direct = Enum.map(grants, & &1.project_uuid)
    roots = for grant <- grants, grant.inherit, do: grant.project_uuid

    (direct ++ Projects.subtree_uuids(roots))
    |> Enum.uniq()
    |> reachable_rows(key)
  rescue
    _ -> []
  end

  # The projects in one read and the key's access to all of them in one
  # batch (`access_map/2`), in the order the grants listed them.
  defp reachable_rows(uuids, key) do
    access = access_map(key, uuids)

    projects =
      from(p in Project, where: p.uuid in ^uuids)
      |> RepoHelper.repo().all()
      |> Map.new(&{&1.uuid, &1})

    Enum.flat_map(uuids, fn uuid ->
      with %Project{} = project <- projects[uuid],
           {:ok, access} <- access[uuid] do
        source =
          if access.grant.project_uuid == uuid,
            do: :direct,
            else: {:inherited, access.grant.project_uuid}

        [%{project: project, scopes: access.scopes, role: access.role, source: source}]
      else
        _ -> []
      end
    end)
  end

  @doc """
  The key as it acts in `project` for one request (`view/2`). A
  personal key also needs its person's ACCOUNT to be live and to hold the
  `projects` permission: a deactivated or deleted user's key, or one whose
  person lost Projects, is `{:error, :account_inactive}` (the API answers
  it with the one 401), whatever the project's "everyone" visibility or a
  lingering membership would still hand them.
  """
  @spec resolve(ApiKey.t(), map()) ::
          {:ok, ApiKey.t()} | {:error, :membership_ended | :account_inactive | :no_access}
  def resolve(%ApiKey{} = key, project) do
    with :ok <- account_live(key), do: view(key, project)
  end

  defp account_live(%ApiKey{user_uuid: nil}), do: :ok

  # A personal key works only while its person could reach the Projects
  # module themselves: an active account holding the `projects` permission
  # (or everything, "*"). Taking Projects away from someone stops their keys
  # even where they are still a member.
  defp account_live(%ApiKey{user_uuid: user_uuid}) do
    case Auth.get_user(user_uuid) do
      %{is_active: true} = user ->
        perms = Permissions.get_permissions_for_user(user)
        if "projects" in perms or "*" in perms, do: :ok, else: {:error, :account_inactive}

      _ ->
        {:error, :account_inactive}
    end
  end

  # The weakest of the three: owner is not a key role, so the strongest a
  # key acts with is manager.
  defp weaker(role, cap) do
    Enum.max_by(["manager", cap, role], &Map.get(@role_rank, &1, 3))
  end

  @doc """
  Takes the project away from every key acting for `user_uuid` — when they
  leave it. The keys themselves stay: what they reach elsewhere is not
  this project's to end (V24; before it a key had one project and was
  revoked).
  """
  @spec revoke_for_user(binary(), binary(), keyword()) :: :ok
  def revoke_for_user(project_uuid, user_uuid, opts \\ []) do
    project_uuid
    |> list_for_user(user_uuid)
    |> Enum.each(&delete_grant(&1, project_uuid, opts))

    :ok
  rescue
    e ->
      Logger.warning("ApiKeys.revoke_for_user failed: #{Exception.message(e)}")
      :ok
  end

  @doc """
  Revokes every live personal key acting for `user_uuid`, on every project —
  the account is being deleted. `revoke_for_user/3` is the per-project form
  for leaving one project.
  """
  @spec revoke_all_for_user(binary()) :: :ok
  def revoke_all_for_user(user_uuid) when is_binary(user_uuid) do
    RepoHelper.repo().all(
      from(k in ApiKey, where: k.user_uuid == ^user_uuid and is_nil(k.revoked_at))
    )
    |> Enum.each(&revoke(&1, reason: "user_deleted"))

    :ok
  rescue
    e ->
      Logger.warning("ApiKeys.revoke_all_for_user failed: #{Exception.message(e)}")
      :ok
  end

  def revoke_all_for_user(_), do: :ok

  @doc "A key by uuid, or nil."
  @spec get(binary()) :: ApiKey.t() | nil
  def get(uuid) when is_binary(uuid), do: RepoHelper.repo().get(ApiKey, uuid)
  def get(_), do: nil

  @doc """
  Mints a key for `project`. `attrs`: `"name"` (required), `"role"` (default
  `"member"`; for a personal key the cap), `"scopes"` (default every scope),
  `"expires_at"`, `"user_uuid"` (the member the key acts for — absent for a
  shared agent). Options: `:actor_uuid` — the person minting it, recorded
  as `created_by_uuid` and as the activity's actor.

  Returns `{:ok, key, token}`; the token is the only time the secret exists
  in the clear.
  """
  @spec create(map() | binary(), map(), keyword()) ::
          {:ok, ApiKey.t(), token()} | {:error, Ecto.Changeset.t()}
  def create(project_or_uuid, attrs, opts \\ []) do
    project_uuid = project_uuid(project_or_uuid)
    actor_uuid = Keyword.get(opts, :actor_uuid)
    {key_id, secret, token} = generate_token()

    attrs =
      attrs
      |> stringify_keys()
      |> Map.put("project_uuid", project_uuid)
      |> Map.put("created_by_uuid", actor_uuid)
      |> Map.put_new("scopes", ApiKey.scopes())
      |> default_cap()

    changeset =
      %ApiKey{}
      |> ApiKey.credential_changeset(key_id, hash(secret))
      |> ApiKey.create_changeset(attrs)

    case insert_with_grant(changeset, attrs) do
      {:ok, key} ->
        Activity.log("projects.api_key_created",
          actor_uuid: actor_uuid,
          resource_type: "project",
          resource_uuid: project_uuid,
          metadata: %{
            "api_key" => key.uuid,
            "name" => key.name,
            "role" => key.role,
            "user" => key.user_uuid
          }
        )

        {:ok, key, token}

      {:error, _} = error ->
        error
    end
  end

  # The key and, when it has a project, its grant there — the scopes and
  # the role it was minted with. One transaction: no key without its access.
  defp insert_with_grant(changeset, attrs) do
    RepoHelper.repo().transaction(fn ->
      with {:ok, key} <- RepoHelper.repo().insert(changeset),
           :ok <- first_grant(key, attrs) do
        key
      else
        {:error, cs} -> RepoHelper.repo().rollback(cs)
      end
    end)
  end

  defp first_grant(%ApiKey{project_uuid: nil}, _attrs), do: :ok

  defp first_grant(%ApiKey{} = key, attrs) do
    %ApiKeyGrant{}
    |> ApiKeyGrant.changeset(%{
      "api_key_uuid" => key.uuid,
      "project_uuid" => key.project_uuid,
      "scopes" => Map.get(attrs, "scopes", key.scopes),
      "role" => key.role,
      "inherit" => Map.get(attrs, "inherit", true)
    })
    |> RepoHelper.repo().insert()
    |> case do
      {:ok, _} -> :ok
      {:error, cs} -> {:error, cs}
    end
  end

  # A personal key's stored role is a cap: left unsaid, it caps at nothing
  # below manager. A shared key's stored role is its authority: member.
  defp default_cap(%{"user_uuid" => uuid} = attrs) when is_binary(uuid) and uuid != "",
    do: Map.put_new(attrs, "role", "manager")

  defp default_cap(attrs), do: Map.put_new(attrs, "role", "member")

  @doc """
  Replaces the key's secret on the same row and returns the new token; the
  old token stops working at once. The key keeps its uuid, so the ledger
  rows it wrote stay one agent's. Refused for a revoked key.
  """
  @spec rotate(ApiKey.t(), keyword()) :: {:ok, ApiKey.t(), token()} | {:error, term()}
  def rotate(%ApiKey{revoked_at: %DateTime{}}, _opts), do: {:error, :revoked}

  def rotate(%ApiKey{} = key, opts) do
    {key_id, secret, token} = generate_token()

    case RepoHelper.repo().update(ApiKey.credential_changeset(key, key_id, hash(secret))) do
      {:ok, key} ->
        Activity.log("projects.api_key_rotated",
          actor_uuid: Keyword.get(opts, :actor_uuid),
          resource_type: "project",
          resource_uuid: key.project_uuid,
          metadata: %{"api_key" => key.uuid, "name" => key.name}
        )

        {:ok, key, token}

      {:error, _} = error ->
        error
    end
  end

  @doc "Revokes the key: every later call with it answers 401. Idempotent."
  @spec revoke(ApiKey.t(), keyword()) :: {:ok, ApiKey.t()} | {:error, term()}
  def revoke(%ApiKey{revoked_at: %DateTime{}} = key, _opts), do: {:ok, key}

  def revoke(%ApiKey{} = key, opts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    case RepoHelper.repo().update(Ecto.Changeset.change(key, revoked_at: now)) do
      {:ok, key} ->
        Activity.log("projects.api_key_revoked",
          actor_uuid: Keyword.get(opts, :actor_uuid),
          resource_type: "project",
          resource_uuid: key.project_uuid,
          metadata:
            %{"api_key" => key.uuid, "name" => key.name}
            |> Map.merge(
              case Keyword.get(opts, :reason) do
                nil -> %{}
                reason -> %{"reason" => reason}
              end
            )
        )

        {:ok, key}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Copies a live key's grant on `from_uuid` to `to_uuid`, for a project
  moved out from under `from_uuid` (`ProjectMove`): the token its agent
  holds keeps reaching it with the same access. A grant the key already
  has on `to_uuid` is kept as it is (`{:ok, :kept}`) — it was set on
  purpose, and may be stricter. Refused for a revoked key, or one with no
  grant on `from_uuid`. Options: `:actor_uuid`.
  """
  @spec carry_grant(ApiKey.t(), binary(), binary(), keyword()) ::
          {:ok, ApiKeyGrant.t() | :kept} | {:error, :revoked | :no_grant | Ecto.Changeset.t()}
  def carry_grant(key, from_uuid, to_uuid, opts \\ [])

  def carry_grant(%ApiKey{revoked_at: %DateTime{}}, _from, _to, _opts), do: {:error, :revoked}

  def carry_grant(%ApiKey{} = key, from_uuid, to_uuid, opts) do
    by_project = Map.new(grants(key), &{&1.project_uuid, &1})

    cond do
      Map.has_key?(by_project, to_uuid) ->
        {:ok, :kept}

      grant = by_project[from_uuid] ->
        put_grant(
          key,
          to_uuid,
          %{"scopes" => grant.scopes, "role" => grant.role, "inherit" => grant.inherit},
          opts
        )

      true ->
        {:error, :no_grant}
    end
  end

  @doc """
  The key a presented token belongs to, if it is well-formed, known, not
  revoked and not expired. Every refusal is the same `{:error, reason}`
  shape; the API answers all of them with one 401, so a caller cannot tell
  an unknown key from a revoked one.
  """
  @spec authenticate(term()) ::
          {:ok, ApiKey.t()} | {:error, :malformed | :unknown | :revoked | :expired}
  def authenticate(token) when is_binary(token) do
    with {:ok, key_id, secret} <- parse_token(token),
         %ApiKey{} = key <- RepoHelper.repo().one(from(k in ApiKey, where: k.key_id == ^key_id)),
         true <- Plug.Crypto.secure_compare(hash(secret), key.secret_hash || "") do
      cond do
        not is_nil(key.revoked_at) -> {:error, :revoked}
        not ApiKey.active?(key, DateTime.utc_now()) -> {:error, :expired}
        true -> {:ok, key}
      end
    else
      {:error, :malformed} -> {:error, :malformed}
      _ -> {:error, :unknown}
    end
  rescue
    _ -> {:error, :unknown}
  end

  def authenticate(_), do: {:error, :malformed}

  @doc """
  Marks the key as used now — at most once per #{@touch_interval_seconds}
  seconds, so a chatty agent is not a write on the key row per call.
  """
  @spec touch_last_used(ApiKey.t()) :: ApiKey.t()
  def touch_last_used(%ApiKey{} = key) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    stale? =
      is_nil(key.last_used_at) or
        DateTime.diff(now, key.last_used_at, :second) >= @touch_interval_seconds

    if stale? do
      case RepoHelper.repo().update(Ecto.Changeset.change(key, last_used_at: now)) do
        {:ok, key} -> key
        _ -> key
      end
    else
      key
    end
  rescue
    _ -> key
  end

  @doc """
  Runs `fun` once per (key, `idempotency_key`): the first call runs it and
  stores its `{status, body}`; a replay answers `{:replay, status, body}`
  without running it. With no idempotency key the call just runs.

  **Who is running it is a database fact, not a clock.** The call pins one
  connection (`Repo.checkout/2`) and takes a Postgres SESSION advisory lock
  named by (key, header) for as long as the work runs. A second request for
  the same pair that cannot take the lock knows the first is alive — a slow
  call and a dead one look alike to a timer, never to the lock — and answers
  409 `in_progress`. When the first request's process dies (a crash, a
  kill, a node going down) its connection closes and Postgres drops the
  lock, so the next retry finds a pending row and a free lock: the owner is
  provably gone, and the retry takes the reservation over and runs the work.
  Never two runs side by side, never a key stuck for ever.

  **One header, one request.** `request_hash` (the canonical hash of the
  request, `Web.Api.Json.request_hash/1`) is stored with the reservation. The
  same header sent with a DIFFERENT request — another body, path or method —
  is refused with 409 `idempotency_key_reused` and runs nothing, whether the
  first answer is stored or the first request died holding a pending row;
  replaying the first answer would tell the caller a write it never made
  went through. A row stored without a hash (before V32) replays as before,
  and a nil `request_hash` compares with nothing.

  What remains is the one window no scheme closes: a request that died
  AFTER its work committed and BEFORE its answer was stored is run again by
  the retry. Needs session-stable connections — a transaction-pooling proxy
  (PgBouncer's transaction mode) between the app and Postgres would make
  the lock meaningless.
  """
  @spec idempotent(ApiKey.t(), String.t() | nil, (-> {integer(), map()}), String.t() | nil) ::
          {:ok, integer(), map()} | {:replay, integer(), map()}
  def idempotent(key, idempotency_key, fun, request_hash \\ nil)

  def idempotent(%ApiKey{}, nil, fun, _request_hash), do: wrap(fun.())

  def idempotent(%ApiKey{uuid: key_uuid}, idempotency_key, fun, request_hash)
      when is_binary(idempotency_key) do
    # The checkout is the lease: it must outlive any request, and the pool's
    # default 15 s would drop a slow one's connection (and lock) mid-work.
    RepoHelper.repo().checkout(
      fn ->
        case advisory_lock(key_uuid, idempotency_key) do
          :locked ->
            try do
              locked(key_uuid, idempotency_key, request_hash, fun)
            after
              advisory_unlock(key_uuid, idempotency_key)
            end

          :busy ->
            {:ok, 409,
             %{
               error: %{
                 code: "in_progress",
                 message:
                   "A request with this Idempotency-Key is still running; retry in a moment."
               }
             }}

          :unavailable ->
            unavailable()
        end
      end,
      timeout: @lock_timeout
    )
  end

  # Holding the lock, no other live request has this pair. The key is
  # RESERVED before the work runs (a pending row, status 0); a pending row
  # found here belongs to a request that died (it would hold the lock
  # otherwise), so it is taken over. A 5xx, a `refused` and a `cycle` free the key
  # again so a retry may run the work.
  #
  # A row held for another request (`{:reused, row}`) is answered here and
  # never reaches `run_reserved/2`, so the refusal is not stored over the
  # first request's answer.
  defp locked(key_uuid, idempotency_key, request_hash, fun) do
    prune_expired(key_uuid)

    case reserve(key_uuid, idempotency_key, request_hash) do
      {:reserved, row} -> run_reserved(row, fun)
      {:stored, %ApiIdempotency{status: status, body: body}} -> {:replay, status, body}
      {:reused, row} -> reused(row)
      :unavailable -> unavailable()
    end
  end

  defp reused(%ApiIdempotency{inserted_at: at}) do
    {:ok, 409,
     %{
       error: %{
         code: "idempotency_key_reused",
         message:
           "This Idempotency-Key was already used for a different request, so nothing was done. A retry must send the first request unchanged; a new write needs a new key. If you meant to correct what the first request recorded, read it back first.",
         details: %{first_request_at: at && DateTime.to_iso8601(at)}
       }
     }}
  end

  # The lock or the reservation could not be had (the database refused the
  # query): the work is NOT run. Running it unprotected let two retries of
  # one request both write — 24 minutes logged for a 12-minute call. A 503
  # the agent retries with the same Idempotency-Key is the honest answer.
  defp unavailable do
    {:ok, 503,
     %{
       error: %{
         code: "idempotency_unavailable",
         message:
           "This write could not be protected against running twice right now, so it was not run. Retry in a moment with the same Idempotency-Key."
       }
     }}
  end

  @doc false
  # The lock's name; public so the tests can hold it from another session.
  @spec lock_name(binary(), String.t()) :: String.t()
  def lock_name(key_uuid, idempotency_key), do: "pkp_idem:#{key_uuid}:#{idempotency_key}"

  defp advisory_lock(key_uuid, idempotency_key) do
    case RepoHelper.repo().query("SELECT pg_try_advisory_lock(hashtextextended($1, 0))", [
           lock_name(key_uuid, idempotency_key)
         ]) do
      {:ok, %{rows: [[true]]}} -> :locked
      {:ok, %{rows: [[false]]}} -> :busy
      _ -> :unavailable
    end
  rescue
    e ->
      Logger.warning("[Projects.ApiKeys] idempotency lock unavailable: #{Exception.message(e)}")
      :unavailable
  end

  # Best effort: if the connection is gone the lock went with it.
  defp advisory_unlock(key_uuid, idempotency_key) do
    RepoHelper.repo().query("SELECT pg_advisory_unlock(hashtextextended($1, 0))", [
      lock_name(key_uuid, idempotency_key)
    ])
  rescue
    _ -> :ok
  end

  @doc """
  How long a stored answer is replayed: #{@retention_hours} hours from the
  request that stored it. A retry of a timeout comes within minutes; an older
  row answering for the same header is far likelier a reused key than a
  retry, and the rows were never pruned.
  """
  @spec retention_hours() :: pos_integer()
  def retention_hours, do: @retention_hours

  # This API key's answers past the window are dropped, so a request reusing
  # one of those headers runs as new. Only stored answers (status > 0): a
  # pending row belongs to a request that may still hold its lock. Pruned
  # here, on the key's own next write, and nowhere else: there is no sweep,
  # so a key that goes quiet keeps its last answers (no automatic deletes
  # beyond this). They bind nothing: `existing/3` never replays an expired
  # answer.
  defp prune_expired(key_uuid) do
    cutoff = retention_cutoff()

    RepoHelper.repo().delete_all(
      from(i in ApiIdempotency,
        where: i.api_key_uuid == ^key_uuid and i.status != 0 and i.inserted_at < ^cutoff
      )
    )

    :ok
  rescue
    _ -> :ok
  end

  defp reserve(key_uuid, idempotency_key, request_hash) do
    # `insert_all` with `on_conflict: :nothing` says how many rows it
    # wrote: one means the key is ours, zero means a row is there already.
    row = %{
      api_key_uuid: key_uuid,
      idempotency_key: idempotency_key,
      status: 0,
      body: %{},
      request_hash: request_hash
    }

    case RepoHelper.repo().insert_all(ApiIdempotency, [row], on_conflict: :nothing) do
      {1, _} -> {:reserved, pending_row(key_uuid, idempotency_key)}
      _ -> existing(key_uuid, idempotency_key, request_hash)
    end
  rescue
    e ->
      Logger.warning("[Projects.ApiKeys] idempotency store unavailable: #{Exception.message(e)}")
      :unavailable
  end

  defp existing(key_uuid, idempotency_key, request_hash) do
    case RepoHelper.repo().get_by(ApiIdempotency,
           api_key_uuid: key_uuid,
           idempotency_key: idempotency_key
         ) do
      # Freed between the conflict and the read (its request released it): ours now.
      nil ->
        reserve(key_uuid, idempotency_key, request_hash)

      %ApiIdempotency{} = row ->
        cond do
          # Pending, and we hold the lock: the request that reserved it is
          # gone. Past the window it binds nothing any more (pending rows are
          # never pruned, so it would otherwise refuse its header for ever).
          row.status == 0 and expired?(row) -> take_over(%{row | request_hash: nil}, request_hash)
          # A stored answer past the window is not replayed, whether or not
          # `prune_expired/1` got to it: the request runs as new, and the
          # old answer is cleared so a crash mid-run cannot bring it back.
          expired?(row) -> take_over(%{row | request_hash: nil}, request_hash, clear: true)
          other_request?(row, request_hash) -> {:reused, row}
          # Within the window: taken over by the same request, as its own.
          row.status == 0 -> take_over(row, request_hash)
          true -> {:stored, row}
        end
    end
  end

  defp expired?(%ApiIdempotency{inserted_at: %DateTime{} = at}),
    do: DateTime.compare(at, retention_cutoff()) == :lt

  defp expired?(_), do: false

  defp retention_cutoff, do: DateTime.add(DateTime.utc_now(), -@retention_hours * 3600, :second)

  # Both hashes known and different. A row from before V32 (or a caller that
  # sent none) compares with nothing.
  defp other_request?(%ApiIdempotency{request_hash: stored}, request_hash),
    do: is_binary(stored) and is_binary(request_hash) and stored != request_hash

  # The reservation's time restarts with the request that now holds it, so
  # its answer is kept the whole window (a row reserved days ago and taken
  # over would otherwise be pruned at once); a reservation made before V32
  # takes this request's hash.
  defp take_over(row, request_hash, opts \\ []) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    set = [inserted_at: now, request_hash: request_hash || row.request_hash]
    set = if opts[:clear], do: set ++ [status: 0, body: %{}], else: set

    RepoHelper.repo().update_all(
      from(i in ApiIdempotency,
        where: i.api_key_uuid == ^row.api_key_uuid and i.idempotency_key == ^row.idempotency_key
      ),
      set: set
    )

    {:reserved, pending_row(row.api_key_uuid, row.idempotency_key)}
  end

  defp pending_row(key_uuid, idempotency_key),
    do: %ApiIdempotency{api_key_uuid: key_uuid, idempotency_key: idempotency_key, status: 0}

  # The work runs exactly once; what it answered is stored under the
  # reservation. A 5xx, a `refused`, a `cycle` or a crash frees the reservation and the
  # answer (or the raise) goes out as it is — never a second run.
  defp run_reserved(row, fun) do
    {status, body} = fun.()

    if final?(status, body) do
      RepoHelper.repo().update_all(
        from(i in ApiIdempotency,
          where: i.api_key_uuid == ^row.api_key_uuid and i.idempotency_key == ^row.idempotency_key
        ),
        set: [status: status, body: body]
      )
    else
      release(row)
    end

    {:ok, status, body}
  rescue
    e ->
      release(row)
      reraise e, __STACKTRACE__
  end

  # Both wrote nothing, and the same request may pass later: `refused` once the
  # conditions are ticked and the open tasks closed, `cycle` once a dependency
  # is taken off. Kept, it would be the answer to that request for ever.
  defp final?(409, %{error: %{code: code}}) when code in ~w(refused cycle), do: false
  defp final?(status, _body), do: status < 500

  defp release(row) do
    RepoHelper.repo().delete_all(
      from(i in ApiIdempotency,
        where: i.api_key_uuid == ^row.api_key_uuid and i.idempotency_key == ^row.idempotency_key
      )
    )
  rescue
    _ -> :ok
  end

  defp wrap({status, body}), do: {:ok, status, body}

  @doc "The public id, the secret and the token the agent holds."
  @spec generate_token() :: {String.t(), String.t(), token()}
  def generate_token do
    # Base32-hex, lower case: 0-9 and a-v only, so neither half can contain
    # the `_` that separates the token's parts.
    key_id =
      @key_id_bytes
      |> :crypto.strong_rand_bytes()
      |> Base.hex_encode32(case: :lower, padding: false)

    secret =
      @secret_bytes
      |> :crypto.strong_rand_bytes()
      |> Base.hex_encode32(case: :lower, padding: false)

    {key_id, secret, Enum.join([@token_prefix, key_id, secret], "_")}
  end

  @doc "The display form of a key's public id: the token's start, never its secret."
  @spec display_prefix(ApiKey.t()) :: String.t()
  def display_prefix(%ApiKey{key_id: key_id}), do: "#{@token_prefix}_#{key_id}_…"

  defp parse_token(token) do
    case String.split(token, "_", parts: 3) do
      [@token_prefix, key_id, secret] when byte_size(key_id) > 0 and byte_size(secret) > 0 ->
        {:ok, key_id, secret}

      _ ->
        {:error, :malformed}
    end
  end

  defp hash(secret), do: :crypto.hash(:sha256, secret) |> Base.encode16(case: :lower)

  defp project_uuid(%{uuid: uuid}) when is_binary(uuid), do: uuid
  defp project_uuid(uuid) when is_binary(uuid), do: uuid

  defp stringify_keys(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
