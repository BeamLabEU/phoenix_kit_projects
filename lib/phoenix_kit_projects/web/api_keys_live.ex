defmodule PhoenixKitProjects.Web.ApiKeysLive do
  @moduledoc """
  Projects → API keys (chain V24): every key a person has, and what each
  may do in each project (Max, 2026-10-15: "some kind of configuration
  thing outside of projects, where then we can set up permissions and what
  they can see and do per project").

  A key acts for a person by default (it can never do more than that
  person could; administrators may also make shared keys for a runner
  with no person behind it). Its access is a list of projects, each with a
  grid of areas set to none / read / write (`PhoenixKitProjects.ApiAccess`)
  — presets fill the grid in one click — and whether it covers that
  project's sub-projects. One project is the key's HOME: where an API call
  without `project` acts.

  Who may do what is permissions (`Authz.api_keys?/2`): with "Manage
  everyone's API keys" a person sees and manages every key and may make
  keys for anyone or for nobody (shared); otherwise they see their own keys
  and do with them only what "Create", "Change access", "Rotate" and
  "Revoke" allow, plus — as a project's owner — the row of any key on
  their project (and its usage), which they may change or remove. Every change is confirmed with
  a flash, as core's settings pages do. A project's own pages only show
  the keys that reach it and link here.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitProjects.Gettext
  use PhoenixKitProjects.Web.Components

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{ApiAccess, ApiKeys, ApiUsage, Authz, L10n, Paths, Projects}
  alias PhoenixKitProjects.Schemas.{ApiKey, Assignment, Project}
  alias PhoenixKitProjects.Web.Api.Docs
  alias PhoenixKitProjects.Web.{ApiKeyPanel, ApiKeysFilters, ApiKeysUsage, ListUi, ProjectApiLive}
  alias PhoenixKitProjects.Web.Components.ConfirmAction
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers
  alias PhoenixKitWeb.TableColumns

  @default_wrapper_class "flex flex-col mx-auto max-w-5xl px-4 py-6 gap-6"

  # How far back each key's one-line usage looks, in UTC days.
  @usage_days 30

  @impl true
  def mount(params, session, socket) do
    WebHelpers.maybe_put_locale(session)
    scope = socket.assigns[:phoenix_kit_current_scope]
    me = Authz.subject_user_uuid_of(scope)

    {:ok,
     socket
     |> WebHelpers.assign_embed_state(session)
     |> WebHelpers.assign_embed_user(session)
     |> assign(
       page_title: gettext("API keys"),
       wrapper_class: Map.get(session, "wrapper_class", @default_wrapper_class),
       me: me,
       new_key_person: nil,
       api_token: nil,
       open_grid: nil,
       new_key: %{"project" => params["project"]},
       key_totals: %{},
       u: nil,
       add_drafts: %{},
       show_column_modal: false,
       key_params: %{}
     )
     |> put_rights()
     |> then(fn socket ->
       assign(socket,
         figures: ListUi.load_columns(socket, ApiKeysUsage.figures_spec()),
         task_columns: ListUi.load_columns(socket, ApiKeysUsage.task_columns_spec())
       )
     end)
     |> load()}
  end

  # The page's rights, derived from the scope core keeps current. Core
  # refreshes `phoenix_kit_current_scope` when the viewer's roles change and
  # then calls `phoenix_kit_scope_changed/1`, so a right revoked mid-session
  # stops working on the open page instead of lasting until a reload.
  # "Admin" on this page is the API key right, not projects' admin_all: who
  # may see and manage every key (`projects.api_keys_manage`).
  defp put_rights(socket) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    assign(socket,
      scope: scope,
      admin?: Authz.api_keys?(scope, :manage),
      can: Map.new(~w(create edit rotate revoke)a, &{&1, Authz.api_keys?(scope, &1)})
    )
  end

  @doc false
  def phoenix_kit_scope_changed(socket) do
    socket = socket |> put_rights() |> load()

    case socket.assigns[:live_action] do
      :usage -> load_usage(socket)
      _ -> refilter(socket)
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      case params["project"] do
        uuid when is_binary(uuid) -> update(socket, :new_key, &Map.put(&1, "project", uuid))
        _ -> socket
      end

    case socket.assigns.live_action do
      :usage ->
        {:noreply,
         socket
         |> assign(page_title: gettext("API key usage"), usage_params: params)
         |> load_usage()}

      _ ->
        {:noreply,
         socket
         |> assign(
           page_title: gettext("API keys"),
           key_params: Map.take(params, ApiKeysFilters.fields())
         )
         |> refilter()}
    end
  end

  # Which keys the list shows (`ApiKeysFilters`): the filters only above
  # its threshold, each only when it tells keys apart.
  defp refilter(socket) do
    rows = socket.assigns.rows

    if ApiKeysFilters.shown?(rows) do
      filters = ApiKeysFilters.from_params(socket.assigns.key_params, rows)

      assign(socket,
        key_filters: filters,
        key_filter_options:
          ApiKeysFilters.options(rows,
            admin?: socket.assigns.admin?,
            names: socket.assigns.user_names,
            projects: socket.assigns.projects_by_uuid
          ),
        shown_rows: ApiKeysFilters.apply(rows, filters)
      )
    else
      assign(socket,
        key_filters: %{},
        key_filter_options: nil,
        shown_rows: ApiKeysFilters.apply(rows, %{})
      )
    end
  end

  # Whose keys this page shows (Max, 2026-10-19: "this is a page for an
  # admin to manage the keys… if you set up the permissions just right, you
  # could allow someone to manage the API keys for their project"):
  #
  #   * an administrator (`admin_all`): every key, all of it;
  #   * anyone else: their own keys, all of them — and the keys that reach
  #     a project they own (`:manage_modules`, the right the project's own
  #     API page already uses), showing and changing only those projects'
  #     rows, and only those projects' usage. Rotate, revoke, adding a
  #     project and the default stay the key's person's and admins'.
  defp load(socket) do
    %{me: me, admin?: admin?} = socket.assigns
    owned = if admin?, do: [], else: owned_projects(socket)

    keys =
      if admin? do
        ApiKeys.list_all()
      else
        others = owned |> ApiKeys.list_for_projects() |> Enum.reject(& &1.revoked_at)

        (ApiKeys.list_mine(me) ++ others)
        |> Enum.uniq_by(& &1.uuid)
        |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
      end

    socket = assign(socket, owned: owned)

    # One read of every key's grants and one of the projects each person
    # (or, for a shared key, the site) may give a key — not a pair per key.
    grants_by_key = ApiKeys.grants_by_key(keys)
    options = project_options(socket, keys)

    rows =
      Enum.map(keys, fn key ->
        grants = Map.get(grants_by_key, key.uuid, [])
        whole? = editable?(socket, key)
        edit? = may?(socket, key, :edit)

        %{
          key: key,
          grants:
            if(whole?,
              do: grants,
              else: Enum.filter(grants, &(&1.project_uuid in owned))
            ),
          editable?: whole?,
          edit?: edit?,
          rotate?: may?(socket, key, :rotate),
          revoke?: may?(socket, key, :revoke),
          manageable:
            if(edit?,
              do: Enum.map(grants, & &1.project_uuid),
              else: grants |> Enum.map(& &1.project_uuid) |> Enum.filter(&(&1 in owned))
            ),
          addable: addable(socket, key, grants, options)
        }
      end)

    project_names =
      rows
      |> Enum.flat_map(fn r -> Enum.map(r.grants, & &1.project_uuid) end)
      |> Enum.uniq()
      |> Projects.get_projects()

    assign(socket,
      rows: rows,
      key_totals:
        keys
        |> Enum.map(& &1.uuid)
        |> ApiUsage.rows(@usage_days)
        |> Enum.filter(&usage_visible?(socket, rows, &1))
        |> ApiUsage.by_key(),
      projects_by_uuid: project_names,
      my_projects: Map.get(options, me) || projects_for(me),
      all_projects: Map.get(options, nil, []),
      user_names:
        rows |> Enum.map(& &1.key.user_uuid) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> names()
    )
    |> refilter()
  end

  # The projects whose keys the viewer may manage: those they own.
  defp owned_projects(socket) do
    socket.assigns.me
    |> projects_for()
    |> Enum.filter(&Authz.can?(socket.assigns.scope, &1, :manage_modules))
    |> Enum.map(& &1.uuid)
  rescue
    _ -> []
  end

  # A usage row the viewer may see: all of a key they manage whole, else
  # only its rows in projects they own.
  defp usage_visible?(socket, rows, %{key: key_uuid, project: project_uuid}) do
    case Enum.find(rows, &(&1.key.uuid == key_uuid)) do
      %{editable?: true} -> true
      %{} -> project_uuid in socket.assigns.owned
      nil -> false
    end
  end

  # The projects a person may give a key access to: those they can see
  # (a personal key can never do more than its person anyway). Templates
  # are not worked in.
  defp projects_for(nil), do: []

  defp projects_for(user_uuid) do
    [viewer: user_uuid, include_subprojects: true]
    |> Projects.list_projects()
    |> Enum.reject(& &1.is_template)
  rescue
    _ -> []
  end

  # The projects a shared key may be given: any, for whoever manages every key.
  defp site_options(socket),
    do:
      if(socket.assigns.admin?,
        do: Enum.reject(Projects.list_projects(include_subprojects: true), & &1.is_template),
        else: []
      )

  # The projects each key of a page may be given, read once per
  # distinct person: `%{user_uuid | nil => [project]}`, nil being the site
  # (shared keys, administrators only) and the viewer's own list always
  # present. Only keys the viewer may edit need an answer.
  defp project_options(socket, keys) do
    me = socket.assigns.me

    keys
    |> Enum.filter(&(is_nil(&1.revoked_at) and may?(socket, &1, :edit)))
    |> Enum.map(& &1.user_uuid)
    |> then(&[me | &1])
    |> Enum.uniq()
    |> Map.new(fn
      nil -> {nil, site_options(socket)}
      user_uuid -> {user_uuid, projects_for(user_uuid)}
    end)
    |> Map.put_new_lazy(nil, fn -> site_options(socket) end)
  end

  # The projects a key's "Add a project" offers: what it may be given,
  # minus what it already has.
  defp addable(socket, %ApiKey{revoked_at: nil} = key, grants, options) do
    if may?(socket, key, :edit) do
      granted = MapSet.new(grants, & &1.project_uuid)

      for p <- Map.get(options, key.user_uuid, []), not MapSet.member?(granted, p.uuid) do
        {Project.localized_name(p, L10n.current_content_lang()), p.uuid}
      end
    else
      []
    end
  end

  defp addable(_socket, _key, _grants, _options), do: []

  defp names(uuids), do: Map.new(uuids, &{&1, ApiKeyPanel.user_name(&1)})

  # Whose key the viewer sees whole: their own, and every key for whoever
  # manages all of them. Whoever MADE a key for somebody else does not keep
  # a hand on it — it is that person's now.
  defp editable?(socket, %ApiKey{} = key) do
    me = socket.assigns.me
    socket.assigns.admin? or (is_binary(me) and key.user_uuid == me)
  end

  # May the viewer do `action` (`:edit`, `:rotate`, `:revoke`) with this
  # key: on every key with "Manage everyone's API keys", on a key that acts
  # for them with that action's own permission.
  defp may?(socket, %ApiKey{} = key, action) do
    me = socket.assigns.me

    socket.assigns.admin? or
      (is_binary(me) and key.user_uuid == me and Map.get(socket.assigns.can, action, false))
  end

  # ── events ─────────────────────────────────────────────────────────

  @confirmable ~w(rotate revoke remove_grant)

  @impl true
  # An action that asks first through core's confirm modal
  # (`Components.ConfirmAction`); only these events may be put behind it.
  def handle_event("request_confirm", params, socket),
    do: {:noreply, ConfirmAction.request(socket, params, @confirmable)}

  def handle_event("confirm_action_cancel", _params, socket),
    do: {:noreply, ConfirmAction.clear(socket)}

  def handle_event("confirm_action_ok", _params, socket) do
    case ConfirmAction.take(socket) do
      {nil, socket} -> {:noreply, socket}
      {%{event: event, params: params}, socket} -> handle_event(event, params, socket)
    end
  end

  # Core's column picker on the Usage page: which figures show (the cards,
  # the chart switch, each key's line) and which columns the tasks table
  # has — each viewer's own choice, saved by `TableColumns`.
  def handle_event("open_column_modal", _params, socket),
    do: {:noreply, assign(socket, show_column_modal: true)}

  def handle_event("hide_column_modal", _params, socket),
    do: {:noreply, assign(socket, show_column_modal: false)}

  def handle_event("reset_columns", params, socket) do
    socket =
      TableColumns.handle_event(
        "reset_columns",
        params,
        socket,
        ApiKeysUsage.figures_spec(),
        :figures
      )

    socket =
      TableColumns.handle_event(
        "reset_columns",
        params,
        socket,
        ApiKeysUsage.task_columns_spec(),
        :task_columns
      )

    {:noreply, reload_usage(socket)}
  end

  def handle_event(event, %{"section" => section} = params, socket)
      when event in ~w(add_column remove_column reorder_columns) do
    {spec, name} =
      case section do
        "tasks" -> {ApiKeysUsage.task_columns_spec(), :task_columns}
        _ -> {ApiKeysUsage.figures_spec(), :figures}
      end

    {:noreply, reload_usage(TableColumns.handle_event(event, params, socket, spec, name))}
  end

  def handle_event("key_filter", params, socket) do
    params =
      socket.assigns.key_filters
      |> Map.merge(Map.take(params, ~w(status kind person project)))

    {:noreply, push_patch(socket, to: Paths.api_keys_list(params))}
  end

  def handle_event("key_search", params, socket) do
    q =
      case params["q"] || params["search"] do
        q when is_binary(q) -> q
        _ -> ""
      end

    {:noreply,
     push_patch(socket,
       to: Paths.api_keys_list(Map.put(socket.assigns.key_filters, "q", q)),
       replace: true
     )}
  end

  def handle_event("usage_filter", params, socket) do
    u = socket.assigns.u

    {:noreply,
     push_patch(socket,
       to:
         Paths.api_keys_usage(
           days: params["days"] || u.days,
           key: blank_to_nil(params["key"]),
           metric: u.metric
         )
     )}
  end

  def handle_event("draft_key", %{"key" => params}, socket) do
    {:noreply, assign(socket, new_key: params)}
  end

  def handle_event("draft_grant", %{"grant" => %{"key" => key_uuid} = params}, socket) do
    {:noreply, update(socket, :add_drafts, &Map.put(&1, key_uuid, params))}
  end

  # "Acts for" someone else (whoever manages every key): searched as it is
  # typed, with core's picker; the pick is kept beside the form's draft.
  def handle_event("person_search", %{"q" => q} = params, socket) do
    rows =
      if socket.assigns.admin? do
        q
        |> to_string()
        |> Auth.search_users()
        |> Enum.map(fn u ->
          %{kind: "user", uuid: u.uuid, label: ApiKeyPanel.user_name(u), sublabel: u.email}
        end)
      else
        []
      end

    {:noreply,
     push_event(socket, "person_results", %{
       q: q,
       results: rows,
       has_more: false,
       id: params["id"]
     })}
  end

  def handle_event("person_pick", %{"uuid" => uuid, "label" => label} = params, socket) do
    socket = push_event(socket, "person_staged", %{id: params["id"]})

    if socket.assigns.admin?,
      do: {:noreply, assign(socket, new_key_person: %{uuid: uuid, label: label})},
      else: {:noreply, socket}
  end

  def handle_event("person_unpick", _params, socket),
    do: {:noreply, assign(socket, new_key_person: nil)}

  # A new key: its person is the viewer, or — for whoever manages every
  # key — someone picked, or nobody (shared). Making one needs "Create API
  # keys" (or managing every key).
  def handle_event("create_key", %{"key" => params}, socket) do
    me = socket.assigns.me
    shared? = params["kind"] == "shared" and socket.assigns.admin?
    person = key_person(socket, params)
    preset = params["preset"] || "full"

    with :ok <- may_create(socket, params, person),
         %Project{} = project <-
           allowed_project(socket, params["project"], shared?, person) || :no_project do
      grid = preset_grid(preset)

      attrs = %{
        "name" => params["name"],
        "scopes" => ApiAccess.scopes(grid),
        "role" => if(shared?, do: params["role"] || "member", else: "manager"),
        "user_uuid" => if(shared?, do: nil, else: person)
      }

      case ApiKeys.create(project, attrs, actor_uuid: me) do
        {:ok, key, token} ->
          {:noreply,
           socket
           |> assign(
             api_token: %{token: token, key: key, action: :created, project: project},
             new_key: %{},
             new_key_person: nil
           )
           |> load()}

        {:error, cs} ->
          {:noreply, put_flash(socket, :error, error_text(cs))}
      end
    else
      :no_user ->
        {:noreply, put_flash(socket, :error, gettext("Sign in to make a key."))}

      :not_allowed ->
        {:noreply, put_flash(socket, :error, gettext("You may not make API keys."))}

      :no_person ->
        {:noreply, put_flash(socket, :error, gettext("Pick the person the key acts for."))}

      :no_project ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Pick a project the key starts with — one its person is on.")
         )}
    end
  end

  def handle_event("add_grant", %{"grant" => %{"key" => key_uuid} = params}, socket) do
    with_key(socket, key_uuid, :edit, fn key ->
      shared? = is_nil(key.user_uuid)

      case allowed_project(socket, params["project"], shared?, key.user_uuid) do
        %Project{} = project ->
          grid = preset_grid(params["preset"] || "read")

          ApiKeys.put_grant(
            key,
            project.uuid,
            %{"scopes" => ApiAccess.scopes(grid), "role" => key.role},
            actor_uuid: socket.assigns.me
          )
          |> flash_result(
            update(socket, :add_drafts, &Map.delete(&1, key.uuid)),
            gettext("Access added.")
          )

        _ ->
          {:noreply, put_flash(socket, :error, gettext("Pick a project."))}
      end
    end)
  end

  def handle_event(
        "set_preset",
        %{"key" => key_uuid, "project" => project_uuid, "preset" => preset},
        socket
      ) do
    with_grant(socket, key_uuid, project_uuid, fn key, grant ->
      if preset == "custom" do
        {:noreply, assign(socket, open_grid: {key.uuid, project_uuid})}
      else
        ApiKeys.put_grant(
          key,
          project_uuid,
          %{"scopes" => ApiAccess.scopes(preset_grid(preset)), "role" => grant.role},
          actor_uuid: socket.assigns.me
        )
        |> flash_result(
          socket,
          gettext("Saved: %{key} in %{project} — %{access}.",
            key: key.name,
            project: project_label(project_uuid),
            access: preset_label(preset)
          )
        )
      end
    end)
  end

  def handle_event(
        "set_grid",
        %{"key" => key_uuid, "project" => project_uuid, "grid" => grid},
        socket
      )
      when is_map(grid) do
    with_grant(socket, key_uuid, project_uuid, fn key, grant ->
      ApiKeys.put_grant(
        key,
        project_uuid,
        %{"scopes" => ApiAccess.scopes(grid), "role" => grant.role},
        actor_uuid: socket.assigns.me
      )
      |> flash_result(
        socket,
        gettext("Saved: %{key}'s access in %{project}.",
          key: key.name,
          project: project_label(project_uuid)
        )
      )
    end)
  end

  def handle_event(
        "set_role",
        %{"key" => key_uuid, "project" => project_uuid, "role" => role},
        socket
      ) do
    with_grant(socket, key_uuid, project_uuid, fn
      # A personal key's role there is its person's; only a shared key has one.
      %ApiKey{user_uuid: user} = _key, _grant when not is_nil(user) ->
        {:noreply, socket}

      key, grant ->
        ApiKeys.put_grant(key, project_uuid, %{"scopes" => grant.scopes, "role" => role},
          actor_uuid: socket.assigns.me
        )
        |> flash_result(
          socket,
          gettext("Saved: %{key} acts as %{role} in %{project}.",
            key: key.name,
            role: ProjectApiLive.role_name(role),
            project: project_label(project_uuid)
          )
        )
    end)
  end

  def handle_event("toggle_inherit", %{"key" => key_uuid, "project" => project_uuid}, socket) do
    with_grant(socket, key_uuid, project_uuid, fn key, grant ->
      ApiKeys.put_grant(
        key,
        project_uuid,
        %{"scopes" => grant.scopes, "role" => grant.role, "inherit" => not grant.inherit},
        actor_uuid: socket.assigns.me
      )
      |> flash_result(
        socket,
        if(grant.inherit,
          do:
            gettext("Saved: %{key} in %{project} no longer covers its sub-projects.",
              key: key.name,
              project: project_label(project_uuid)
            ),
          else:
            gettext("Saved: %{key} in %{project} covers its sub-projects again.",
              key: key.name,
              project: project_label(project_uuid)
            )
        )
      )
    end)
  end

  def handle_event("toggle_grid", %{"key" => key_uuid, "project" => project_uuid}, socket) do
    open =
      if socket.assigns.open_grid == {key_uuid, project_uuid},
        do: nil,
        else: {key_uuid, project_uuid}

    {:noreply, assign(socket, open_grid: open)}
  end

  # Taking access away only narrows a key, so it needs no check on the
  # project beyond who may manage this row. `take_away/3`, not a bare delete:
  # with the row gone a parent's grant covering sub-projects would reach the
  # project again, often with more than the row allowed.
  def handle_event("remove_grant", %{"key" => key_uuid, "project" => project_uuid}, socket) do
    with %ApiKey{revoked_at: nil} = key <- ApiKeys.get(key_uuid),
         true <- may?(socket, key, :edit) or project_uuid in socket.assigns.owned,
         {:ok, how} <- ApiKeys.take_away(key, project_uuid, actor_uuid: socket.assigns.me) do
      message =
        case how do
          :deleted ->
            gettext("%{project} taken away from %{key}.",
              project: project_label(project_uuid),
              key: key.name
            )

          :blocked ->
            gettext(
              "%{project} taken away from %{key}: it now has no access there, though a project above it still has.",
              project: project_label(project_uuid),
              key: key.name
            )
        end

      {:noreply, socket |> put_flash(:info, message) |> load()}
    else
      {:error, cs} -> {:noreply, put_flash(socket, :error, error_text(cs))}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("set_home", %{"key" => key_uuid, "home" => project_uuid}, socket) do
    with_key(socket, key_uuid, :edit, fn key ->
      case ApiKeys.set_home(key, project_uuid) do
        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             gettext("Saved: %{project} is now %{key}'s default project.",
               project: project_label(project_uuid),
               key: key.name
             )
           )
           |> load()}

        _ ->
          {:noreply,
           put_flash(socket, :error, gettext("The default project needs some access there."))}
      end
    end)
  end

  def handle_event("rotate", %{"key" => key_uuid}, socket) do
    with_key(socket, key_uuid, :rotate, fn key ->
      case ApiKeys.rotate(key, actor_uuid: socket.assigns.me) do
        {:ok, key, token} ->
          project = key.project_uuid && Projects.get_project(key.project_uuid)

          {:noreply,
           socket
           |> assign(api_token: %{token: token, key: key, action: :rotated, project: project})
           |> load()}

        _ ->
          {:noreply, put_flash(socket, :error, gettext("This key cannot be rotated."))}
      end
    end)
  end

  def handle_event("revoke", %{"key" => key_uuid}, socket) do
    with_key(socket, key_uuid, :revoke, fn key ->
      {:ok, _} = ApiKeys.revoke(key, actor_uuid: socket.assigns.me)
      {:noreply, socket |> put_flash(:info, gettext("Key revoked.")) |> load()}
    end)
  end

  def handle_event("dismiss_api_token", _params, socket),
    do: {:noreply, assign(socket, api_token: nil)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Whom a new key acts for: someone picked (only for whoever manages every
  # key, and only when "Someone else" is chosen), else the viewer.
  defp key_person(socket, params) do
    case {params["kind"], socket.assigns.new_key_person} do
      {"person", %{uuid: uuid}} -> if socket.assigns.admin?, do: uuid, else: socket.assigns.me
      _ -> socket.assigns.me
    end
  end

  defp may_create(socket, params, person) do
    cond do
      not is_binary(socket.assigns.me) -> :no_user
      not (socket.assigns.admin? or socket.assigns.can.create) -> :not_allowed
      params["kind"] == "person" and person == socket.assigns.me -> :no_person
      true -> :ok
    end
  end

  # The key, if the viewer may change it; anything else is ignored.
  defp with_key(socket, key_uuid, action, fun) do
    case ApiKeys.get(key_uuid) do
      %ApiKey{revoked_at: nil} = key ->
        if may?(socket, key, action), do: fun.(key), else: {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  # A grant the viewer may change: on a key they may change, and in a
  # project that key may still be given (`allowed_project/4`) — a grant
  # left over on a project its person can no longer see is only removed.
  # A grant the viewer may change: on a key they manage whole, in a project
  # that key may still be given (`allowed_project/4`) — a grant left over on
  # a project its person can no longer see is only removed — or in a
  # project the viewer owns, on any key that reaches it.
  defp with_grant(socket, key_uuid, project_uuid, fun) do
    with %ApiKey{revoked_at: nil} = key <- ApiKeys.get(key_uuid),
         %{} = grant <- Enum.find(ApiKeys.grants(key), &(&1.project_uuid == project_uuid)),
         true <- grant_editable?(socket, key, project_uuid) do
      fun.(key, grant)
    else
      _ -> {:noreply, socket}
    end
  end

  defp grant_editable?(socket, key, project_uuid) do
    (may?(socket, key, :edit) and
       allowed_project(socket, project_uuid, is_nil(key.user_uuid), key.user_uuid) != nil) or
      project_uuid in socket.assigns.owned
  end

  defp project_label(uuid) do
    case Projects.get_project(uuid) do
      %Project{} = p -> Project.localized_name(p, L10n.current_content_lang())
      _ -> gettext("the project")
    end
  end

  # A project the key may be given: one its person can see (any, for a
  # shared key an administrator makes).
  defp allowed_project(socket, project_uuid, shared?, user_uuid) when is_binary(project_uuid) do
    options =
      if shared?,
        do: site_options(socket),
        else: projects_for(user_uuid)

    Enum.find(options, &(&1.uuid == project_uuid))
  end

  defp allowed_project(_socket, _project, _shared?, _user), do: nil

  defp preset_label(preset) do
    case Enum.find(ApiAccess.presets(), fn {key, _label, _grid} -> key == preset end) do
      {_key, label, _grid} -> label
      nil -> preset
    end
  end

  defp preset_grid(preset) do
    case Enum.find(ApiAccess.presets(), fn {key, _label, _grid} -> key == preset end) do
      {_key, _label, grid} -> grid
      nil -> preset_grid("read")
    end
  end

  defp flash_result({:ok, _}, socket, msg),
    do: {:noreply, socket |> put_flash(:info, msg) |> load()}

  defp flash_result({:error, cs}, socket, _msg),
    do: {:noreply, put_flash(socket, :error, error_text(cs))}

  # Every error, each field by its label in the viewer's language and the
  # message translated (`WebHelpers.changeset_error_text/3`); an error that
  # is not a changeset gets the generic line rather than a crash.
  defp error_text(cs),
    do: WebHelpers.changeset_error_text(cs, gettext("Could not save it."), all: true)

  # ── render ─────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class={@wrapper_class}>
      <.viz_palette />


      <ApiKeysUsage.usage_tab
        :if={@live_action == :usage}
        u={@u}
        admin?={@admin?}
        show_column_modal={@show_column_modal}
        figures={@figures}
        task_columns={@task_columns}
      />

      <%= if @live_action != :usage do %>

      <%!-- A new key: a name, the project it starts in and how much it
           may do there; more projects are added on its card. The form
           keeps its draft in assigns (`draft_key`), so a save elsewhere
           does not clear it. --%>
      <form :if={@admin? or @can.create} id="api-key-new" phx-change="draft_key" phx-submit="create_key" class="card bg-base-100 shadow-sm">
        <div class="card-body gap-3">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <h2 class="card-title text-lg">
              <.icon name="hero-plus-circle" class="w-5 h-5" /> {gettext("New key")}
            </h2>
            <a href={Docs.url("/llms.txt")} target="_blank" rel="noopener" class="link link-hover text-sm">
              {gettext("Agent guide")} <.icon name="hero-arrow-top-right-on-square" class="w-3.5 h-3.5" />
            </a>
          </div>
          <div class="flex flex-wrap items-end gap-3">
            <div class="flex-1 min-w-48">
              <.input name="key[name]" value={@new_key["name"] || ""} label={gettext("Name")} placeholder={gettext("e.g. Coding assistant")} required maxlength="80" />
            </div>
            <div class="w-56">
              <.select
                name="key[project]"
                label={gettext("Project")}
                value={@new_key["project"]}
                prompt={gettext("Pick a project")}
                options={Enum.map(if(@admin?, do: @all_projects, else: @my_projects), &{Project.localized_name(&1, L10n.current_content_lang()), &1.uuid})}
              />
            </div>
            <div class="w-60">
              <.select name="key[preset]" label={gettext("Access")} value={@new_key["preset"] || "full"} options={preset_options()} />
            </div>
            <div :if={@admin?} class="w-44">
              <.select
                name="key[kind]"
                label={gettext("Acts for")}
                value={@new_key["kind"] || "personal"}
                options={[{gettext("Me"), "personal"}, {gettext("Someone else"), "person"}, {gettext("Nobody (shared)"), "shared"}]}
              />
            </div>
            <div :if={@admin? and @new_key["kind"] == "person"} class="w-56">
              <PhoenixKitWeb.Components.Core.FormFieldLabel.label for="api-key-person">{gettext("Person")}</PhoenixKitWeb.Components.Core.FormFieldLabel.label>
              <.search_picker
                id="api-key-person"
                dropdown_id="api-key-person-list"
                search_event="person_search"
                results_event="person_results"
                pick_event="person_pick"
                staged_event="person_staged"
                chosen={@new_key_person && @new_key_person.label}
                clear_event="person_unpick"
                clear_label={gettext("Clear")}
                close_on_pick
                placeholder={gettext("Type a name or email…")}
                class="input w-full"
                searching_label={gettext("Searching…")}
                no_matches_label={gettext("No matches")}
              />
            </div>
            <div :if={@admin? and @new_key["kind"] == "shared"} class="w-32">
              <.select name="key[role]" label={gettext("Shared key's role")} value={@new_key["role"] || "member"} options={Enum.map(ApiKey.roles(), &{ProjectApiLive.role_name(&1), &1})} />
            </div>
            <.button type="submit" phx-disable-with={gettext("Creating…")}>
              <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Create key")}
            </.button>
          </div>
          <p class="text-xs text-base-content/60">
            {gettext("You can give the key more projects once it is made.")}
            <span :if={@admin? and @new_key["kind"] == "person"}>
              {gettext("A key made for someone acts as them: never more than their own role in each project. What they may do with it themselves — change, rotate, revoke — is set by their permissions.")}
            </span>
          </p>
        </div>
      </form>


      <.empty_state :if={@rows == []} icon="hero-key" title={gettext("No keys yet.")} />

      <ApiKeysFilters.filter_bar
        :if={@key_filter_options}
        options={@key_filter_options}
        filters={@key_filters}
        shown={length(@shown_rows)}
        total={length(@rows)}
      />
      <p :if={@rows != [] and @shown_rows == []} class="text-sm text-base-content/60">
        {gettext("No keys match these filters.")}
        <.link patch={Paths.api_keys_list(%{"status" => "all"})} class="link link-primary">{gettext("Show all keys")}</.link>
      </p>

      <div :for={row <- @shown_rows} id={"api-key-#{row.key.uuid}"} class={["card bg-base-100 shadow-sm", row.key.revoked_at && "opacity-60"]}>
        <% several? = length(row.grants) > 1 %>
        <% live? = row.edit? and is_nil(row.key.revoked_at) %>
        <div class="card-body gap-3">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div class="flex flex-wrap items-center gap-2 min-w-0">
              <.icon name="hero-key" class="w-4 h-4 shrink-0" />
              <span class="font-medium">{row.key.name}</span>
              <span class="font-mono text-xs text-base-content/60">{ApiKeyPanel.display_id(row.key)}</span>
              <span class="badge badge-sm badge-ghost">
                {if row.key.user_uuid, do: gettext("Acts for %{name}", name: Map.get(@user_names, row.key.user_uuid, "—")), else: gettext("Shared")}
              </span>
              <span :if={row.key.revoked_at} class="badge badge-sm badge-error">{gettext("Revoked")}</span>
              <span class="text-xs text-base-content/50">
                {if row.key.last_used_at, do: gettext("Last used %{when}", when: L10n.format_datetime(row.key.last_used_at)), else: gettext("Never used")}
              </span>
            </div>
            <div :if={is_nil(row.key.revoked_at) and (row.rotate? or row.revoke?)} class="flex items-center gap-1">
              <.button :if={row.rotate?} type="button" variant="ghost" size="xs" {ConfirmAction.ask("rotate", key: row.key.uuid, title: gettext("Make a new token for “%{name}”?", name: row.key.name), message: gettext("The old token stops working at once."), confirm: gettext("Rotate"))}>
                <.icon name="hero-arrow-path" class="w-3.5 h-3.5" /> {gettext("Rotate")}
              </.button>
              <.button :if={row.revoke?} type="button" variant="ghost" size="xs" class="text-error" {ConfirmAction.ask("revoke", key: row.key.uuid, title: gettext("Revoke the key “%{name}”?", name: row.key.name), message: gettext("Everything using it stops working, in every project."), confirm: gettext("Revoke"))}>
                <.icon name="hero-no-symbol" class="w-3.5 h-3.5" /> {gettext("Revoke")}
              </.button>
            </div>
          </div>

          <%!-- What this key did in the last 30 days, in one line; the
               Usage tab has the rest. --%>
          <% t = Map.get(@key_totals, row.key.uuid) %>
          <div id={"usage-#{row.key.uuid}"} class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/60">
            <span :if={!t}>{gettext("No use in the last 30 days.")}</span>
            <span :if={t} class="tabular-nums">
              {gettext("Last 30 days:")}
              <span
                :for={{field, i} <- Enum.with_index(@figures)}
                class={[field in ["errors", "denied"] and Map.get(t, String.to_existing_atom(field), 0) > 0 && "text-warning"]}
              >
                {if i > 0, do: " · "}{ApiKeysUsage.figure_text(String.to_existing_atom(field), t)}
              </span>
            </span>
            <.link :if={t} patch={Paths.api_keys_usage(key: row.key.uuid)} class="link link-hover text-primary">
              {gettext("Usage")} →
            </.link>
          </div>


          <%!-- Per project: how much it may do. A grant covers the
               project's sub-projects unless switched off in Details. The
               default project (the key's home: where a call without
               `project` acts) only means something once there are two. --%>
          <.table_default size="sm" wrapper_class="overflow-x-auto">
            <.table_default_header>
              <.table_default_row>
                <.table_default_header_cell>{gettext("Project")}</.table_default_header_cell>
                <.table_default_header_cell>{gettext("Access")}</.table_default_header_cell>
                <.table_default_header_cell :if={is_nil(row.key.user_uuid)}>{gettext("Role")}</.table_default_header_cell>
                <.table_default_header_cell></.table_default_header_cell>
              </.table_default_row>
            </.table_default_header>
            <.table_default_body>
              <%= for grant <- row.grants do %>
                <% project = Map.get(@projects_by_uuid, grant.project_uuid) %>
                <% open? = @open_grid == {row.key.uuid, grant.project_uuid} %>
                <% home? = row.key.project_uuid == grant.project_uuid %>
                <% can? = grant.project_uuid in row.manageable and is_nil(row.key.revoked_at) %>
                <.table_default_row id={"grant-#{row.key.uuid}-#{grant.project_uuid}"} hover={false}>
                  <.table_default_cell>
                    <div class="flex flex-wrap items-center gap-1.5">
                      <span class="font-medium">{(project && Project.localized_name(project, L10n.current_content_lang())) || "—"}</span>
                      <span :if={project && project.key} class="font-mono text-xs text-base-content/50">{project.key}</span>
                      <span :if={home? and several?} class="badge badge-sm badge-primary badge-outline" title={gettext("Calls that name no project act here")}>{gettext("Default project")}</span>
                      <span :if={not grant.inherit} class="badge badge-sm badge-ghost" title={gettext("Its sub-projects are not covered")}>{gettext("This project only")}</span>
                    </div>
                  </.table_default_cell>
                  <.table_default_cell>
                    <%!-- Writes at once: a reconnect must not send the old value again, over a
                         newer one. --%>
                    <form id={"preset-#{row.key.uuid}-#{grant.project_uuid}"} phx-change="set_preset" phx-auto-recover="ignore" class="flex items-center gap-2">
                      <input type="hidden" name="key" value={row.key.uuid} />
                      <input type="hidden" name="project" value={grant.project_uuid} />
                      <div class="min-w-40">
                        <.select
                          name="preset"
                          class="select-sm"
                          value={ApiAccess.preset_of(grant.scopes)}
                          options={preset_options() ++ [{gettext("Custom…"), "custom"}]}
                          disabled={not can?}
                        />
                      </div>
                      <.button type="button" variant="ghost" size="xs" phx-click="toggle_grid" phx-value-key={row.key.uuid} phx-value-project={grant.project_uuid}>
                        <.icon name={if open?, do: "hero-chevron-up", else: "hero-adjustments-horizontal"} class="w-3.5 h-3.5" />
                        {if open?, do: gettext("Hide details"), else: gettext("Details")}
                      </.button>
                    </form>
                    <p :if={not open? and ApiAccess.preset_of(grant.scopes) == "custom"} class="text-xs text-base-content/60 mt-1">
                      {access_summary(grant.scopes)}
                    </p>
                  </.table_default_cell>
                  <.table_default_cell :if={is_nil(row.key.user_uuid)}>
                    <%!-- Writes at once: a reconnect must not send the old value again, over a
                         newer one. --%>
                    <form id={"role-#{row.key.uuid}-#{grant.project_uuid}"} phx-change="set_role" phx-auto-recover="ignore" class="min-w-28">
                      <input type="hidden" name="key" value={row.key.uuid} />
                      <input type="hidden" name="project" value={grant.project_uuid} />
                      <.select name="role" class="select-sm" value={grant.role} options={Enum.map(ApiKey.roles(), &{ProjectApiLive.role_name(&1), &1})} disabled={not can?} />
                    </form>
                  </.table_default_cell>
                  <.table_default_cell class="text-right whitespace-nowrap">
                    <.button :if={live? and several? and not home? and grant.scopes != []} type="button" variant="ghost" size="xs" phx-click="set_home" phx-value-key={row.key.uuid} phx-value-home={grant.project_uuid} title={gettext("Calls that name no project act here")}>
                      {gettext("Set as default")}
                    </.button>
                    <.button :if={can?} type="button" variant="ghost" size="xs" class="text-error" {ConfirmAction.ask("remove_grant", key: row.key.uuid, project: grant.project_uuid, title: gettext("Take “%{project}” away from the key “%{name}”?", project: (project && Project.localized_name(project, L10n.current_content_lang())) || "—", name: row.key.name), confirm: gettext("Remove"))} aria-label={gettext("Remove")}>
                      <.icon name="hero-x-mark" class="w-4 h-4" />
                    </.button>
                  </.table_default_cell>
                </.table_default_row>
                <.table_default_row :if={open?} id={"grid-#{row.key.uuid}-#{grant.project_uuid}"} hover={false}>
                  <.table_default_cell colspan={4} class="bg-base-200/40">
                    <%!-- Writes at once: a reconnect must not send the old value again, over a
                         newer one. --%>
                    <form id={"grid-form-#{row.key.uuid}-#{grant.project_uuid}"} phx-change="set_grid" phx-auto-recover="ignore" class="grid grid-cols-1 sm:grid-cols-2 gap-x-6 gap-y-2 py-2">
                      <input type="hidden" name="key" value={row.key.uuid} />
                      <input type="hidden" name="project" value={grant.project_uuid} />
                      <% grid = ApiAccess.grid(grant.scopes) %>
                      <div :for={area <- ApiAccess.areas()} class="flex items-center justify-between gap-3 text-sm">
                        <span>
                          {area.label}
                          <span :if={area.hint} class="block text-xs text-base-content/50">{area.hint}</span>
                        </span>
                        <div class="w-40 shrink-0">
                          <.select
                            id={"grid-#{row.key.uuid}-#{grant.project_uuid}-#{area.key}"}
                            name={"grid[#{area.key}]"}
                            class="select-xs"
                            value={grid[area.key]}
                            options={level_options(area)}
                            disabled={not can?}
                            aria-label={area.label}
                          />
                        </div>
                      </div>
                    </form>
                    <div class="border-t border-base-300 pt-2 mt-1">
                      <.checkbox
                        id={"inherit-#{row.key.uuid}-#{grant.project_uuid}"}
                        name="inherit"
                        label={gettext("Also covers its sub-projects")}
                        checked={grant.inherit}
                        disabled={not can?}
                        phx-click="toggle_inherit"
                        phx-value-key={row.key.uuid}
                        phx-value-project={grant.project_uuid}
                      >
                        <:description>
                          {gettext("On unless you want this project alone. A sub-project with its own row here uses that row instead.")}
                        </:description>
                      </.checkbox>
                    </div>
                  </.table_default_cell>
                </.table_default_row>
              <% end %>
            </.table_default_body>
          </.table_default>

          <p :if={live? and several?} class="text-xs text-base-content/60">
            {gettext("Default project: where this key's calls go when they don't name a project. Calls naming a project (project=KEY, or a task ref like KEY-12) go there instead.")}
          </p>
          <p :if={not row.editable?} class="text-xs text-base-content/60">
            {gettext("You see and manage this key's access to the projects you own. Its other projects, rotating and revoking are for the person it acts for and administrators.")}
          </p>

          <% draft = Map.get(@add_drafts, row.key.uuid, %{}) %>
          <form :if={live? and row.addable != []} id={"grant-add-#{row.key.uuid}"} phx-change="draft_grant" phx-submit="add_grant" class="flex flex-wrap items-end gap-2">
            <input type="hidden" name="grant[key]" value={row.key.uuid} />
            <div class="w-56">
              <.select name="grant[project]" label={gettext("Add a project")} value={draft["project"] || ""} prompt={gettext("Pick a project")} options={row.addable} />
            </div>
            <div class="w-60">
              <.select name="grant[preset]" label={gettext("Access")} value={draft["preset"] || "read"} options={preset_options()} />
            </div>
            <.button type="submit" size="sm" phx-disable-with={gettext("Adding…")}>{gettext("Add")}</.button>
          </form>
        </div>
      </div>

      <% end %>

      <.api_token_modal
        :if={@api_token}
        id="api-keys-token-modal"
        api_token={@api_token}
        project_name={(@api_token[:project] && project_name(@api_token.project)) || ""}
      />
      <.confirm_action_modal confirm={assigns[:confirm_action]} />
    </div>
    """
  end

  # ── the Usage tab ──

  # Everything the Usage tab draws (`ApiKeysUsage`), for the keys this page
  # shows (yours; everyone's for an administrator who asked): the period
  # and the one before it, the main chart by key — or by project for one
  # key — the failures, and the breakdowns.
  defp load_usage(socket) do
    params = socket.assigns[:usage_params] || %{}
    keys = Enum.map(socket.assigns.rows, & &1.key)
    key_names = Map.new(keys, &{&1.uuid, &1.name})

    days = pick(params["days"], ApiKeysUsage.periods(), 30, &String.to_integer/1)
    key = if Map.has_key?(key_names, params["key"]), do: params["key"]

    uuids = if key, do: [key], else: Map.keys(key_names)
    # A key the viewer manages only in some projects (an owner's view of
    # someone else's key) shows only its usage there.
    all =
      uuids
      |> ApiUsage.rows(2 * days)
      |> Enum.filter(&usage_visible?(socket, socket.assigns.rows, &1))

    # The chart can draw the figures the viewer shows (Columns); requests
    # when they show none of the drawable ones.
    shown = Enum.map(socket.assigns.figures, &String.to_existing_atom/1)

    metrics =
      case Enum.filter(shown, &(&1 in ApiKeysUsage.metrics())) do
        [] -> [:requests]
        some -> some
      end

    metric = pick(params["metric"], metrics, hd(metrics), &String.to_existing_atom/1)
    now = ApiUsage.within(all, days)
    by = if key, do: :project, else: :key

    projects = all |> Enum.map(& &1.project) |> Projects.get_projects()
    project_names = Map.new(projects, fn {uuid, p} -> {uuid, project_name(p)} end)
    names = if key, do: project_names, else: key_names

    totals = if key, do: ApiUsage.by_project(now), else: ApiUsage.by_key(now)

    # Colours follow the busiest series (by requests, then cost), so they
    # do not move when the figure is switched.
    slots =
      totals
      |> Enum.sort_by(fn {uuid, t} -> {-t.requests, -t.cost_cents, uuid} end)
      |> Enum.with_index(1)
      |> Map.new(fn {{uuid, _t}, i} -> {uuid, if(i <= 7, do: i, else: 0)} end)

    days_main = ApiUsage.days(now, metric, days, by)

    assign(socket,
      u: %{
        days: days,
        key: key,
        metric: metric,
        metrics: metrics,
        figures: shown,
        task_columns: Enum.map(socket.assigns.task_columns, &String.to_existing_atom/1),
        rows: now,
        key_options: Enum.map(keys, &{&1.uuid, &1.name}),
        now: ApiUsage.totals(now),
        before: all |> ApiUsage.previous(days) |> ApiUsage.totals(),
        slots: slots,
        series_names: names,
        series:
          totals
          |> Enum.map(fn {uuid, t} ->
            %{uuid: uuid, name: Map.get(names, uuid, "—"), value: Map.fetch!(t, metric)}
          end)
          |> Enum.filter(&(&1.value > 0))
          |> Enum.sort_by(&(-&1.value)),
        days_main: days_main,
        top_main:
          days_main |> Enum.map(&day_sum/1) |> Enum.max(fn -> 0 end) |> ApiKeysUsage.nice_top(),
        failure_bars: failure_bars(now, days),
        top_failures:
          now
          |> ApiUsage.days(:errors, days, :key)
          |> Enum.map(&day_sum/1)
          |> Enum.max(fn -> 0 end)
          |> ApiKeysUsage.nice_top(),
        by_key:
          now
          |> ApiUsage.by_key()
          |> Enum.map(fn {uuid, t} ->
            Map.merge(t, %{
              uuid: uuid,
              name: Map.get(key_names, uuid, "—"),
              href: Paths.api_keys_usage(days: days, key: uuid, metric: metric)
            })
          end)
          |> Enum.sort_by(&(-Map.fetch!(&1, metric))),
        by_project:
          now
          |> ApiUsage.by_project()
          |> Enum.map(fn {uuid, t} ->
            Map.merge(t, %{
              uuid: uuid,
              name: Map.get(project_names, uuid, gettext("(deleted project)"))
            })
          end)
          |> Enum.sort_by(&(-Map.fetch!(&1, metric))),
        by_task: socket |> visible_tasks(uuids, days) |> Enum.map(&task_row(&1, projects))
      }
    )
  end

  # The tasks the reported work went to: everything for the keys the viewer
  # manages whole, and for the others only the tasks in projects they own.
  defp visible_tasks(socket, uuids, days) do
    whole = for r <- socket.assigns.rows, r.editable?, r.key.uuid in uuids, do: r.key.uuid
    partial = uuids -- whole

    (ApiUsage.by_task(whole, days, 50) ++
       (partial
        |> ApiUsage.by_task(days, 50)
        |> Enum.filter(&(&1.project in socket.assigns.owned))))
    |> Enum.group_by(&{&1.assignment, &1.project})
    |> Enum.map(fn {_k, [first | _] = parts} ->
      Enum.reduce(parts, %{first | minutes: 0.0, tokens: 0.0, cost_cents: 0.0}, fn p, acc ->
        %{
          acc
          | minutes: acc.minutes + p.minutes,
            tokens: acc.tokens + p.tokens,
            cost_cents: acc.cost_cents + p.cost_cents
        }
      end)
    end)
    |> Enum.sort_by(&{-&1.cost_cents, -&1.tokens, -&1.minutes})
    |> Enum.take(10)
  end

  defp reload_usage(socket),
    do: if(socket.assigns.live_action == :usage, do: load_usage(socket), else: socket)

  defp pick(value, allowed, default, parse) when is_binary(value) do
    parsed = parse.(value)
    if parsed in allowed, do: parsed, else: default
  rescue
    _ -> default
  end

  defp pick(_value, _allowed, default, _parse), do: default

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(v), do: v

  defp day_sum(%{parts: parts}), do: parts |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  defp project_name(%Project{} = p), do: Project.localized_name(p, L10n.current_content_lang())

  # Failed calls per day: the refused (403) part, then the rest.
  defp failure_bars(rows, days) do
    by_day = Enum.group_by(rows, & &1.day)
    today = Date.utc_today()

    for offset <- (days - 1)..0//-1 do
      date = Date.add(today, -offset)
      t = by_day |> Map.get(date, []) |> ApiUsage.totals()

      %{
        label: L10n.format_date(date),
        parts: [
          %{label: gettext("Refused (403)"), value: t.denied, class: "text-warning"},
          %{label: gettext("Other failures"), value: t.errors - t.denied, class: "text-error"}
        ]
      }
    end
  end

  # A task the reported work went to, ready to print: its ref, title and
  # link (nil when the task is gone).
  defp task_row(t, projects) do
    project = Map.get(projects, t.project)
    a = Projects.get_assignment(t.assignment)

    Map.merge(t, %{
      ref: a && Assignment.ref(a),
      title: a && Assignment.label(a, L10n.current_content_lang()),
      href: a && project && Paths.task(project, a),
      project_name: (project && project_name(project)) || gettext("(deleted project)")
    })
  end

  # The levels an area offers, as a select's options.
  defp level_options(area) do
    [{gettext("No access"), "none"}] ++
      if(area.read, do: [{gettext("Read"), "read"}], else: []) ++
      if(area.write,
        do: [{if(area.read, do: gettext("Read and write"), else: gettext("Write")), "write"}],
        else: []
      )
  end

  # A custom grant in one line: the areas it opens and how far.
  defp access_summary(scopes) do
    grid = ApiAccess.grid(scopes)

    ApiAccess.areas()
    |> Enum.flat_map(fn area ->
      case grid[area.key] do
        "write" -> ["#{area.label}: #{gettext("write")}"]
        "read" -> ["#{area.label}: #{gettext("read")}"]
        _ -> []
      end
    end)
    |> Enum.join(" · ")
  end

  defp preset_options,
    do: Enum.map(ApiAccess.presets(), fn {key, label, _grid} -> {label, key} end)
end
