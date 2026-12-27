defmodule PhoenixKitProjects.Authz do
  @moduledoc """
  The hub's authorization vocabulary and single resolver.

  Defined BEFORE enforcement threading (2026-08-05 panel amendment #3) so
  every call site binds to one stable signature whose internals deepen as
  later layers land — call sites are never rewritten.

  ## The intersection

  A project action is allowed iff every applicable term passes:

      site permission ∧ project role ∧ relationship grant ∧ extension enabled ∧ feature flag

  `can?/5` resolves the first three terms; extension/flag gating composes at
  the call site via `PhoenixKitProjects.Extensions.enabled?/3` and (Step 3)
  `Features.on?/2` — they answer "is this capability present on this
  project", which is orthogonal to "may this caller use it".

  ## Resolution stages (implementation honesty)

    * **v1**: site-permission based — module access meant "do everything".
    * **Members**: role + relationship terms — owner/manager/member/viewer
      from the members table, relationship grants (an assignee may
      `:update_status` on their own assignment), and the per-project
      "who can X" floors in `settings["authz"]`.
    * **The split (2026-08-07)**: the admin path is no longer bare module
      access. `projects` means "may enter the module"; the
      `projects.admin_all` SUB-permission means "administer projects you
      are not a member of". Before this, granting a role the module so its
      people could see their own projects handed them every project on the
      site — the resolver short-circuited on module access before
      membership was consulted.

  ## Vocabulary (frozen)

  Roles: `:owner > :manager > :member > :viewer` (`roles/0`, ordered).

  Actions (`actions/0`): `:view`, `:create_tasks`, `:edit_tasks`,
  `:delete_tasks`, `:assign_tasks`, `:update_status`, `:log_time`,
  `:log_time_for_others` (enter time on another person's behalf — its own
  row in the project's "who can" panel, so a project decides who that is),
  `:comment`, `:upload_files`, `:manage_members`, `:manage_modules`,
  `:edit_settings`, `:set_health`, `:archive_project`, `:delete_project`.
  Extensions may declare additional action keys via `permission_actions`;
  unknown actions resolve fail-closed for non-admin callers.

  ## Assignees of a flagged project

  With the `assignee_access` feature (off by default) the people on a task
  also get `:view` on the flagged project's tree and `:update_status`,
  `:log_time` and `:comment` on their own tasks — never a role. It lasts for
  as long as they are on a task there, a done one too
  (`PhoenixKitProjects.AssigneeAccess`).

  ## Context

  `opts[:context]` is `:admin` (default) or `:public` — the future
  public-portal surface resolves under `:public`, where the admin override
  does NOT apply (a site admin browsing the public portal is a visitor).
  Threaded now so portal work is additive, not a refactor.
  """

  import Ecto.Query

  require Logger

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.AssigneeAccess
  alias PhoenixKitProjects.Extensions
  alias PhoenixKitProjects.Schemas.Project

  # Dialyzer loses the opacity of a `MapSet` that one branch seeds empty and
  # another builds (see the same note in `PhoenixKitProjects.Projects`): a
  # false positive.
  @dialyzer {:no_opaque, [can_each: 5, assignee_each: 4]}

  @roles [:owner, :manager, :member, :viewer]

  @actions [
    :view,
    :create_tasks,
    :edit_tasks,
    :delete_tasks,
    :assign_tasks,
    :update_status,
    :log_time,
    :log_time_for_others,
    :comment,
    :upload_files,
    :manage_members,
    :manage_modules,
    :edit_settings,
    :set_health,
    :archive_project,
    :delete_project
  ]

  # What changes a project's tasks: refused to everyone while it is
  # archived. Reading, commenting, time, files and the container actions
  # (restoring among them) stay.
  @work_actions ~w(create_tasks edit_tasks delete_tasks assign_tasks update_status set_health)a

  @doc "Project roles, strongest first."
  @spec roles() :: [atom()]
  def roles, do: @roles

  @doc "The frozen action vocabulary."
  @spec actions() :: [atom()]
  def actions, do: @actions

  @doc """
  May `subject` perform `action` on `project` (optionally about `record`)?

  `subject` is a `%Scope{}` (admin surfaces) — later stages also accept a
  bare user for member-facing surfaces. `record` carries the relationship
  term's object (an assignment for `:update_status`, a member row for
  `:manage_members` edge cases); pass nil when the action has no object.

  Fail-closed: nil subject, unknown project, or an unrecognized action for
  a non-admin subject all resolve false.

  An archived project's tasks are read-only (`archived_read_only?/2`):
  that comes before the admin override.
  """
  @spec can?(term(), map() | binary() | nil, atom(), map() | nil, keyword()) :: boolean()
  def can?(subject, project, action, record \\ nil, opts \\ [])

  def can?(nil, _project, _action, _record, _opts), do: false

  def can?(subject, project, action, record, opts) when is_atom(action) do
    context = Keyword.get(opts, :context, :admin)

    case context do
      :admin ->
        open?(project, action) and
          (admin_override?(subject) or member_can?(subject, project, action, record))

      # The portal (future) never honors the admin override; until its
      # membership/visibility terms land, public resolution is a hard no.
      :public ->
        false

      # Any unrecognized context is a hard no — fail-closed means FALSE,
      # never a CaseClauseError crashing the caller (panel R2-3).
      _other ->
        false
    end
  end

  def can?(_subject, _project, _action, _record, _opts), do: false

  @doc """
  `can?/3` for a subject whose `role` on `project` is read already
  (`effective_roles/2`), with no read of its own: for a page that asks many
  actions of many projects. The one exception is `:view`, which a role does not
  decide alone (a project above, `assignee_access`): it is asked as ever.
  """
  @spec can_with_role?(term(), map() | nil, atom() | nil, atom()) :: boolean()
  def can_with_role?(nil, _project, _role, _action), do: false
  def can_with_role?(subject, project, _role, :view), do: can?(subject, project, :view)

  def can_with_role?(subject, project, role, action) when is_atom(action) do
    open?(project, action) and
      (admin_override?(subject) or role_allows?(role, project, action))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def can_with_role?(_subject, _project, _role, _action), do: false

  # What comes before any right: there is a project, and its archive does not
  # close the action.
  defp open?(project, action),
    do: not is_nil(project) and not archived_read_only?(project, action)

  @doc """
  Whether a control for `action` is drawn on a page of `project`: always
  where the `assignee_access` flag does not act (the event refuses as it
  ever did) and the project is not archived, else `can?/3`.
  """
  @spec offers?(term(), map(), atom()) :: boolean()
  def offers?(subject, project, action),
    do:
      (not archived?(project) and assignee_access_state(project) == :off) or
        can?(subject, project, action)

  @doc """
  Whether `action` is refused because `project` is archived. Only the
  project's own mark counts, never a parent's. A struct answers by its own
  `archived_at`, a uuid is read.
  """
  @spec archived_read_only?(map() | binary() | nil, atom()) :: boolean()
  def archived_read_only?(project, action) when action in @work_actions, do: archived?(project)
  def archived_read_only?(_project, _action), do: false

  defp archived?(%{archived_at: %DateTime{}}), do: true

  # A failed read refuses: this stands before a write.
  defp archived?(uuid) when is_binary(uuid) do
    archived?(PhoenixKitProjects.Projects.get_project(uuid))
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  defp archived?(_), do: false

  @admin_all_key "projects.admin_all"

  @visibilities ~w(private everyone)

  @doc """
  Project visibility — who can see it AT ALL, before any role question:

    * `"private"` (default) — the people and groups on the project, plus
      site admins.
    * `"everyone"` — anyone who can reach the Projects module. They come
      in as a VIEWER, so the same "who can do what" floors apply; being
      able to see a project is not being able to change it.

  Stored on the project (`settings["visibility"]`) and resolved by
  `effective_role/2`, so every surface that asks the resolver — the index,
  the counters, the page gates — honors it without its own special case.
  """
  @spec visibilities() :: [String.t()]
  def visibilities, do: @visibilities

  @spec visibility_of(map()) :: String.t()
  def visibility_of(project) do
    case project |> project_settings() |> Map.get("visibility") do
      v when v in @visibilities -> v
      _ -> "private"
    end
  end

  @doc "The sub-permission that grants power over projects you don't belong to."
  @spec admin_all_key() :: String.t()
  def admin_all_key, do: @admin_all_key

  # The site-admin path. This used to be bare module access, which made the
  # "projects" permission mean "do everything on every project" — checked
  # BEFORE membership, so a role granted the module purely to let its people
  # SEE their own projects silently got full power over all of them. It now
  # keys on the `projects.admin_all` sub-permission: the base key means "may
  # enter the module", this one means "administer projects you are not a
  # member of". Owner rides core's "*" wildcard, Admin is auto-granted the
  # sub-key at boot, and `PhoenixKitProjects.migrate_legacy/0` carries every
  # other role that already held the base key — so the split changes nobody's
  # access on an existing install, only what a NEW grant of "projects" means.
  # Deliberately NOT `Scope.can?/2`: that also requires the module to be
  # feature-ENABLED, which routes a settings read (DB-backed, ETS-cached)
  # into an authorization decision — a cache miss or DB blip rescues to
  # false and silently drops every admin mid-session. Module enablement is
  # already enforced where it belongs, at the tab/route layer. What is kept
  # from `can?/2` is the base-held rule: a dotted key is only effective
  # while its base is held, so an orphan row can't outlive a revoked grant.
  defp admin_override?(%Scope{} = scope) do
    Scope.has_module_access?(scope, @admin_all_key) and
      Scope.has_module_access?(scope, "projects")
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp admin_override?(_), do: false

  @doc """
  Does this subject hold `projects.admin_all` — the site-wide "administer
  projects you are not a member of" grant? Exposed so listing queries can
  skip narrowing for admins instead of re-deriving the rule.
  """
  @spec admin_all?(term()) :: boolean()
  def admin_all?(subject), do: admin_override?(subject)

  @doc """
  May this subject do `action` with API keys (`:create`, `:edit`,
  `:rotate`, `:revoke` — on keys that act for them — or `:manage`, on every
  key)? Each is its own sub-permission of `projects`
  (`projects.api_keys_<action>`), so a site can let someone rotate the key
  it gave them without letting them make more.
  """
  @spec api_keys?(term(), :create | :edit | :rotate | :revoke | :manage) :: boolean()
  def api_keys?(%Scope{} = scope, action)
      when action in [:create, :edit, :rotate, :revoke, :manage] do
    Scope.has_module_access?(scope, "projects") and
      Scope.has_module_access?(scope, "projects.api_keys_#{action}")
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def api_keys?(_subject, _action), do: false

  @manage_library_key "projects.manage_library"
  @settings_key "projects.settings"

  @doc "The sub-key that grants the task library's writes."
  @spec manage_library_key() :: String.t()
  def manage_library_key, do: @manage_library_key

  @doc "The sub-key that grants the module's settings page."
  @spec settings_key() :: String.t()
  def settings_key, do: @settings_key

  @doc """
  May this subject change the shared task LIBRARY — create, edit, delete,
  reorder and promote library tasks, and rename one from inside a project?
  A library task is used by every project that assigned it, so this is a
  site-level right (`projects.manage_library`), not a project role. A
  project's own one-off tasks are its members' business (`can?/5`).
  """
  #
  # These are WRITES to shared data, so the module must also be switched on:
  # a disabled Projects module changes nothing (`enabled?/0` never raises and
  # answers false on a failed read — failing closed is right for a write).
  @spec manage_library?(term()) :: boolean()
  def manage_library?(subject) do
    sub_key?(subject, @manage_library_key) and PhoenixKitProjects.enabled?()
  end

  @doc """
  May this subject open and change the module's settings
  (`projects.settings`)? Unlike `manage_library?/1` this check adds no
  "module enabled" condition of its own. Whether a disabled module's admin
  pages are reachable at all is core's admin mount gate's call (it refuses
  them in a host); re-enabling is core's Modules page, not this one.
  """
  @spec settings?(term()) :: boolean()
  def settings?(subject), do: sub_key?(subject, @settings_key)

  # Same rule as `admin_override?/1` and `api_keys?/2`: the sub-key AND its
  # base, read from the scope's permissions (which honour "*"), without
  # `Scope.can?/2`'s settings-backed enablement read.
  defp sub_key?(%Scope{} = scope, key) do
    Scope.has_module_access?(scope, "projects") and Scope.has_module_access?(scope, key)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp sub_key?(_subject, _key), do: false

  @doc """
  The projects this subject MANAGES — holds `:owner` or `:manager` on, the
  strongest of their direct membership and every group grant (the same two
  sources `effective_role/2` reads). An "everyone" project's open viewer
  seat never reaches manager, so it is not consulted.

  Built from the subject's own rows, never from every project: one read of
  their memberships plus `Grants.project_roles_for_user/1`'s fixed handful,
  however many projects they hold. Returns `[]` for a subject with no user.
  """
  @spec managed_project_uuids(term()) :: [binary()]
  def managed_project_uuids(subject) do
    case subject_user_uuid(subject) do
      nil ->
        []

      user_uuid ->
        direct =
          RepoHelper.repo().all(
            from(m in PhoenixKitProjects.Schemas.ProjectMember,
              where: m.user_uuid == ^user_uuid and m.role in ["owner", "manager"],
              select: m.project_uuid
            )
          )

        granted =
          for {project_uuid, role} <- PhoenixKitProjects.Grants.project_roles_for_user(user_uuid),
              role in ["owner", "manager"],
              do: project_uuid

        Enum.uniq(direct ++ granted)
    end
  rescue
    e ->
      Logger.warning("[Projects.Authz] managed_project_uuids failed: #{Exception.message(e)}")
      []
  catch
    :exit, _ -> []
  end

  @doc "The user uuid behind a scope, a user struct, or a bare uuid."
  @spec subject_user_uuid_of(term()) :: binary() | nil
  def subject_user_uuid_of(subject), do: subject_user_uuid(subject)

  @doc """
  May this subject reach the TEMPLATE library?

  Templates are library objects with no membership rows, so `can?/5`'s
  per-project resolution has nothing to work with and would lock everyone
  out. The rule is therefore module-level: hold the `projects` permission.

  This exists because "templates stay behind the admin route" is not a
  rule the module can rely on. Every one of these pages is also the root
  LiveView of an EMBED, mounted off-router with a host-supplied session,
  where core's admin `on_mount` never runs — so an exemption phrased as
  "skip the check for templates" meant no check at all, for anyone,
  including a session with no identity.
  """
  @spec can_use_templates?(term()) :: boolean()
  def can_use_templates?(%Scope{} = scope) do
    Scope.has_module_access?(scope, "projects")
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def can_use_templates?(_), do: false

  # ── Member resolution (Step 5) ──────────────────────────────────────
  #
  # role floor ∨ relationship grant, with the project's "who can X"
  # settings overrides. Fail-closed at every unknown.

  # Minimum role per action — the boss's default matrix (2026-08-05).
  # An action absent here resolves ONLY via admin override (fail-closed
  # for members) — extensions' custom permission_actions land as :member
  # floor when they declare them (future refinement).
  # Minimum role per action. The default is DELIBERATELY OPEN: once someone
  # is on a project — as a member or through a team, department, or site
  # role — they can do the work, and a project tightens what it cares about
  # in its own "who can do what" panel. A permission model nobody asked for
  # is friction, not safety.
  #
  # The exceptions are the actions that don't change work but change the
  # CONTAINER — settings, membership, modules, archiving, deletion. Those
  # stay with owners: "no restrictions on the work" is not the same as
  # "any viewer may delete the project", and there is no undo for the last
  # one. They are not overridable either.
  @role_floors %{
    view: :viewer,
    create_tasks: :viewer,
    edit_tasks: :viewer,
    delete_tasks: :viewer,
    assign_tasks: :viewer,
    update_status: :viewer,
    log_time: :viewer,
    log_time_for_others: :viewer,
    comment: :viewer,
    upload_files: :viewer,
    set_health: :viewer,
    manage_members: :owner,
    manage_modules: :owner,
    edit_settings: :owner,
    archive_project: :owner,
    delete_project: :owner
  }

  # Per-project overridable floors — the "who can do what" rows. Every
  # WORK action is tunable now that the defaults are open: the panel's job
  # is to let a project restrict, so it has to cover the things a project
  # would want to restrict. The container-level actions above are not here
  # on purpose.
  @choices %{"anyone" => :viewer, "members" => :member, "managers" => :manager}

  @overridable Map.new(
                 ~w(create_tasks edit_tasks delete_tasks assign_tasks update_status
                    log_time log_time_for_others comment upload_files set_health)a,
                 fn action -> {action, {Atom.to_string(action), @choices}} end
               )

  @role_rank %{owner: 0, manager: 1, member: 2, viewer: 3}

  # A sub-project is read by whoever can read a project above it (Max,
  # 2026-11-25: the parent's page already shows its tasks in the inset, and
  # its Open link led to "Project not found"). Only `:view` is inherited:
  # every other action follows the sub-project's own roles, so a parent's
  # viewer seat (which the default floors let edit) never becomes one here.
  defp member_can?(subject, uuid, :view, record) when is_binary(uuid) do
    case PhoenixKitProjects.Projects.get_project(uuid) do
      %Project{} = project -> member_can?(subject, project, :view, record)
      nil -> false
    end
  rescue
    _ -> false
  end

  defp member_can?(subject, project, :view, record) do
    own_can?(subject, project, :view, record) or
      (not template?(project) and inherited_view?(subject, project))
  end

  defp member_can?(subject, project, action, record),
    do: own_can?(subject, project, action, record)

  # Never through a template: a real project cannot sit under one by the
  # app's own paths, but an update that turned a live parent into a
  # template would otherwise hand its old members a way in (codex).
  defp inherited_view?(subject, project) do
    case project_uuid_of(project) do
      nil ->
        false

      uuid ->
        # Nearest first, and no further than the first template on the way
        # up: what sits above a template is not this project's line.
        uuid
        |> PhoenixKitProjects.Projects.parent_chain()
        |> Enum.reverse()
        |> Enum.take_while(&(&1.is_template != true))
        # Roles only: the flag's grant for a project above answers as the one
        # already asked for this project (the same tree, or a part of it).
        |> Enum.any?(&role_can?(subject, &1, :view, nil))
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp template?(%{is_template: true}), do: true
  defp template?(_), do: false

  defp project_uuid_of(%{uuid: uuid}) when is_binary(uuid), do: uuid
  defp project_uuid_of(uuid) when is_binary(uuid), do: uuid
  defp project_uuid_of(_), do: nil

  defp role_can?(subject, project, action, record) do
    case subject_user_uuid(subject) do
      nil ->
        false

      user_uuid ->
        # The subject itself, not just its uuid: a scope answers the open
        # seat's module check from its cached permissions, with no read.
        role = effective_role(project, reach_subject(subject, user_uuid))

        # No role at all — but an assignee may still act on their OWN
        # task. Checked here rather than skipped so a task handed to
        # someone outside the project still works, as it always has.
        role_allows?(role, project, action) or relationship_grant?(user_uuid, action, record)
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp role_allows?(nil, _project, _action), do: false

  defp role_allows?(role, project, action),
    do: meets_floor?(role, floor_for(project, action))

  # The roles' answer, else the `assignee_access` flag's.
  defp own_can?(subject, project, action, record) do
    role_can?(subject, project, action, record) or
      case subject_user_uuid(subject) do
        nil -> false
        user_uuid -> assignee_grant?(user_uuid, project, action, record)
      end
  end

  @doc """
  The rows among `rows` the subject may do `action` on, as a set of uuids —
  what `can?/4` answers for each, without a read per row. The project's own
  answer (admin override, role floor) is asked once; only when it is "no" do
  the rows' own assignees decide (`:update_status` and `:log_time`: a task's
  person may act on it), their accounts read for all rows together. `role:` is
  the subject's role on the project, where it is read already
  (`can_with_role?/4`).
  """
  @spec can_each(term(), map() | nil, atom(), [map()], keyword()) :: MapSet.t(binary())
  def can_each(subject, project, action, rows, opts \\ [])
  def can_each(_subject, _project, _action, [], _opts), do: MapSet.new()
  def can_each(_subject, nil, _action, _rows, _opts), do: MapSet.new()

  def can_each(subject, project, action, rows, opts) when is_atom(action) and is_list(rows) do
    cond do
      archived_read_only?(project, action) ->
        MapSet.new()

      project_answer(subject, project, action, opts) ->
        MapSet.new(rows, & &1.uuid)

      action in [:update_status, :log_time] ->
        MapSet.union(
          assigned_to_subject(subject, rows),
          assignee_each(subject, project, action, rows)
        )

      true ->
        assignee_each(subject, project, action, rows)
    end
  end

  defp project_answer(subject, project, action, opts) do
    case Keyword.fetch(opts, :role) do
      {:ok, role} -> can_with_role?(subject, project, role, action)
      :error -> can?(subject, project, action)
    end
  end

  @doc """
  Whether what `subject` may do with `record` comes from `assignee_access`
  alone: the flag's grant and nothing else — no role, no admin override.
  For a surface that asks a second project's floor beside the record's own
  (a sub-project's task drawn on the page above it), so the flag's grant
  works there and no other right is widened.
  """
  @spec assignee_may?(term(), map() | binary() | nil, atom(), map() | nil) :: boolean()
  def assignee_may?(subject, project, action, record) when is_atom(action) do
    case subject_user_uuid(subject) do
      nil ->
        false

      user_uuid ->
        not archived_read_only?(project, action) and
          assignee_grant?(user_uuid, project, action, record)
    end
  end

  @doc "Whether `assignee_access` acts on `project` (`AssigneeAccess.flagged?/1`)."
  @spec assignee_access?(map() | binary() | nil) :: boolean()
  def assignee_access?(project), do: AssigneeAccess.flagged?(project)

  @doc "`AssigneeAccess.state/1`: `assignee_access?/1`, saying when it cannot tell."
  @spec assignee_access_state(map() | binary() | nil) :: :on | :off | :unknown
  def assignee_access_state(project), do: AssigneeAccess.state(project)

  @doc "`assignee_may?/4` for many rows of one project, as a set of uuids."
  @spec assignee_each(term(), map() | nil, atom(), [map()]) :: MapSet.t(binary())
  def assignee_each(subject, project, action, rows) do
    with true <- action in AssigneeAccess.task_actions(),
         false <- archived_read_only?(project, action),
         user_uuid when is_binary(user_uuid) <- subject_user_uuid(subject) do
      AssigneeAccess.tasks_among(user_uuid, project, rows)
    else
      _ -> MapSet.new()
    end
  end

  # The flagged grant (`AssigneeAccess`): `:view` of the tree, or one of the
  # task actions on a task of this very project.
  defp assignee_grant?(user_uuid, project, :view, _record),
    do: AssigneeAccess.view?(user_uuid, project)

  defp assignee_grant?(user_uuid, project, action, %{uuid: uuid} = record)
       when action in [:update_status, :log_time, :comment] do
    MapSet.member?(AssigneeAccess.tasks_among(user_uuid, project, [record]), uuid)
  end

  defp assignee_grant?(_user_uuid, _project, _action, _record), do: false

  defp assigned_to_subject(subject, rows) do
    case subject_user_uuid(subject) do
      user_uuid when is_binary(user_uuid) -> assigned_to(user_uuid, rows)
      _ -> MapSet.new()
    end
  end

  defp assigned_to(user_uuid, rows) do
    persons_by_row =
      rows
      |> with_assignees()
      |> Map.new(fn row ->
        {row.uuid, for({"person", uuid} <- PhoenixKitProjects.AssigneeSet.keys(row), do: uuid)}
      end)

    accounts =
      persons_by_row
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()
      |> PhoenixKitProjects.People.user_uuid_by_person()

    for {row_uuid, persons} <- persons_by_row,
        Enum.any?(persons, &(Map.get(accounts, &1) == user_uuid)),
        into: MapSet.new(),
        do: row_uuid
  end

  # The rows' assignee sets, read together for the rows that do not carry
  # them (a row without them would read its own, one by one).
  defp with_assignees(rows) do
    {loaded, bare} =
      Enum.split_with(rows, fn row ->
        is_list(Map.get(row, :assignee_links)) or is_list(Map.get(row, :assignee_keys))
      end)

    loaded ++ PhoenixKitProjects.AssigneeSet.preload(bare)
  end

  @doc """
  May a principal holding `role` on `project` perform `action`? The floor
  check alone — no membership lookup, no relationship grant, no admin
  override — for a principal that IS its role: a project API key
  (`Schemas.ApiKey`), whose role is stored on the key rather than resolved
  from a person. `role` may be an atom or its string; an unknown role or
  action is a hard no.
  """
  @spec can_role?(map() | nil, atom() | String.t(), atom()) :: boolean()
  def can_role?(project, role, action) when is_atom(action) do
    case to_role_atom(role) do
      nil ->
        false

      role_atom ->
        not is_nil(project) and not archived_read_only?(project, action) and
          meets_floor?(role_atom, floor_for(project, action))
    end
  rescue
    _ -> false
  end

  def can_role?(_project, _role, _action), do: false

  @doc """
  The role a user effectively holds on a project: the STRONGEST of their
  direct membership and every group grant that matches them (their teams,
  their departments, their site roles). Always an ATOM from `roles/0`, or
  nil when nothing matches.

  Additive by design — a group grant can raise someone's role, but a
  direct row never silently lowers what a group already gave them.
  Specificity-wins would make ADDING a grant a revocation. See
  `PhoenixKitProjects.Grants`.

  The second argument is a user uuid or that user's `%Scope{}`; the scope
  is preferred where the caller has one, since it answers the open seat's
  module check (`module_reacher?/1`) without a read.
  """
  @spec effective_role(map() | binary(), binary() | Scope.t()) :: atom() | nil
  def effective_role(project, %Scope{} = scope) do
    case subject_user_uuid(scope) do
      nil -> nil
      user_uuid -> resolve_role(project, user_uuid, scope)
    end
  end

  def effective_role(project, user_uuid) when is_binary(user_uuid),
    do: resolve_role(project, user_uuid, user_uuid)

  def effective_role(_project, _user_uuid), do: nil

  @doc """
  `effective_role/2` for one user on many projects (structs), in a fixed
  number of reads whatever their number: the user's memberships once, their
  group grants once, and the module check once when any project is open to
  everyone. `%{project_uuid => role | nil}`. For lists that would otherwise
  ask per project (a personal API key's grants, codex 2026-11-26).
  """
  @spec effective_roles([map()], term()) :: %{
          binary() => :owner | :manager | :member | :viewer | nil
        }
  def effective_roles(projects, %Scope{} = scope) when is_list(projects) do
    case subject_user_uuid(scope) do
      nil -> Map.new(projects, &{&1.uuid, nil})
      user_uuid -> roles_on(projects, user_uuid, scope)
    end
  end

  def effective_roles(projects, user_uuid) when is_list(projects) and is_binary(user_uuid),
    do: roles_on(projects, user_uuid, user_uuid)

  def effective_roles(projects, _user_uuid) when is_list(projects),
    do: Map.new(projects, &{&1.uuid, nil})

  # `reach` answers the "everyone" condition, as in `resolve_role/3`: the
  # scope when there is one (codex, 2026-11-26: a scope got nil everywhere).
  defp roles_on(projects, user_uuid, reach) do
    uuids = Enum.map(projects, & &1.uuid)
    direct = PhoenixKitProjects.Members.roles_of(uuids, user_uuid)
    group = PhoenixKitProjects.Grants.project_roles_for_user(user_uuid)

    open =
      if Enum.any?(projects, &(visibility_of(&1) == "everyone")) and module_reacher?(reach),
        do: :viewer

    Map.new(projects, fn project ->
      open_here = if visibility_of(project) == "everyone", do: open

      role =
        [direct[project.uuid], group[project.uuid], open_here]
        |> Enum.map(&to_role_atom/1)
        |> Enum.reject(&is_nil/1)
        |> case do
          [] -> nil
          roles -> Enum.min_by(roles, &Map.fetch!(@role_rank, &1))
        end

      {project.uuid, role}
    end)
  rescue
    _ -> Map.new(projects, &{&1.uuid, nil})
  catch
    :exit, _ -> Map.new(projects, &{&1.uuid, nil})
  end

  defp resolve_role(project, user_uuid, reach) do
    direct = PhoenixKitProjects.Members.role_of(project, user_uuid)
    group = PhoenixKitProjects.Grants.group_role_of(project, user_uuid)

    # An "everyone" project hands every MODULE-REACHER a viewer seat — what
    # the access panel promises ("anyone with access to the Projects
    # module"). Not every account: the user dashboard is membership-gated
    # with no module key, so without this check a shop customer could open
    # (and, under the open default floors, edit) such a project. It is the
    # weakest possible role, so it can only ever ADD access — someone who
    # is also a manager through their team stays a manager. Asked last and
    # only for an open project: the uuid form costs a scope build.
    open =
      if visibility_of(project) == "everyone" and module_reacher?(reach), do: :viewer

    # The two sources disagree on representation — memberships resolve to
    # atoms, grant rows are strings straight off the column — and
    # meets_floor?/2 ranks atoms, so normalize before comparing rather
    # than letting a string reach Map.fetch!/2.
    [direct, group, open]
    |> Enum.map(&to_role_atom/1)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      roles -> Enum.min_by(roles, &Map.fetch!(@role_rank, &1))
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc """
  May this subject enter the Projects module — the base `projects` key, or
  the superadmin `"*"`, which `Scope` folds in? Takes a `%Scope{}` (answered
  from its cached permissions) or a user uuid (an active account whose
  scope holds the key; one scope build). Fail-closed.

  This is the condition on an "everyone" project's open viewer seat. It is
  not asked of members: a member reaches their projects on the user
  dashboard without the module key, by design.
  """
  @spec module_reacher?(Scope.t() | binary() | nil) :: boolean()
  def module_reacher?(%Scope{} = scope), do: Scope.has_module_access?(scope, "projects")

  def module_reacher?(user_uuid) when is_binary(user_uuid) do
    case Auth.get_user(user_uuid) do
      %{is_active: true} = user ->
        user |> Scope.for_user() |> module_reacher?()

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def module_reacher?(_), do: false

  defp reach_subject(%Scope{} = scope, _user_uuid), do: scope
  defp reach_subject(_subject, user_uuid), do: user_uuid

  defp to_role_atom(role) when is_atom(role) do
    if role in @roles, do: role
  end

  defp to_role_atom(role) when is_binary(role) do
    Enum.find(@roles, fn r -> Atom.to_string(r) == role end)
  end

  defp to_role_atom(_), do: nil

  defp floor_for(project, action) do
    default = Map.get(@role_floors, action) || extension_floor(action)

    case Map.get(@overridable, action) do
      nil ->
        default

      {settings_key, choices} ->
        override =
          project
          |> project_settings()
          |> Map.get("authz", %{})
          |> Map.get(settings_key)

        Map.get(choices, override, default)
    end
  end

  # An action an installed extension declares in its `permission_actions`
  # (the CRM's `log_interaction`) floors at member — "no restrictions on
  # the work" applies to an extension's work too. Anything undeclared
  # stays nil: fail-closed.
  defp extension_floor(action) do
    declared? =
      Extensions.Registry.list()
      |> Enum.any?(fn ext ->
        Enum.any?(ext.permission_actions, &(to_string(&1) == to_string(action)))
      end)

    if declared?, do: :member, else: nil
  rescue
    _ -> nil
  end

  defp meets_floor?(_role, nil), do: false

  defp meets_floor?(role, floor) do
    Map.fetch!(@role_rank, role) <= Map.fetch!(@role_rank, floor)
  end

  # Relationship grants: the ASSIGNEE of a task may move its status and log
  # time on it, whatever their project role (Jira's "Current assignee"
  # precedent). The record is the assignment; the staff person resolves to
  # a core user via `person.user_uuid` (nil-safe at every hop).
  defp relationship_grant?(user_uuid, action, record)
       when action in [:update_status, :log_time] do
    user_uuid in assignee_user_uuids(record)
  end

  defp relationship_grant?(_user_uuid, _action, _record), do: false

  # A task names its people directly (V29: any of several persons; a
  # team's or department's members are not granted this way).
  defp assignee_user_uuids(%PhoenixKitProjects.Schemas.Assignment{} = a) do
    persons =
      a |> PhoenixKitProjects.AssigneeSet.keys() |> Enum.filter(&match?({"person", _}, &1))

    PhoenixKitProjects.People.user_uuids_for(persons)
  end

  defp assignee_user_uuids(%{assigned_person: %{user_uuid: user_uuid}})
       when is_binary(user_uuid),
       do: [user_uuid]

  defp assignee_user_uuids(_), do: []

  defp subject_user_uuid(%Scope{user: %{uuid: uuid}}) when is_binary(uuid), do: uuid
  defp subject_user_uuid(%{uuid: uuid}) when is_binary(uuid), do: uuid
  defp subject_user_uuid(uuid) when is_binary(uuid), do: uuid
  defp subject_user_uuid(_), do: nil

  defp project_settings(%{settings: settings}) when is_map(settings), do: settings
  defp project_settings(_), do: %{}

  @doc """
  The overridable "who can X" catalog for the settings UI:
  `[{action, settings_key, [{label_choice, value}]}]`-shaped data.
  """
  @spec overridable_actions() :: [map()]
  def overridable_actions do
    Enum.map(@overridable, fn {action, {key, choices}} ->
      %{
        action: action,
        settings_key: key,
        choices: Map.keys(choices) |> Enum.sort(),
        default: default_choice(action, choices)
      }
    end)
  end

  # Which choice string the action's DEFAULT floor corresponds to, so a UI
  # can show the inherited answer instead of inventing one — and so callers
  # can skip writing an override that changes nothing.
  defp default_choice(action, choices) do
    floor = Map.get(@role_floors, action)

    Enum.find_value(choices, fn {choice, role} -> if role == floor, do: choice end)
  end

  @doc """
  The choice a project currently resolves to for each overridable action —
  its stored override, or the default floor's choice when unset.
  """
  @spec current_overrides(map()) :: %{String.t() => String.t()}
  def current_overrides(project) do
    stored = project |> project_settings() |> Map.get("authz", %{})

    Map.new(overridable_actions(), fn %{settings_key: key, default: default} ->
      {key, Map.get(stored, key, default)}
    end)
  end

  @doc """
  Writes the per-project "who can X" floors (`settings["authz"]`).

  Only known action keys with known choice values are accepted; anything
  else is dropped rather than stored, and an unknown value would in any
  case resolve back to the default floor in `floor_for/2`.

  Like `Features.set_flags/3` this is an ATOMIC targeted merge, not a
  read-merge-write of the whole `settings` map: the column is shared with
  the features key, and writing a map built from a possibly-stale struct
  silently clobbers concurrent writes to its siblings.
  """
  @spec set_overrides(Project.t(), map(), keyword()) :: {:ok, Project.t()} | {:error, :not_found}
  def set_overrides(%Project{} = project, overrides, opts \\ []) when is_map(overrides) do
    valid = Map.new(@overridable, fn {_action, {key, choices}} -> {key, choices} end)

    accepted =
      overrides
      |> Enum.filter(fn {k, v} ->
        is_binary(k) and is_binary(v) and Map.has_key?(valid, k) and
          Map.has_key?(Map.fetch!(valid, k), v)
      end)
      |> Map.new()

    if accepted == %{} do
      {:ok, project}
    else
      query =
        from(p in Project,
          where: p.uuid == ^project.uuid,
          update: [
            set: [
              settings:
                fragment(
                  """
                  jsonb_set(
                    COALESCE(settings, '{}'::jsonb),
                    '{authz}',
                    COALESCE(settings->'authz', '{}'::jsonb) || ?::jsonb
                  )
                  """,
                  ^accepted
                ),
              updated_at: fragment("NOW()")
            ]
          ],
          select: p
        )

      {1, [updated]} = RepoHelper.repo().update_all(query, [])

      Activity.log("projects.permissions_changed",
        actor_uuid: Keyword.get(opts, :actor_uuid),
        resource_type: "project",
        resource_uuid: project.uuid,
        metadata: %{"changed" => accepted}
      )

      {:ok, updated}
    end
  rescue
    e in [MatchError, Postgrex.Error] ->
      Logger.warning("[Projects.Authz] set_overrides failed: #{Exception.message(e)}")
      {:error, :not_found}
  end
end
