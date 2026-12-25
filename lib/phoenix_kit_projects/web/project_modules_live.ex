defmodule PhoenixKitProjects.Web.ProjectModulesLive do
  @moduledoc """
  The per-project **Modules & Features** panel — the hub's control surface.

  Level 1: extension enablement (which capabilities this project has) with
  per-instance config forms driven by each extension's `config_schema`.
  Level 2: feature flags, grouped by owning extension, with the dependency
  matrix rendered disable-and-explain (a flag whose `requires` are off shows
  WHY instead of silently not working). Plus the preset row.

  Authorization: mount gates on `Authz.can?(scope, project, :manage_modules)`
  — v1 the admin gate; deepens with members (Step 5). Every event handler
  re-checks (events must not trust a stale mount — the standing convention
  is mount-gating, but this page WRITES config, so it gets the stricter
  shape enforcement threading will roll out module-wide).

  Embeddable like every LV in this module: off-router mount reads
  `session["id"]`; no `handle_params/3`.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitProjects.Gettext
  use PhoenixKitProjects.Web.Components

  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.{ApiKeys, Authz, Extensions, Features, L10n, Labels, Paths, Projects}
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.{Label, Project}
  alias PhoenixKitProjects.Web.Api.Docs
  alias PhoenixKitProjects.Web.ApiKeyPanel
  alias PhoenixKitProjects.Web.Components.ConfirmAction
  alias PhoenixKitProjects.Web.Crumbs
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers
  alias PhoenixKitProjects.Web.ProjectApiLive

  require Logger

  @default_wrapper_class "flex flex-col mx-auto max-w-4xl px-4 py-6 gap-6"

  # ── Mount ───────────────────────────────────────────────────────

  @impl true
  def mount(:not_mounted_at_router, %{"id" => id} = session, socket) do
    WebHelpers.maybe_put_locale(session)
    mount(%{"id" => id}, session, socket)
  end

  def mount(%{"id" => id}, session, socket) do
    WebHelpers.maybe_put_locale(session)

    socket =
      socket
      |> WebHelpers.assign_embed_state(session)
      |> WebHelpers.assign_embed_user(session)
      |> WebHelpers.attach_open_embed_hook()
      |> assign(
        wrapper_class: Map.get(session, "wrapper_class", @default_wrapper_class),
        embedded_in_form: Map.get(session, "embedded_in_form", false),
        # Bumped when a question is cancelled: the access radios carry it in
        # their ids, so the one the browser ticked is drawn afresh, unticked.
        confirm_rev: 0
      )

    with %Project{} = project <- Projects.get_project(id) || :not_found,
         true <- allowed?(socket, project) || :forbidden do
      if connected?(socket) do
        ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(project.uuid))
      end

      {:ok,
       socket
       # Section, trail and key: the one helper for a page under a project.
       |> assign(Crumbs.under_project(project, socket.assigns[:phoenix_kit_current_scope]))
       |> assign(
         # Trail: Admin Panel / Projects / <parents…> / <project> / Modules —
         # the project is a linked crumb, the sub-page the leaf (see `Web.Crumbs`).
         page_title: gettext("Modules"),
         project: project
       )
       |> keep_host_title()
       |> load_panel()}
    else
      :not_found ->
        refuse(socket, gettext("Project not found."))

      :forbidden ->
        refuse(
          socket,
          gettext("You don't have permission to manage this project's modules.")
        )
    end
  end

  # No project named. Through `refuse/2`, which sets every key the template
  # reads: in emit or popup mode `close_or_navigate` does not leave, so the
  # page renders — and a missing assign crashed it instead of closing.
  def mount(_params, session, socket) do
    WebHelpers.maybe_put_locale(session)

    socket
    |> WebHelpers.assign_embed_state(session)
    |> assign(
      wrapper_class: Map.get(session, "wrapper_class", @default_wrapper_class),
      embedded_in_form: Map.get(session, "embedded_in_form", false),
      confirm_rev: 0
    )
    |> refuse(gettext("Project not found."))
  end

  # As a PAGE, a refusal navigates away with a flash. As a SECTION inside
  # the edit form it must not: a redirect from a child LiveView takes the
  # whole host page with it, so one panel the viewer can't have would
  # bounce them out of editing the project's name. Embedded, it simply
  # renders nothing — the host already decided whether to show it, and the
  # gate here is the backstop.
  # The browser tab keeps its page's title: LiveView applies every LV's
  # `page_title`, nested ones too, so the project popup that embeds this
  # panel retitled the tab "Modules" (the walk-through, 2026-10-31). Inside
  # the form, or opened as a popup, it sets none.
  defp keep_host_title(socket) do
    if socket.assigns.embedded_in_form,
      do: assign(socket, page_title: nil),
      else: WebHelpers.keep_host_title(socket)
  end

  defp refuse(socket, message) do
    # Every assign load_panel/1 would have set: with no project the
    # template short-circuits, but HEEx still needs the keys to exist.
    socket =
      assign(socket,
        project: nil,
        extensions: [],
        flag_groups: [],
        presets: [],
        labels: [],
        labels_on: false,
        label_colors: [],
        portal: nil,
        board_exposure: 0,
        api_keys: [],
        key_people: []
      )

    if socket.assigns.embedded_in_form do
      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, message)
       |> WebHelpers.close_or_navigate(Paths.projects())}
    end
  end

  # Fallback for an embed session without "id".

  defp allowed?(socket, project) do
    Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, :manage_modules)
  end

  # ── Data ────────────────────────────────────────────────────────

  # Three reads for the whole panel — the rows, the effective extension
  # map and the resolved flag map — where it used to ask per extension
  # and per flag (~30 reads) on every mount, toggle and broadcast (the
  # 2026-09-05 N+1 audit).
  defp load_panel(socket) do
    project = socket.assigns.project
    rows = Extensions.list_rows(project.uuid)
    row_by_key = Map.new(rows, &{{&1.ext_key, &1.instance_key}, &1})
    enabled = Extensions.enabled_map(project.uuid)
    on = Features.flags(project)

    extensions =
      Enum.map(Extensions.list_types(), fn ext ->
        row = Map.get(row_by_key, {ext.key, "default"})

        %{
          ext: ext,
          row: row,
          available: Extensions.Registry.available?(ext),
          enabled: Map.get(enabled, ext.key, false)
        }
      end)

    flag_groups =
      Features.catalog_by_extension()
      |> Enum.filter(fn {ext, _flags} -> Map.get(enabled, ext.key, false) end)
      |> Enum.map(fn {ext, flags} ->
        {ext,
         Enum.map(flags, fn flag ->
           %{
             flag: flag,
             on: Map.get(on, flag.key, false),
             unmet_requires: Enum.reject(flag.requires, &Map.get(on, &1, false))
           }
         end)}
      end)

    assign(socket,
      extensions: extensions,
      flag_groups: flag_groups,
      presets: Features.presets(),
      labels: Labels.list_for_project(project.uuid),
      labels_on: Map.get(on, "labels", false),
      label_colors: Label.colors(),
      portal: PhoenixKitProjects.Portal.get_portal(project.uuid),
      board_exposure: PhoenixKitProjects.Portal.board_exposure_count(project.uuid),
      # Every live key that reaches this project, each with what it may
      # do here (V24: keys are global; this list is read-only).
      api_keys:
        project.uuid
        |> ApiKeys.list_reaching()
        |> Enum.map(&ProjectApiLive.row(&1, project)),
      key_people: ApiKeyPanel.people(project.uuid)
    )
  end

  defp reload(socket) do
    case Projects.get_project(socket.assigns.project.uuid) do
      nil -> socket
      project -> socket |> assign(project: project) |> load_panel()
    end
  end

  # ── Events ──────────────────────────────────────────────────────

  @impl true
  # A destructive action asks first through core's confirm modal
  # (`Components.ConfirmAction`); only these events may be put behind it.
  def handle_event("request_confirm", params, socket),
    do:
      {:noreply,
       ConfirmAction.request(
         socket,
         params,
         ~w(delete_label apply_preset rotate_portal_link set_portal_access_mode)
       )}

  def handle_event("confirm_action_cancel", _params, socket),
    do: {:noreply, socket |> ConfirmAction.clear() |> update(:confirm_rev, &(&1 + 1))}

  def handle_event("confirm_action_ok", _params, socket) do
    case ConfirmAction.take(socket) do
      {nil, socket} -> {:noreply, socket}
      {%{event: event, params: params}, socket} -> handle_event(event, params, socket)
    end
  end

  def handle_event("toggle_ext", %{"key" => key}, socket) do
    with_authz(socket, fn ->
      project = socket.assigns.project

      result =
        if Extensions.enabled?(project, key) do
          Extensions.disable(project, key, actor_opts(socket))
        else
          Extensions.enable(project, key, actor_opts(socket))
        end

      case result do
        {:ok, _row} ->
          {:noreply, reload(socket)}

        {:error, :module_disabled} ->
          {:noreply,
           put_flash(socket, :error, gettext("Enable the backing module site-wide first."))}

        {:error, reason} ->
          Logger.warning("[Projects] toggle_ext #{key} failed: #{inspect(reason)}")
          {:noreply, put_flash(socket, :error, gettext("Could not update the module."))}
      end
    end)
  end

  def handle_event("toggle_flag", %{"key" => key}, socket) do
    with_authz(socket, fn ->
      project = socket.assigns.project
      # Toggle the RESOLVED state: what the admin sees is what flips.
      target = not Features.on?(project, key)

      case Features.set_flags(project, %{key => target}, actor_opts(socket)) do
        {:ok, project} ->
          {:noreply, socket |> assign(project: project) |> load_panel()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Could not update the feature."))}
      end
    end)
  end

  def handle_event("apply_preset", %{"key" => key}, socket) do
    with_authz(socket, fn ->
      case Features.apply_preset(socket.assigns.project, key, actor_opts(socket)) do
        {:ok, project} ->
          {:noreply,
           socket
           |> assign(project: project)
           |> load_panel()
           |> put_flash(:info, gettext("Preset applied."))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Could not apply the preset."))}
      end
    end)
  end

  def handle_event("set_portal_access_mode", %{"mode" => mode}, socket) do
    with_authz(socket, fn ->
      do_set_access_mode(socket, mode)
    end)
  end

  def handle_event("set_portal_slug", %{"slug" => slug}, socket) do
    with_authz(socket, fn -> do_set_slug(socket, slug) end)
  end

  def handle_event("set_portal_participation", params, socket) do
    with_authz(socket, fn -> do_set_participation(socket, params) end)
  end

  def handle_event("rotate_portal_link", _params, socket) do
    with_authz(socket, fn ->
      case PhoenixKitProjects.Portal.rotate_slug(
             socket.assigns.project.uuid,
             actor_uuid: Activity.actor_uuid(socket)
           ) do
        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(:info, gettext("Portal link rotated — the old link no longer works."))
           |> reload()}

        _ ->
          {:noreply, put_flash(socket, :error, gettext("Could not rotate the link."))}
      end
    end)
  end

  def handle_event("save_config", %{"ext" => key} = params, socket) do
    with_authz(socket, fn ->
      config = Map.get(params, "config", %{})

      case Extensions.update_config(socket.assigns.project, key, config, actor_opts(socket)) do
        {:ok, _row} ->
          {:noreply, socket |> reload() |> put_flash(:info, gettext("Settings saved."))}

        {:error, :not_enabled} ->
          {:noreply, put_flash(socket, :error, gettext("Enable the module first."))}

        {:error, reason} ->
          Logger.warning("[Projects] save_config #{key} failed: #{inspect(reason)}")
          {:noreply, put_flash(socket, :error, gettext("Could not save the settings."))}
      end
    end)
  end

  # ── Labels registry (Phase C) — the project-config home manages the
  # label catalog; assignment forms only PICK from it. Gated on the
  # labels flag (the section hides AND the events refuse when off).

  def handle_event("add_label", %{"name" => name} = params, socket) do
    with_authz(socket, fn -> do_add_label(name, params, socket) end)
  end

  def handle_event("delete_label", %{"uuid" => uuid}, socket) do
    with_authz(socket, fn -> do_delete_label(uuid, socket) end)
  end

  defp do_delete_label(uuid, socket) do
    with true <- socket.assigns.labels_on,
         %{} = label <- Enum.find(socket.assigns.labels, &(&1.uuid == uuid)),
         :ok <- Labels.delete(label, actor_uuid: Activity.actor_uuid(socket)) do
      {:noreply, socket |> reload() |> put_flash(:info, gettext("Label deleted."))}
    else
      false ->
        {:noreply,
         put_flash(socket, :error, gettext("This feature is turned off for this project."))}

      _ ->
        {:noreply, socket}
    end
  end

  defp do_add_label(name, params, socket) do
    if socket.assigns.labels_on do
      case Labels.create(
             socket.assigns.project,
             %{name: name, color: params["color"] || "badge-neutral"},
             actor_uuid: Activity.actor_uuid(socket)
           ) do
        {:ok, _} ->
          {:noreply, socket |> reload() |> put_flash(:info, gettext("Label added."))}

        {:error, %Ecto.Changeset{} = changeset} ->
          # One whole sentence per problem: gluing the changeset's English
          # message into "Label name %{problem}." showed it untranslated.
          {:noreply, put_flash(socket, :error, label_error(changeset.errors[:name]))}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("This feature is turned off for this project."))}
    end
  end

  defp label_error({_, opts}) when is_list(opts) do
    cond do
      opts[:constraint] == :unique ->
        gettext("A label with this name already exists in this project.")

      opts[:validation] == :required ->
        gettext("Give the label a name.")

      opts[:validation] == :length ->
        gettext("A label name can be at most 60 characters.")

      true ->
        gettext("Could not add the label.")
    end
  end

  defp label_error(_error), do: gettext("Could not add the label.")

  # Events re-check authorization — this page writes configuration.
  defp do_set_access_mode(socket, mode) do
    project = socket.assigns.project

    # `publish_existing: false` is not a default to be lazy about — it IS
    # the guard. Tasks flagged `public` were flagged for whoever holds the
    # link; putting them on the open web is a separate decision, taken
    # per task afterwards.
    case PhoenixKitProjects.Portal.set_access_mode(project.uuid, mode,
           actor_uuid: Activity.actor_uuid(socket),
           slug: suggested_slug(mode, project)
         ) do
      {:ok, _portal} ->
        {:noreply,
         socket
         |> put_flash(:info, access_mode_flash(mode))
         |> reload()}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, gettext("Could not change who can reach the portal."))}
    end
  end

  defp do_set_slug(socket, slug) do
    case PhoenixKitProjects.Portal.set_access_mode(socket.assigns.project.uuid, "public",
           slug: String.trim(slug),
           actor_uuid: Activity.actor_uuid(socket)
         ) do
      {:ok, _portal} ->
        {:noreply, socket |> put_flash(:info, gettext("Board address updated.")) |> reload()}

      {:error, _} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "That address is taken or not allowed — lowercase letters, numbers and hyphens."
           )
         )}
    end
  end

  defp do_set_participation(socket, params) do
    case PhoenixKitProjects.Portal.set_participation(
           socket.assigns.project.uuid,
           Map.take(params, ["submit_access", "comment_access"]),
           actor_uuid: Activity.actor_uuid(socket)
         ) do
      {:ok, _} ->
        {:noreply, socket |> put_flash(:info, gettext("Participation updated.")) |> reload()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Could not update participation."))}
    end
  end

  defp with_authz(socket, fun) do
    if socket.assigns.project && allowed?(socket, socket.assigns.project) do
      fun.()
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         gettext("You don't have permission to manage this project's modules.")
       )}
    end
  end

  defp actor_opts(socket), do: [actor_uuid: Activity.actor_uuid(socket)]

  # ── PubSub ──────────────────────────────────────────────────────

  @impl true
  def handle_info({:projects, event, _payload}, socket)
      when event in [:project_modules_changed, :project_features_changed] do
    {:noreply, reload(socket)}
  end

  def handle_info({:projects, :project_labels_changed, _payload}, socket) do
    # Another session edited the label registry — refresh the panel
    # (ZAI panel round: co-editors saw stale label lists).
    {:noreply, reload(socket)}
  end

  def handle_info({:projects, _event, _payload}, socket), do: {:noreply, socket}
  def handle_info(_msg, socket), do: {:noreply, socket}

  # ── Render ──────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class={@wrapper_class}>
      <%= if @project do %>
        <%!-- Inside the edit form this page is a SECTION, not a page: the
             form already names the project and owns the way back, so a
             second title and a second back link would read as a page
             nested in a page. --%>
        <div :if={@embedded_in_form}>
          <h2 class="text-sm font-semibold">{gettext("Modules & features")}</h2>
          <p class="text-xs opacity-60">
            {gettext("Choose what this project uses — from a simple task list to a full tracker. Changes here apply at once; the Save button below is for the fields.")}
          </p>
        </div>

        <.page_header
          :if={not @embedded_in_form}
          title={gettext("Modules & features")}
          description={
            gettext("Choose what %{name} uses — from a simple task list to a full tracker.",
              name: Project.localized_name(@project, L10n.current_content_lang())
            )
          }
        >
          <:back_link>
            <.smart_link
              navigate={Paths.project(@project.uuid)}
              emit={{PhoenixKitProjects.Web.ProjectShowLive, %{"id" => @project.uuid}}}
              embed_mode={@embed_mode}
              class="btn btn-ghost btn-sm gap-1"
            >
              <.icon name="hero-arrow-left" class="w-4 h-4" />
              {gettext("Back to project")}
            </.smart_link>
          </:back_link>
        </.page_header>

        <%!-- Presets --%>
        <div class="flex flex-wrap items-center gap-2">
          <span class="text-sm opacity-70">{gettext("Presets:")}</span>
          <button
            :for={preset <- @presets}
            type="button"
            class="btn btn-outline btn-xs"
            {ConfirmAction.ask("apply_preset",
              key: preset.key,
              title: gettext("Apply the “%{name}” preset?", name: WebHelpers.translate_catalog(preset.name)),
              message: gettext("It overwrites this project's feature toggles."),
              confirm: gettext("Apply")
            )}
            title={WebHelpers.translate_catalog(preset.description)}
          >
            {WebHelpers.translate_catalog(preset.name)}
          </button>
        </div>

        <%!-- Level 1 — extensions --%>
        <section class="flex flex-col gap-3">
          <h2 class="text-lg font-semibold">{gettext("Modules")}</h2>
          <div
            :for={%{ext: ext, available: available, enabled: enabled, row: row} <- @extensions}
            class={["card border bg-base-100", (available && "border-base-200") || "border-base-200 opacity-60"]}
          >
            <div class="card-body py-4 gap-3">
              <%!-- The toggle right before its name (the boss, 2026-11-02: a
                   toggle far across the row had to be matched to its label by
                   eye). --%>
              <div class="flex items-start gap-3">
                <input
                  type="checkbox"
                  class="toggle toggle-primary mt-0.5 shrink-0"
                  checked={enabled}
                  disabled={not available}
                  phx-click="toggle_ext"
                  phx-value-key={ext.key}
                  aria-label={gettext("Toggle %{name}", name: WebHelpers.translate_catalog(ext.name))}
                />
                <.icon name={ext.icon} class="w-6 h-6 mt-0.5 shrink-0 opacity-70" />
                <div class="min-w-0 grow">
                  <div class="flex items-center gap-2">
                    <span class="font-semibold">{WebHelpers.translate_catalog(ext.name)}</span>
                    <span :if={ext.source == PhoenixKitProjects and ext.key == "tasks"} class="badge badge-ghost badge-sm">
                      {gettext("built-in")}
                    </span>
                  </div>
                  <p :if={ext.description} class="text-sm opacity-70">{WebHelpers.translate_catalog(ext.description)}</p>
                  <p :if={not available} class="text-xs text-warning mt-1">
                    {gettext("Unavailable — enable the backing module in Admin › Modules first.")}
                  </p>
                </div>
              </div>

              <%!-- Per-instance config (only while enabled, only with a schema) --%>
              <form
                :if={enabled and ext.config_schema != []}
                id={"ext-config-#{ext.key}"}
                phx-submit="save_config"
                class="flex flex-wrap items-end gap-2 border-t border-base-200 pt-3"
              >
                <input type="hidden" name="ext" value={ext.key} />
                <div :for={field <- ext.config_schema} class="w-full max-w-xs">
                  <.select
                    :if={field.type == :select}
                    name={"config[#{field.key}]"}
                    value={config_value(row, field)}
                    label={field[:label] || field.key}
                    class="select-sm"
                    prompt={gettext("—")}
                    options={
                      for opt <- select_options(field, config_value(row, field)),
                          do: {opt.label, opt.value}
                    }
                  />
                  <.input
                    :if={field.type != :select}
                    type="text"
                    name={"config[#{field.key}]"}
                    value={config_value(row, field)}
                    label={field[:label] || field.key}
                    class="input-sm"
                  />
                </div>
                <button type="submit" class="btn btn-primary btn-sm" phx-disable-with={gettext("Saving…")}>
                  {gettext("Save")}
                </button>
              </form>

              <%!-- Portal: the private link + rotate (revoke). The slug IS
              the access grant, so rotation is the kill switch. --%>
              <div
                :if={ext.key == "portal" and enabled and @portal}
                class="flex flex-col gap-3 border-t border-base-200 pt-3"
              >
                <div class="flex flex-wrap items-center gap-2">
                  <code class="rounded bg-base-200 px-2 py-1 text-xs">
                    /portal/{@portal.slug}
                  </code>
                  <button
                    type="button"
                    {ConfirmAction.ask("rotate_portal_link",
                      title: gettext("Rotate the portal link?"),
                      message: gettext("The current link stops working at once."),
                      confirm: gettext("Rotate")
                    )}
                    class="btn btn-ghost btn-sm gap-1"
                  >
                    <span class="hero-arrow-path w-4 h-4"></span> {gettext("Rotate link")}
                  </button>
                </div>

                <%!-- Who may reach the page at all. Three radios rather than
                     a pair of switches: "secret slug that search engines
                     index" and "human-readable address where possession is
                     the authorization" are both nonsense, and checkboxes
                     let an admin build them. --%>
                <div>
                  <h4 class="mb-1 text-xs font-semibold uppercase opacity-50">
                    {gettext("Who can reach it")}
                  </h4>
                  <div class="flex flex-col gap-2">
                    <label
                      :for={{mode, title, hint} <- access_mode_choices()}
                      class="flex cursor-pointer items-start gap-2 rounded-lg border border-base-300 p-2 transition-colors has-[:checked]:border-primary has-[:checked]:bg-primary/5"
                    >
                      <% ask = access_mode_confirm(mode, @portal, @board_exposure) %>
                      <input
                        id={"portal-access-#{mode}-#{@confirm_rev}"}
                        type="radio"
                        name="portal_access_mode"
                        value={mode}
                        checked={@portal.access_mode == mode}
                        {if ask,
                          do:
                            ConfirmAction.ask("set_portal_access_mode",
                              mode: mode,
                              title: elem(ask, 0),
                              message: elem(ask, 1),
                              confirm: gettext("Change")
                            ),
                          else: %{"phx-click" => "set_portal_access_mode", "phx-value-mode" => mode}}
                        class="radio radio-primary radio-xs mt-0.5 shrink-0"
                      />
                      <span class="min-w-0">
                        <span class="block text-sm font-medium">{title}</span>
                        <span class="block text-xs opacity-60">{hint}</span>
                      </span>
                    </label>
                  </div>
                </div>

                <%!-- A public board's address is a NAME people type and
                     read, so it is chosen rather than generated. --%>
                <form
                  :if={@portal.access_mode == "public"}
                  id={"portal-slug-form-#{@project.uuid}"}
                  phx-submit="set_portal_slug"
                  class="flex flex-wrap items-end gap-2"
                >
                  <label class="fieldset grow max-w-xs">
                    <span class="fieldset-legend text-xs opacity-70 mb-1">{gettext("Board address")}</span>
                    <input
                      type="text"
                      name="slug"
                      value={@portal.slug}
                      class="input input-sm font-mono"
                    />
                  </label>
                  <button type="submit" class="btn btn-sm">{gettext("Rename")}</button>
                </form>

                <div>
                  <h4 class="mb-1 text-xs font-semibold uppercase opacity-50">
                    {gettext("Who can take part")}
                  </h4>
                  <%!-- Writes at once: a reconnect must not send the old value again, over a
                       newer one. --%>
                  <form
                    id={"portal-participation-form-#{@project.uuid}"}
                    phx-change="set_portal_participation"
                    phx-auto-recover="ignore"
                    class="flex flex-wrap gap-3"
                  >
                    <.select
                      id={"portal-submit-access-#{@project.uuid}"}
                      name="submit_access"
                      label={gettext("Submit issues")}
                      value={@portal.submit_access}
                      class="select-sm"
                      options={for {value, label} <- participation_choices(), do: {label, value}}
                    />
                    <.select
                      id={"portal-comment-access-#{@project.uuid}"}
                      name="comment_access"
                      label={gettext("Comment")}
                      value={@portal.comment_access}
                      class="select-sm"
                      options={for {value, label} <- participation_choices(), do: {label, value}}
                    />
                  </form>
                  <p :if={@portal.comment_access == "anyone"} class="mt-1 text-xs opacity-60">
                    {PhoenixKitProjects.Portal.comment_access_note()}
                  </p>
                </div>
              </div>
            </div>
          </div>
        </section>

        <%!-- Level 2 — feature flags --%>
        <section :if={@flag_groups != []} class="flex flex-col gap-3">
          <h2 class="text-lg font-semibold">{gettext("Features")}</h2>
          <div :for={{ext, flags} <- @flag_groups} class="card border border-base-200 bg-base-100">
            <div class="card-body py-4 gap-2">
              <h3 class="text-sm font-semibold opacity-70">{WebHelpers.translate_catalog(ext.name)}</h3>
              <%!-- One column, each toggle right before its label. --%>
              <div class="flex flex-col gap-1">
                <div
                  :for={%{flag: flag, on: on, unmet_requires: unmet} <- flags}
                  class={["py-1", unmet != [] && "opacity-50"]}
                  title={requires_hint(unmet, @flag_groups)}
                >
                  <label class="flex items-start gap-3 cursor-pointer">
                    <input
                      type="checkbox"
                      class="toggle toggle-primary toggle-sm shrink-0"
                      checked={on}
                      disabled={unmet != []}
                      phx-click="toggle_flag"
                      phx-value-key={flag.key}
                      aria-label={gettext("Toggle %{name}", name: WebHelpers.translate_catalog(flag.label))}
                      aria-describedby={flag.note && "flag-note-#{flag.key}"}
                    />
                    <span class="text-sm">
                      {WebHelpers.translate_catalog(flag.label)}
                      <span :if={unmet != []} class="block text-xs text-warning">
                        {gettext("Requires: %{list}", list: requires_labels(unmet, @flag_groups))}
                      </span>
                    </span>
                  </label>
                  <%!-- Outside the label: reading it (a tap, a selection) must
                       not flip a switch that is written at once. --%>
                  <p
                    :if={flag.note}
                    id={"flag-note-#{flag.key}"}
                    class="ms-11 text-xs opacity-60"
                    data-flag-note={flag.key}
                  >
                    {WebHelpers.translate_catalog(flag.note)}
                  </p>
                </div>
              </div>
            </div>
          </div>
        </section>
      <% end %>

      <%!-- Labels registry (Phase C): the config home for the project's
           label catalog. Renders only while the labels flag is on. --%>
      <.form_section :if={@labels_on} title={gettext("Labels")} icon="hero-tag" body_class="gap-3">
        <:subtitle>{gettext("Tags tasks can wear — pick them on the task form.")}</:subtitle>

          <div :if={@labels != []} class="flex flex-wrap gap-2">
            <span
              :for={label <- @labels}
              class={["badge gap-1", label.color]}
            >
              {label.name}
              <button
                type="button"
                {ConfirmAction.ask("delete_label",
                  uuid: label.uuid,
                  title: gettext("Delete label “%{name}”?", name: label.name),
                  message: gettext("It comes off every task that has it."),
                  confirm: gettext("Delete")
                )}
                aria-label={gettext("Delete label “%{name}”", name: label.name)}
                class="cursor-pointer opacity-60 hover:opacity-100"
              >
                <.icon name="hero-x-mark" class="w-3 h-3" />
              </button>
            </span>
          </div>

          <form id={"project-label-add-#{@project.uuid}"} phx-submit="add_label" class="flex items-end gap-2">
            <div class="flex-1 max-w-52">
              <.input
                id={"new-label-name-#{@project.uuid}"}
                name="name"
                value=""
                label={gettext("New label")}
                required
                maxlength="60"
                class="input-sm"
                placeholder={gettext("e.g. frontend")}
              />
            </div>
            <div class="w-40">
              <.select
                id={"new-label-color-#{@project.uuid}"}
                name="color"
                label={gettext("Color")}
                value={List.first(@label_colors)}
                class="select-sm"
                options={for color <- @label_colors, do: {color_label(color), color}}
              />
            </div>
            <.button type="submit" size="sm" phx-disable-with={gettext("Adding…")}>
              {gettext("Add")}
            </.button>
          </form>
      </.form_section>

      <%!-- API keys that reach this project — read-only since V24: a key
           can drive several projects, each with its own access, so it is
           made, changed, rotated and revoked on the global Projects → API
           keys page, never by one project's owner here. --%>
      <.form_section
        :if={@project}
        title={gettext("API access")}
        icon="hero-key"
        body_class="gap-4"
      >
        <:subtitle>
          {gettext("Keys an AI agent or a script uses to work on this project over its JSON API. Keys are managed on the API keys page, where each one is given its access per project.")}
        </:subtitle>
        <:actions>
          <.link navigate={PhoenixKitProjects.Web.ProjectApiLive.keys_page(@project.uuid)} class="btn btn-sm">
            <.icon name="hero-key" class="w-4 h-4" /> {gettext("Manage API keys")}
          </.link>
        </:actions>

        <div class="flex flex-wrap items-center gap-x-3 gap-y-1 text-sm">
          <span class="font-medium">{gettext("For your AI:")}</span>
          <a href={Docs.url("/llms.txt")} target="_blank" rel="noopener" class="link link-primary link-hover">
            {gettext("Agent guide")}
          </a>
          <span class="opacity-40">·</span>
          <a href={Docs.url("/openapi.json")} target="_blank" rel="noopener" class="link link-primary link-hover">
            {gettext("OpenAPI spec")}
          </a>
        </div>

        <table :if={@api_keys != []} id={"project-api-keys-#{@project.uuid}"} class="table table-sm table-fixed w-full">
          <thead>
            <tr>
              <th class="w-[40%]">{gettext("Key")}</th>
              <th class="w-[34%]">{gettext("Access here")}</th>
              <th class="w-[26%]">{gettext("Activity")}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @api_keys}>
              <td class="align-top">
                <div class="font-medium truncate">{row.key.name}</div>
                <div class="text-xs text-base-content/70 mt-0.5 truncate">
                  {ApiKeyPanel.kind_label(row.key, Map.new(@key_people))}
                </div>
                <div class="font-mono text-xs text-base-content/60 mt-0.5 truncate">
                  {gettext("ID")} {ApiKeyPanel.display_id(row.key)}
                </div>
              </td>
              <td class="align-top text-sm">
                <div title={row.access && Enum.join(row.access.scopes, " ")}>
                  {PhoenixKitProjects.Web.ProjectApiLive.access_label(row.access)}
                </div>
                <div :if={row.access} class="text-xs text-base-content/60 mt-0.5">
                  {gettext("acts as %{role}", role: PhoenixKitProjects.Web.ProjectApiLive.role_name(row.access.role))} · {PhoenixKitProjects.Web.ProjectApiLive.source_label(row.source)}
                </div>
              </td>
              <td class="align-top text-xs">
                <div :if={row.key.last_used_at} title={L10n.format_datetime(row.key.last_used_at)}>
                  {gettext("Last used")} <.time_ago datetime={row.key.last_used_at} class="" />
                </div>
                <div :if={is_nil(row.key.last_used_at)}>{gettext("Never used")}</div>
                <div class="text-base-content/60 mt-0.5">
                  {if row.key.expires_at,
                    do: gettext("Expires %{date}", date: L10n.format_date(row.key.expires_at)),
                    else: gettext("No expiry")}
                </div>
              </td>
            </tr>
          </tbody>
        </table>

        <p :if={@api_keys == []} class="text-sm text-base-content/60">
          {gettext("No key reaches this project yet. Make one on the API keys page and give it access here.")}
        </p>
      </.form_section>

      <.confirm_action_modal confirm={assigns[:confirm_action]} />
    </div>
    """
  end

  defp config_value(nil, field), do: field[:default] || ""
  defp config_value(row, field), do: Map.get(row.config || %{}, field.key, field[:default] || "")

  # Option resolution moved to the shared Extensions.ConfigOptions when
  # the creation form grew inline extension config.
  defp select_options(field, current), do: Extensions.ConfigOptions.resolve(field, current)

  defp requires_labels(unmet, flag_groups) do
    labels =
      for {_ext, flags} <- flag_groups,
          %{flag: flag} <- flags,
          flag.key in unmet,
          do: WebHelpers.translate_catalog(flag.label)

    # A required flag whose extension is off is not in the groups shown:
    # named from the catalog then, never as its raw key.
    case labels do
      [] ->
        unmet |> Features.flag_labels() |> Enum.map_join(", ", &WebHelpers.translate_catalog/1)

      found ->
        Enum.join(found, ", ")
    end
  end

  defp requires_hint([], _), do: nil

  defp requires_hint(unmet, flag_groups),
    do: gettext("Turn on %{list} first.", list: requires_labels(unmet, flag_groups))

  # ── Portal access presentation ──────────────────────────────────

  defp access_mode_choices do
    [
      {"link", gettext("Anyone with the link"),
       gettext("The address is the key. Not indexed, and rotating it revokes access.")},
      {"members", gettext("Signed-in users"),
       gettext("Anyone with an account on this site. Still not indexed.")},
      {"public", gettext("Anyone on the internet"),
       gettext("A findable, indexable board with an address you choose.")}
    ]
  end

  defp participation_choices do
    [
      {"anyone", gettext("Anyone")},
      {"members", gettext("Signed-in users")},
      {"nobody", gettext("Nobody")}
    ]
  end

  # The one-way-door warning. Going public is the only transition that can
  # expose work retroactively, so it is the only one that stops to say so —
  # and it names the number, because "some tasks" is not a thing anyone can
  # make a decision about.
  # The question a change of who may reach the board asks first, as
  # `{title, consequence}`; nil when the change needs no question.
  defp access_mode_confirm("public", portal, exposure) when portal.access_mode != "public" do
    base = gettext("It gets a findable address and search engines may index it.")

    consequence =
      if exposure > 0 do
        base <>
          " " <>
          ngettext(
            "%{count} task is currently marked public for link-holders. It will NOT be published to the board — you publish tasks to a public board one at a time.",
            "%{count} tasks are currently marked public for link-holders. They will NOT be published to the board — you publish tasks to a public board one at a time.",
            exposure,
            count: exposure
          )
      else
        base
      end

    {gettext("Make this board public?"), consequence}
  end

  defp access_mode_confirm("link", portal, _exposure) when portal.access_mode == "public" do
    {gettext("Go back to a private link?"),
     gettext("The current public address stops working and cannot be reused as a secret.")}
  end

  defp access_mode_confirm(_mode, _portal, _exposure), do: nil

  defp access_mode_flash("public"),
    do: gettext("This board is public. Publish individual tasks to put them on it.")

  defp access_mode_flash("members"), do: gettext("Signed-in users can now reach this portal.")
  defp access_mode_flash(_), do: gettext("The portal is back to a private link.")

  # Only public boards need a chosen address; the other modes mint their own
  # unguessable one.
  defp suggested_slug("public", project) do
    PhoenixKitProjects.Schemas.Portal.suggest_public_slug(project.name)
  end

  defp suggested_slug(_mode, _project), do: nil

  # The label colours are daisyUI tones; name them in the viewer's language
  # instead of showing the class suffix.
  defp color_label("badge-neutral"), do: gettext("Neutral")
  defp color_label("badge-primary"), do: gettext("Primary")
  defp color_label("badge-secondary"), do: gettext("Secondary")
  defp color_label("badge-accent"), do: gettext("Accent")
  defp color_label("badge-info"), do: gettext("Info")
  defp color_label("badge-success"), do: gettext("Success")
  defp color_label("badge-warning"), do: gettext("Warning")
  defp color_label("badge-error"), do: gettext("Error")
  defp color_label(color), do: String.replace_prefix(color, "badge-", "")
end
