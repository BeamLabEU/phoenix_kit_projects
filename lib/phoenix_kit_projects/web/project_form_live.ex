defmodule PhoenixKitProjects.Web.ProjectFormLive do
  @moduledoc "Create or edit a project."

  use PhoenixKitWeb, :live_view
  # Before the Embed: its hook enqueues translations without a permission
  # check, so the gate (and `ai_translate_allowed?/1` below) sees them first.
  on_mount(PhoenixKitProjects.Web.AITranslateGate)
  # Every write event re-checks `write_allowed?/1` against the live scope.
  on_mount(PhoenixKitProjects.Web.WriteGate)
  use PhoenixKitAI.Components.AITranslate.Embed
  use Gettext, backend: PhoenixKitProjects.Gettext
  use PhoenixKitProjects.Web.Components
  # The typeahead's server half + the access-request events, for the
  # description field's @/# picker.
  use PhoenixKitProjects.Web.Mentions

  import PhoenixKitWeb.Components.MultilangForm
  import PhoenixKitProjects.Web.Components.TimeInput, only: [datetime_input: 1]
  import PhoenixKitProjects.Web.Components.TaskFiles, only: [task_files: 1]

  import PhoenixKitProjects.Web.Components.AssigneeField, only: [assignee_field: 1]

  import PhoenixKitProjects.Web.Components.FormParts,
    only: [form_header: 1, form_tabs: 1, form_pane: 1, words_block: 1, zone_note: 1]

  alias PhoenixKit.Mentions
  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Utils.Values
  alias PhoenixKitAI.Components.AITranslate.FormGlue

  alias PhoenixKitProjects.{
    Activity,
    Archetypes,
    AssigneeSet,
    Authz,
    Errors,
    Features,
    L10n,
    Paths,
    Projects
  }

  alias PhoenixKitProjects.{Attachments, Extensions, Grants, Members, Statuses}
  alias PhoenixKitProjects.Extensions.ConfigOptions
  alias PhoenixKitProjects.Schemas.{Assignment, Project}
  alias PhoenixKitProjects.Web.Components.AccessPanel
  alias PhoenixKitProjects.Web.Components.{AssigneeField, FormParts, TimeInput}
  alias PhoenixKitProjects.Web.Components.ConfirmAction
  alias PhoenixKitProjects.Web.Components.DescriptionEditor
  alias PhoenixKitProjects.Web.DescriptionImages

  import PhoenixKitProjects.Web.Components.DescriptionEditor,
    only: [description_editor: 1, description_value: 4]

  alias PhoenixKitProjects.Web.Crumbs
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers
  alias PhoenixKitProjects.Web.OutlineList
  alias PhoenixKitProjects.Web.WriteGate
  alias PhoenixKitWeb.Components.Core.ChangeCue

  require Logger

  # Default wrapper class for the standalone admin page. Embedders can
  # override via `live_render(... session: %{"wrapper_class" => "..."})`.
  @default_wrapper_class "flex flex-col mx-auto max-w-xl px-4 py-6 gap-4"

  # The fields only the context's own paths write (start, end, archive, the
  # template machinery, ordering): never taken from a post of this form.
  @server_owned ~w(is_template started_at completed_at archived_at position external_id
                   current_status_slug)

  @impl true
  def mount(params, session, socket) do
    WebHelpers.maybe_put_locale(session)

    wrapper_class = Map.get(session, "wrapper_class", @default_wrapper_class)
    redirect_to = Map.get(session, "redirect_to")
    live_action = WebHelpers.resolve_live_action(socket, session)
    resolved_params = WebHelpers.resolve_action_params(params, session)

    # `apply_action/3` loads the project on `:edit` and the templates
    # list on `:new`. It runs at the tail of `mount/3` (not in
    # `handle_params/3`) because Phoenix LV refuses to mount a LV
    # exporting `handle_params/3` outside a router live route, which
    # would block embedding via `live_render`. See
    # dev_docs/embedding_audit.md.
    socket =
      socket
      |> mount_multilang(open_on: if(live_action == :edit, do: :viewing_language, else: :primary))
      |> assign(
        wrapper_class: wrapper_class,
        embed_redirect_to: redirect_to,
        live_action: live_action,
        # Seeded here, before apply_action: it is what decides them for a
        # real project, and assign_creation_state runs afterwards — a
        # default set there would clobber the answer.
        can_manage_modules: false,
        current_user_uuid: nil
      )
      |> WebHelpers.assign_embed_state(session)
      |> WebHelpers.assign_embed_user(session)
      |> WebHelpers.attach_open_embed_hook()
      |> apply_action(live_action, resolved_params)
      |> assign_status_options()
      |> assign_fx_and_presets()
      |> assign_creation_state()
      |> assign_assignee_state()
      |> assign(form_pane: session_pane(session))
      |> assign_completion_choice()
      |> assign_assignee_picker()
      |> assign_status_preview()
      |> assign_status_mode()
      |> assign_ai_translate()
      |> assign_cue_baseline()
      |> assign(dirty?: false)
      |> DescriptionImages.allow(&description_image_target/1, &WriteGate.allowed?/1)
      |> assign_project_files()
      |> allow_upload(:project_cover,
        accept: ~w(image/*),
        max_entries: 1,
        max_file_size: Attachments.description_image_max_mb() * 1_048_576,
        auto_upload: true,
        progress: &cover_progress/3
      )
      |> assign_cover()
      |> assign_subproject_link(subproject_link_uuid(params, session))
      |> WebHelpers.keep_host_title()

    {:ok, socket}
  end

  # ── Creation state (the 2026-08-06 five-AI redesign) ─────────────
  #
  # :new carries the starting-point recipe state: the archetype cards,
  # per-extension checked/config state, the tasks-extension flag
  # checklist, pending member invites, and the template preview. The
  # union rule throughout: archetype + template SEED, the user's explicit
  # toggles OVERRIDE (extension overrides survive an archetype switch;
  # flag tweaks soft-reset with it — Grok's semantics).
  defp assign_creation_state(%{assigns: %{live_action: :new}} = socket) do
    archetype_key = Archetypes.default_key()

    socket
    |> assign(
      archetypes: Archetypes.list(),
      archetype_key: archetype_key,
      ext_types: creation_ext_types(),
      flag_defs: creation_flag_defs(),
      ext_flag_defs: creation_ext_flag_defs(),
      ext_overrides: %{},
      ext_configs: %{},
      participants: [],
      add_open: false,
      add_role: "member",
      add_staged: nil,
      template_preview: nil,
      template_ref: nil,
      customized?: false,
      visibility: "private",
      cue_seen: %{},
      cue_marked: MapSet.new(),
      authz_actions: overridable_authz_actions(),
      authz_choices: default_authz_choices(),
      top_blocks: Features.creation_top_blocks(),
      # Defaults for every path: the :new form and the fail-closed
      # catch-all never embed the modules panel, and the template has to
      # be able to ask without a KeyError.
      can_manage_modules: false,
      current_user_uuid: nil
    )
    |> seed_capability_states()
    |> then(fn s ->
      # The ?template= deep link (the show page's "Use template" button)
      # seeds at mount like a selection would — previously it mounted
      # unseeded and healed only on the first validate.
      case s.assigns.selected_template do
        uuid when is_binary(uuid) and uuid != "" -> apply_template_selection(s, uuid)
        _ -> s
      end
    end)
  end

  defp assign_creation_state(socket) do
    assign(socket,
      archetypes: [],
      archetype_key: nil,
      ext_types: [],
      flag_defs: [],
      ext_flag_defs: %{},
      ext_overrides: %{},
      ext_configs: %{},
      participants: [],
      add_open: false,
      add_role: "member",
      add_staged: nil,
      template_preview: nil,
      template_ref: nil,
      customized?: false,
      # These two are the capability snapshot's inputs. The `:new` branch
      # seeds them from the catalog; omitting them here left the edit page
      # one replayed `pk_cue_seen` away from a KeyError, since that handler
      # is deliberately not gated on live_action.
      flag_states: %{},
      ext_states: %{},
      visibility: "private",
      cue_seen: %{},
      cue_marked: MapSet.new(),
      authz_actions: [],
      authz_choices: %{},
      top_blocks: []
    )
  end

  # Every AVAILABLE extension, tasks included: since the project page
  # became top-level tabs (2026-09-05) a task-less project is a
  # first-class shape — a class that is only its whiteboards — so its
  # on/off is a creation decision. Tasks renders as the first row of the
  # Task features drawer rather than in the Extensions list (it is what
  # that drawer configures); the reconciliation at save is the same.
  defp creation_ext_types do
    Extensions.list_types()
    |> Enum.filter(&Extensions.Registry.available?/1)
  rescue
    _ -> []
  end

  defp tasks_on?(assigns), do: Map.get(assigns.ext_states, "tasks", true)

  # Each kind reads ONLY its own field, so a submitted kind can never be
  # paired with another kind's uuid.
  # The queued entry comes from the picker's staged pick, so there is no
  # kind/uuid pairing to validate — but the pick still has to resolve to a
  # real subject, and the creator already owns the project.
  defp staged_participant(%{assigns: %{add_staged: nil}}, _role),
    do: {:error, gettext("Search for a person, team, or department first.")}

  defp staged_participant(%{assigns: %{add_staged: staged}} = socket, role) do
    if staged.kind == "person" and staged.uuid == Activity.actor_uuid(socket) do
      {:error, gettext("You already own this project.")}
    else
      {:ok, %{kind: staged.kind, uuid: staged.uuid, label: staged.label, role: role}}
    end
  end

  # People, teams and departments in one ranked list. Each row carries its
  # own kind, and anything already queued is filtered out so it can't be
  # added twice.
  defp parse_limit(n) when is_integer(n) and n > 0, do: n

  defp parse_limit(n) when is_binary(n) do
    case Integer.parse(n) do
      {i, _} -> max(i, 1)
      :error -> 8
    end
  end

  defp parse_limit(_), do: 8

  defp search_participants(socket, query, limit, taken) do
    q = query |> to_string() |> String.trim() |> String.downcase()

    available =
      participant_candidates(socket)
      |> Enum.reject(fn row -> {row.kind, row.uuid} in taken end)
      |> Enum.sort_by(fn row ->
        {participant_kind_order(row.kind), String.downcase(row.label)}
      end)

    if q == "" do
      browse_page(available, limit)
    else
      matches = Enum.filter(available, &String.contains?(String.downcase(&1.label), q))
      {Enum.take(matches, limit), length(matches) > limit}
    end
  end

  # The click-with-nothing-typed page. A flat take filled it entirely with
  # people on any real site, so teams and departments stayed invisible until
  # you guessed a name — the opposite of offering options before typing.
  # Show a slice of each kind instead.
  defp browse_page(available, limit) do
    per_kind = max(2, div(limit, 3))
    by_kind = Enum.group_by(available, & &1.kind)

    rows =
      Enum.flat_map(~w(person team department), fn kind ->
        by_kind |> Map.get(kind, []) |> Enum.take(per_kind)
      end)

    {rows, length(available) > length(rows)}
  end

  defp participant_candidates(socket) do
    # NOT person_options: those are staff PERSON uuids, and a membership row
    # keys on the core USER. A staff person with no account can't be a member
    # at all, so they don't appear.
    people = socket.assigns.participant_people

    teams =
      Enum.map(socket.assigns.team_options, fn {label, uuid} ->
        %{
          kind: "team",
          uuid: uuid,
          label: label,
          sublabel: gettext("Team"),
          icon: "hero-user-group"
        }
      end)

    departments =
      Enum.map(socket.assigns.department_options, fn {label, uuid} ->
        %{
          kind: "department",
          uuid: uuid,
          label: label,
          sublabel: gettext("Department"),
          icon: "hero-building-office"
        }
      end)

    people ++ teams ++ departments
  end

  defp participant_kind_order("person"), do: 0
  defp participant_kind_order("team"), do: 1
  defp participant_kind_order(_), do: 2

  defp valid_participant_role(role) when role in ~w(manager member viewer), do: role
  defp valid_participant_role(_), do: "member"

  # Flags that EXTENSIONS own, keyed by extension. The portal's three
  # public capabilities (submit / list / status) are the reason this is on
  # the creation page at all: enabling the portal mints a public capability
  # URL, and every capability defaults ON, so a form that hides them makes
  # the page's biggest access decision silently. Generic over the catalog,
  # so a provider-declared flag rides the same path.
  defp creation_ext_flag_defs do
    Features.catalog_by_extension()
    |> Enum.reject(fn {ext, _flags} -> ext.key == "tasks" end)
    |> Map.new(fn {ext, flags} -> {ext.key, flags} end)
  rescue
    _ -> %{}
  end

  # Extensions grouped by the JOB they do — see Registry.categories/0.
  defp creation_ext_groups(ext_types) do
    addons = Enum.reject(ext_types, &(&1.key == "tasks"))

    try do
      Extensions.Registry.group_by_category(addons)
    rescue
      _ -> [{"more", "More", addons}]
    end
  end

  # The actions a project may override, and the floors it resolves to with
  # nothing stored — i.e. the defaults the site already enforces.
  defp overridable_authz_actions do
    Enum.sort_by(Authz.overridable_actions(), & &1.settings_key)
  rescue
    _ -> []
  end

  defp agent_policy_switches do
    [
      {"take_started_task", gettext("Take over a task someone else started")},
      {"edit_foreign_text", gettext("Reword tasks it did not create")},
      {"amend_own_ledger", gettext("Amend or remove its own time and usage entries")}
    ]
  end

  defp default_authz_choices do
    Map.new(overridable_authz_actions(), fn %{settings_key: key, default: default} ->
      {key, default}
    end)
  end

  # Task-feature groups: the 13 flags are one flat wall today, which is the
  # findability complaint. Grouped by what the flag DOES, with a catch-all
  # so a provider-declared flag can never vanish from the form.
  @flag_groups [
    {"work", gettext_noop("Working on tasks"),
     ~w(assignees priorities labels subprojects dependencies statuses)},
    {"time", gettext_noop("Time & progress"), ~w(estimates progress scheduling ledger)},
    {"views", gettext_noop("Views"), ~w(view_board view_timeline view_calendar)}
  ]

  defp grouped_flag_defs(flag_defs) do
    known = Enum.flat_map(@flag_groups, fn {_k, _label, keys} -> keys end)

    groups =
      for {key, label, keys} <- @flag_groups,
          members = Enum.filter(flag_defs, &(&1.key in keys)),
          members != [],
          do: {key, label, Enum.sort_by(members, &Enum.find_index(keys, fn k -> k == &1.key end))}

    case Enum.reject(flag_defs, &(&1.key in known)) do
      [] -> groups
      rest -> groups ++ [{"more", gettext_noop("More"), rest}]
    end
  end

  # The tasks extension's flag catalog — the Customize checklist.
  defp creation_flag_defs do
    Features.catalog_by_extension()
    |> Enum.find_value([], fn {ext, flags} -> if ext.key == "tasks", do: flags end)
  rescue
    _ -> []
  end

  # (Re)computes checked states from the current archetype + template +
  # explicit extension overrides. Flag layering (the union rule, panel-
  # hardened): archetype preset → TEMPLATE feature pins on top (what the
  # template author froze is the user's visible truth) — an archetype/
  # template switch soft-resets them. Template extension CONFIGS seed the
  # inline fields too (they'd otherwise render blank and clobber the
  # carried values on save — the panel's #2).
  defp seed_capability_states(socket) do
    {flag_states, ext_states} = compute_seed_states(socket.assigns, socket.assigns.archetype_key)

    template_configs =
      case socket.assigns.template_preview do
        %{} = preview -> Map.get(preview, :extension_configs, %{})
        _ -> %{}
      end

    # Template configs are the base; anything the user already typed wins.
    ext_configs = Map.merge(template_configs, socket.assigns.ext_configs)

    assign(socket, flag_states: flag_states, ext_states: ext_states, ext_configs: ext_configs)
  end

  # The union rule as a PURE function of (assigns, archetype key) — the
  # single source for the live seed AND the per-archetype receipt
  # variants (which show what SWITCHING to that card would produce).
  defp compute_seed_states(assigns, archetype_key) do
    archetype = Archetypes.get(archetype_key)
    preset = archetype && Features.get_preset(archetype.preset)
    preset_flags = (preset && preset.flags) || %{}

    {template_exts, template_flags} =
      case assigns.template_preview do
        %{extensions: exts} = preview -> {exts, Map.get(preview, :features, %{})}
        _ -> {[], %{}}
      end

    # Task flags AND the flags extensions own (the portal's public
    # capabilities are the load-bearing case): both live in one
    # `flag_states` map, so tracking, pinning and the union rule need no
    # special case for either.
    # A flag with a site default starts where a new project would land
    # without a choice (`Features.site_default_values/0`), not at the
    # catalog's default: the box shows what the project will get.
    site = Features.site_default_values()

    flag_states =
      (assigns.flag_defs ++ Enum.flat_map(assigns.ext_flag_defs, fn {_k, flags} -> flags end))
      |> Map.new(fn flag ->
        seeded = Map.get(preset_flags, flag.key, Map.get(site, flag.key, flag.default))
        {flag.key, Map.get(template_flags, flag.key, seeded)}
      end)

    seed_exts = ((archetype && archetype.extensions) || []) ++ template_exts
    off_exts = (archetype && Map.get(archetype, :extensions_off, [])) || []

    ext_states =
      Map.new(assigns.ext_types, fn ext ->
        # The off-list suppresses a DEFAULT, it doesn't veto a choice: an
        # extension the archetype or the template explicitly seeds still
        # wins, and anything the user toggled wins over both.
        default_on = ext.default_enabled and ext.key not in off_exts
        seeded = default_on or ext.key in seed_exts

        {ext.key, Map.get(assigns.ext_overrides, ext.key, seeded)}
      end)

    {flag_states, ext_states}
  end

  # Hub gate map + creation presets. :edit resolves the real project's
  # gates; :new uses catalog defaults (what a fresh project would get) and
  # offers the preset picker, defaulted from the site-wide setting.
  defp assign_fx_and_presets(socket) do
    case socket.assigns[:project] do
      %Project{uuid: uuid} = project when is_binary(uuid) ->
        assign(socket, fx: Features.gates(project), presets: [], preset_key: nil)

      _ ->
        assign(socket,
          fx: Features.default_gates(),
          presets: Features.presets(),
          preset_key: Features.default_preset_key()
        )
    end
  end

  defp assign_ai_translate(socket) do
    resource = if socket.assigns.live_action == :edit, do: socket.assigns.project, else: nil

    FormGlue.assign_ai_translation(
      socket,
      "project",
      resource,
      PhoenixKitProjects.AITranslateBinding
    )
  end

  defp apply_action(socket, :new, params) do
    if Authz.can_use_templates?(socket.assigns[:phoenix_kit_current_scope]),
      do: apply_new(socket, params),
      else: refuse_new(socket)
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    # Any project uuid used to load straight into the edit form. Templates
    # keep riding the route's module permission (they have no membership
    # rows); a real project needs :edit_settings, and a refusal is shaped
    # like not-found so the form can't be used to probe for existence.
    project =
      case Projects.get_project(id) do
        %Project{is_template: true} = template ->
          if Authz.can_use_templates?(socket.assigns[:phoenix_kit_current_scope]), do: template

        %Project{} = project ->
          if Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, :edit_settings),
            do: project

        other ->
          other
      end

    case project do
      nil ->
        socket
        |> assign(
          page_title: "",
          project: %Project{},
          live_action: :edit,
          can_manage_modules: false,
          current_user_uuid: nil,
          templates: [],
          selected_template: nil
        )
        |> assign_form(Projects.change_project(%Project{}))
        |> WebHelpers.close_refused(gettext("Project not found."), Paths.projects())

      project ->
        # The record the form edits holds short refs (`#ACME-42`) where the
        # row holds tokens: an untouched description is then no change, and
        # a changed one is expanded again when it is written.
        project = PhoenixKitProjects.RefText.collapse_fields(project, [:description])

        socket
        # Trail: Admin Panel / Projects / <parents…> / <name> — the header
        # names the project (linked to its page), the tab reads "Edit
        # <name>" (core's admin-header-trail guide). The drawer has no
        # trail, so its heading names the project too.
        |> assign(Crumbs.edit_project(project, socket.assigns[:phoenix_kit_current_scope]))
        |> assign(
          Crumbs.edit_titles(
            Project.localized_name(project, L10n.current_content_lang()),
            Paths.project(project)
          )
        )
        |> assign(
          # Its assignee rows with it: every change of the form asks who the
          # project has now (a record with none or several has no mirror).
          project: AssigneeSet.preload(project),
          live_action: :edit,
          can_manage_modules:
            not project.is_template and
              Authz.can?(
                socket.assigns[:phoenix_kit_current_scope],
                project,
                :manage_modules
              ),
          current_user_uuid:
            Authz.subject_user_uuid_of(socket.assigns[:phoenix_kit_current_scope]),
          templates: [],
          selected_template: nil
        )
        |> assign_form(Projects.change_project(project))
    end
  end

  # Fail-closed catch-all: a tampered or partial emit-session can land
  # `:edit` here without an `"id"` key. Render placeholders + flash, then
  # `close_or_navigate/2` emits `:closed` so the host pops the modal.
  defp apply_action(socket, :edit, _params) do
    socket
    |> assign(
      page_title: "",
      project: %Project{},
      live_action: :edit,
      templates: [],
      selected_template: nil
    )
    |> assign_form(Projects.change_project(%Project{}))
    |> WebHelpers.close_refused(gettext("Project not found."), Paths.projects())
  end

  # `:new` as the router's permission would have it: without it, no template
  # is listed or previewed.
  defp refuse_new(socket) do
    project = %Project{}

    socket
    |> assign(
      page_title: "",
      project: project,
      live_action: :new,
      templates: [],
      selected_template: nil
    )
    |> assign_form(Projects.change_project(project))
    |> WebHelpers.close_refused(
      gettext("You don't have permission to do that here."),
      Paths.projects()
    )
  end

  defp apply_new(socket, params) do
    template_uuid = Map.get(params, "template")
    templates = Projects.list_templates()
    project = %Project{}

    socket
    |> assign(Crumbs.section())
    |> assign(
      # Trail: Admin Panel / Projects / New project (see `Web.Crumbs`).
      page_title: gettext("New project"),
      project: project,
      live_action: :new,
      templates: templates,
      selected_template: template_uuid
    )
    |> assign_form(Projects.change_project(project))
  end

  defp assign_form(socket, cs) do
    socket
    |> assign(form: to_form(cs), key_field: key_field(socket, cs))
    |> then(fn s ->
      if Map.has_key?(s.assigns, :assignee_selected),
        do: refresh_assignee_chip(s),
        else: s
    end)
  end

  # ── The assignee picker (`Web.Components.AssigneeField`) ──────────

  # A project has any number of assignees (V30), as a task: the picker
  # adds, ✕ removes (the boss, 2026-11-03).
  defp assign_assignee_picker(socket) do
    project = socket.assigns[:project]

    socket
    |> AssigneeField.init(project,
      can_assign?: picker_allowed?(socket),
      source: "project_form"
    )
    |> refresh_assignee_chip()
  end

  defp refresh_assignee_chip(%{assigns: %{form: %Phoenix.HTML.Form{source: cs}}} = socket),
    do: AssigneeField.set_selected(socket, AssigneeField.changeset_keys(cs))

  defp refresh_assignee_chip(socket), do: socket

  @doc false
  # `AssigneeField` callback: whoever may save this form may say whose the
  # project is, while the project's assignees are on.
  def picker_allowed?(socket) do
    write_allowed?(socket) and
      case socket.assigns[:project] do
        %Project{uuid: uuid} when is_binary(uuid) ->
          Features.on?(Projects.get_project(uuid) || %Project{}, "assignees")

        _ ->
          true
      end
  rescue
    _ -> false
  end

  @doc false
  # `AssigneeField` callback: the whole new list into the form, as if
  # posted (saved with Save).
  def picker_set(socket, keys) do
    attrs =
      (socket.assigns.form.params || %{})
      |> Map.put("assignees", AssigneeField.posted(keys))
      |> merge_attrs(socket)

    cs =
      Projects.change_project(socket.assigns.project, attrs,
        enforce_scheduled_date_required: false
      )

    socket
    |> assign_form(cs)
    |> WebHelpers.mark_dirty()
  end

  # The form's tabs, the open one and the ones holding an error.
  @panes ~w(project schedule settings)

  defp prepare_render(assigns) do
    panes = [
      {"project", gettext("Project")},
      {"schedule", gettext("Schedule")},
      {"settings", gettext("Settings")}
    ]

    assign(assigns,
      panes: panes,
      pane: FormParts.open_pane(panes, assigns[:form_pane]),
      pane_errors:
        FormParts.error_panes([assigns.form.source], %{
          name: "project",
          description: "project",
          key: "project",
          external_url: "settings",
          external_label: "settings",
          start_mode: "schedule",
          scheduled_start_date: "schedule",
          status_entity_uuid: "settings"
        })
    )
  end

  # The project's name as typed, in the language whose tab is open.
  defp project_title(assigns) do
    typed =
      assigns.form.source
      |> Ecto.Changeset.apply_changes()
      |> Project.localized_name(assigns[:current_lang])

    case typed && String.trim(typed) do
      name when is_binary(name) and name != "" -> name
      _ -> ""
    end
  end

  # What the Key input says under itself (`PhoenixKitProjects.Refs`): for a
  # new project the key its name suggests — what it gets if the field is
  # left empty; for an existing one the keys it was renamed from, which
  # keep working. A template has no key of its own to choose.
  defp key_field(socket, %Ecto.Changeset{data: data} = cs) do
    cond do
      Ecto.Changeset.get_field(cs, :is_template) ->
        nil

      is_nil(data.uuid) ->
        %{
          suggestion: Projects.suggest_project_key(Ecto.Changeset.get_field(cs, :name)),
          former: []
        }

      true ->
        former =
          case socket.assigns[:key_field] do
            %{former: former, for: uuid} when uuid == data.uuid -> former
            _ -> Projects.former_keys(data)
          end

        %{suggestion: data.key, former: former, for: data.uuid}
    end
  end

  # Staff option lists for the members/participants pickers, loaded once;
  # none for a refused form.
  defp assign_assignee_state(%{assigns: %{refused?: true}} = socket),
    do: assign(socket, participant_people: [], team_options: [], department_options: [])

  defp assign_assignee_state(socket) do
    assign(socket,
      participant_people: load_participant_people(),
      team_options: load_teams(),
      department_options: load_departments()
    )
  end

  # `rescue` so a `phoenix_kit_staff` DB hiccup degrades to an empty picker
  # rather than taking the form down (same pattern as the context's staff
  # lookups + `AssignmentFormLive`).
  defp load_teams do
    PhoenixKitProjects.People.list_teams()
    |> Enum.map(&{"#{&1.name} (#{&1.department.name})", &1.uuid})
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError, Ecto.QueryError] ->
      Logger.warning("[Projects] load_teams failed: #{Exception.message(e)}")
      []
  end

  defp load_departments do
    PhoenixKitProjects.People.list_departments() |> Enum.map(&{&1.name, &1.uuid})
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError, Ecto.QueryError] ->
      Logger.warning("[Projects] load_departments failed: #{Exception.message(e)}")
      []
  end

  # People who can actually hold a membership: a staff person linked to a
  # core account, labelled by name (falling back to the email).
  defp load_participant_people do
    PhoenixKitProjects.People.list_people()
    |> Enum.filter(& &1.user)
    |> Enum.map(fn person ->
      %{
        kind: "person",
        uuid: person.user.uuid,
        label: person.name || person.user.email,
        sublabel: person.user.email,
        icon: "hero-user"
      }
    end)
    |> Enum.uniq_by(& &1.uuid)
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError, Ecto.QueryError] ->
      Logger.warning("[Projects] load_participant_people failed: #{Exception.message(e)}")
      []
  end

  # None for a refused form, like the staff lists.
  defp assign_status_options(%{assigns: %{refused?: true}} = socket),
    do: assign(socket, statuses_available: false, status_entities: [])

  defp assign_status_options(socket) do
    assign(socket,
      statuses_available: Statuses.available?(),
      status_entities: status_entity_options()
    )
  end

  # Grouped status-source entities for the selector (status catalogs first,
  # then any other entity). Empty when entities is unavailable — the
  # selector then shows just the "Shared default" option.
  defp status_entity_options, do: Statuses.list_status_source_entities()

  # Computes the preview of statuses that the currently-selected entity
  # would supply (the records that get cemented at start). "Shared default"
  # (nil) previews the shared catalog without provisioning it. Must run
  # after `assign_form/2` since it reads the form's current value.
  defp assign_status_preview(socket) do
    preview =
      if socket.assigns.statuses_available do
        case selected_status_entity_uuid(socket) do
          nil -> Statuses.shared_catalog_statuses()
          uuid -> Statuses.list_catalog_statuses(uuid)
        end
      else
        []
      end

    assign(socket, status_preview: preview)
  end

  defp selected_status_entity_uuid(socket) do
    case socket.assigns.form[:status_entity_uuid].value do
      v when v in [nil, ""] -> nil
      v -> to_string(v)
    end
  end

  # The 3-way status-translation control: "" = inherit global, "true" =
  # force on, "false" = force off. Tracked in an assign so it survives
  # `validate` re-renders, then folded into `settings` JSONB on save.
  defp assign_status_mode(socket),
    do: assign(socket, status_translation_mode: status_mode_string(socket.assigns.project))

  defp status_mode_string(project) do
    case Project.status_translation_override(project) do
      true -> "true"
      false -> "false"
      _ -> ""
    end
  end

  defp apply_status_mode_to_attrs(attrs, params, project) do
    base = project.settings || %{}

    settings =
      case Map.get(params, "status_translation_mode") do
        "true" -> Map.put(base, "use_status_translations", true)
        "false" -> Map.put(base, "use_status_translations", false)
        _ -> Map.delete(base, "use_status_translations")
      end

    Map.put(attrs, "settings", settings)
  end

  @doc false
  # The events that write. `confirm_action_ok` replays a confirmed event by
  # calling `handle_event/3` directly, past the hook, so it gates the event
  # it replays (a confirmed Close is no write and still leaves).
  def write_events,
    do: ~w(save generate_default_statuses end_project resume_project remove_cover)

  @doc false
  # What opening this form needed (`apply_action/3`): the projects module
  # for a new project or a template, `:edit_settings` on a project — asked of
  # the live scope and of the project as stored NOW (`Web.WriteGate`).
  def write_allowed?(socket) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    case {socket.assigns[:live_action], socket.assigns[:project]} do
      {:new, _} ->
        Authz.can_use_templates?(scope)

      {:edit, %Project{uuid: uuid}} when is_binary(uuid) ->
        case Projects.get_project(uuid) do
          %Project{is_template: true} -> Authz.can_use_templates?(scope)
          %Project{} = project -> Authz.can?(scope, project, :edit_settings)
          _ -> false
        end

      _ ->
        false
    end
  end

  @doc false
  # The AI-translate modal's events need the same (`Web.AITranslateGate`).
  def ai_translate_allowed?(socket), do: write_allowed?(socket)

  @impl true
  # ── Participants (pending access, applied after create) ──────────
  #
  # One queue for people AND groups. People become membership rows; teams
  # and departments become access grants. Each carries its own role and
  # there's no cap on either — the previous UI was one email row plus a
  # single "Responsible" picker, which read as though a project could only
  # ever have one of anything.

  def handle_event("switch_language", %{"lang" => lang_code}, socket) do
    {:noreply, handle_switch_language(socket, lang_code)}
  end

  # The form's tabs (`FormParts.form_tabs/1`): only which one shows.
  def handle_event("set_form_pane", %{"pane" => pane}, socket) when pane in @panes,
    do: {:noreply, assign(socket, :form_pane, pane)}

  def handle_event("set_form_pane", _params, socket), do: {:noreply, socket}

  # A cued section reports itself when the reader opens it. From then on
  # its baseline is what they just saw.
  def handle_event(unquote(ChangeCue.seen_event()), %{"region" => region}, socket) do
    {:noreply, mark_region_seen(socket, region)}
  end

  def handle_event("open_add_participant", _params, socket) do
    {:noreply, assign(socket, add_open: true)}
  end

  def handle_event("close_add_participant", _params, socket) do
    {:noreply, reset_add_form(socket)}
  end

  # The picker's three events. Rows are {kind, uuid, label} so a pick is
  # self-describing — nothing pairs a kind chosen in one control with an id
  # chosen in another.
  # The people directory answers only someone who may save this form (it
  # names people and their email), never more than a page at a time.
  def handle_event("participant_search", %{"q" => q} = params, socket) when is_binary(q) do
    if write_allowed?(socket) do
      limit = params["limit"] |> parse_limit() |> min(50)

      taken = Enum.map(socket.assigns.participants, &{&1.kind, &1.uuid})
      {rows, has_more} = search_participants(socket, q, limit, taken)

      {:noreply,
       push_event(socket, "participant_results", %{q: q, results: rows, has_more: has_more})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("participant_search", _params, socket), do: {:noreply, socket}

  def handle_event("participant_pick", %{"kind" => kind, "uuid" => uuid} = params, socket) do
    label = Map.get(params, "label", "")

    socket =
      if valid_participant_kind(kind) == kind and uuid != "" do
        assign(socket, add_staged: %{kind: kind, uuid: uuid, label: label})
      else
        socket
      end

    {:noreply, push_event(socket, "participant_staged", %{})}
  end

  def handle_event("clear_staged_participant", _params, socket) do
    {:noreply, assign(socket, add_staged: nil)}
  end

  def handle_event("add_participant", params, %{assigns: %{live_action: :new}} = socket) do
    role = valid_participant_role(Map.get(params, "role"))

    case staged_participant(socket, role) do
      {:ok, entry} ->
        if Enum.any?(
             socket.assigns.participants,
             &(&1.kind == entry.kind and &1.uuid == entry.uuid)
           ) do
          {:noreply, reset_add_form(socket)}
        else
          socket
          |> assign(participants: socket.assigns.participants ++ [entry])
          |> reset_add_form()
          |> then(&{:noreply, &1})
        end

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("add_participant", _params, socket), do: {:noreply, socket}

  def handle_event("remove_participant", %{"uuid" => uuid}, socket) do
    {:noreply,
     assign(socket, participants: Enum.reject(socket.assigns.participants, &(&1.uuid == uuid)))}
  end

  # AI-translate modal events handled by `use ...AITranslate.Embed`.

  # Don't stamp `:action, :validate` here. Phoenix's `to_form/1` only
  # surfaces field errors when the changeset has an action set, so leaving
  # it nil during `phx-change` keeps the form visually clean while the
  # user is still typing — errors only render after a failed submit (where
  # `Repo.insert/1` / `update/1` auto-stamps `:insert` or `:update`).
  # Without this, toggling the start-mode select would light up
  # "can't be blank" on Name and "required for scheduled projects" on the
  # just-revealed date field even though the user has touched neither.
  # The changeset is still rebuilt so reactive bits stay in sync
  # with form state.
  def handle_event("remove_cover", _params, %{assigns: %{live_action: :edit}} = socket),
    do: {:noreply, put_cover(socket, nil)}

  # What the sub-project's row waits on in its parent (see
  # `assign_subproject_link/2`); rights re-read on every change.
  def handle_event(
        "add_link_dep",
        %{"depends_on_uuid" => dep},
        %{assigns: %{sp_link: %Assignment{}}} = socket
      )
      when is_binary(dep) and dep != "",
      do: {:noreply, change_link_dep(socket, dep, :add)}

  def handle_event(
        "remove_link_dep",
        %{"uuid" => dep},
        %{assigns: %{sp_link: %Assignment{}}} = socket
      )
      when is_binary(dep),
      do: {:noreply, change_link_dep(socket, dep, :remove)}

  def handle_event(event, _params, socket) when event in ~w(add_link_dep remove_link_dep),
    do: {:noreply, socket}

  # The browser's time zone (`PkpZone`): the viewer's own when their profile
  # names none, so the scheduled start is typed on their clock.
  def handle_event("pkp_zone", %{"zone" => zone}, socket) do
    if L10n.use_browser_zone(socket.assigns[:phoenix_kit_current_scope], zone),
      do: {:noreply, assign(socket, :viewer_zone, zone)},
      else: {:noreply, socket}
  end

  # Without a zone (a crafted event): nothing, never a crash that restarts
  # the form and loses what was typed (codex, 2026-11-26).
  def handle_event("pkp_zone", _params, socket), do: {:noreply, socket}

  def handle_event("validate", %{"project" => attrs} = params, socket) do
    selected_template = Map.get(params, "template_uuid", socket.assigns.selected_template)
    attrs = merge_attrs(attrs, socket)

    cs =
      Projects.change_project(socket.assigns.project, attrs,
        enforce_scheduled_date_required: false
      )

    {:noreply,
     socket
     |> assign(selected_template: selected_template)
     |> assign(
       status_translation_mode:
         Map.get(params, "status_translation_mode", socket.assigns.status_translation_mode)
     )
     |> assign_completion_choice(params["completion"])
     |> assign_posted_header(params["header"])
     |> track_creation_state(params)
     |> assign_form(cs)
     |> assign_status_preview()
     |> WebHelpers.mark_dirty()}
  end

  def handle_event("save", %{"project" => attrs} = params, socket) do
    if socket.assigns.ai_in_flight == [] do
      template_uuid = Map.get(params, "template_uuid", nil) |> Values.blank_to_nil()

      # Save-time gate re-resolution (panel R3-4): a mid-edit toggle in
      # another session binds THIS submit, not the mount-time snapshot.
      # (:new has no project row yet — catalog defaults, unchanged.)
      fx = save_time_fx(socket)
      socket = assign(socket, fx: fx)

      # No field of this form posts `project[settings]`: the settings are
      # folded below, server-side, from the project as it is NOW (the
      # Modules panel writes the same JSONB from another page, and a
      # mount-time copy would silently revert it). A posted map is dropped.
      project = fresh_project(socket.assigns.project)

      attrs =
        attrs
        |> Map.delete("settings")
        # Server-owned: `Project.changeset/2` casts them for the context's
        # own callers, so the form drops what it never draws — a crafted
        # `project[is_template]=false` turned a template into an ownerless
        # project, and the lifecycle stamps skipped start/end/archive (their
        # cementing, history and broadcasts).
        |> Map.drop(@server_owned)
        |> merge_attrs(socket)
        |> AssigneeField.vet_posted(socket.assigns.project)
        |> maybe_apply_status_mode(params, project, fx)
        |> apply_project_type(params, project, socket.assigns[:can_manage_modules] == true)
        |> apply_new_completion(params, socket.assigns.live_action)
        |> strip_gated_project_attrs(fx)

      socket =
        assign(socket, preset_key: Map.get(params, "project_preset", socket.assigns[:preset_key]))

      save(socket, socket.assigns.live_action, attrs, template_uuid)
    else
      # AI translation in flight on at least one lang. Block save —
      # the worker is about to write to `translations` and a save now
      # would race the worker's persist. The form's save button is
      # disabled when `@ai_in_flight != []`, but a stray
      # keyboard shortcut / `phx-key=Enter` could still submit, so this is the
      # belt-and-suspenders guard.
      {:noreply,
       put_flash(
         socket,
         :info,
         gettext("Hold on — wait for the translation to finish before saving.")
       )}
    end
  end

  # Creates a fresh default status list (`project_statuses`, auto-incrementing
  # if taken) and selects it for this project. Always a new entity — so a
  # user who has edited a previous generated list gets a clean one for the
  # next project. Reloads the selector options.
  def handle_event("generate_default_statuses", _params, socket) do
    if save_time_fx(socket).statuses do
      do_generate_default_statuses(socket)
    else
      {:noreply,
       put_flash(socket, :error, gettext("This feature is turned off for this project."))}
    end
  end

  # Ending ongoing work asks first (`Components.ConfirmAction`).
  def handle_event("request_confirm", params, socket),
    do:
      {:noreply,
       ConfirmAction.request(socket, params, ~w(end_project cancel remove_project_file))}

  def handle_event("confirm_action_cancel", _params, socket),
    do: {:noreply, ConfirmAction.clear(socket)}

  def handle_event("confirm_action_ok", _params, socket) do
    case ConfirmAction.take(socket) do
      {nil, socket} ->
        {:noreply, socket}

      # The confirmed event runs past the write hook (a direct call), so
      # it is gated here, one event at a time: a write is re-asked, a
      # Close is not, so a person who lost the right can still leave.
      {%{event: event, params: params}, socket} ->
        case WriteGate.gate(event, params, socket) do
          {:halt, socket} -> {:noreply, socket}
          {:cont, socket} -> handle_event(event, params, socket)
        end
    end
  end

  def handle_event("end_project", _params, socket),
    do: {:noreply, end_or_resume(socket, :end)}

  # The project's files (`assign_project_files/1`): the upload's own form,
  # a cancelled upload, a file taken off (asked first, `ConfirmAction`).
  def handle_event("project_files_validate", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_project_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :project_files, ref)}

  def handle_event("remove_project_file", %{"uuid" => file_uuid}, socket) do
    if project_files_allowed?(socket) do
      case Attachments.remove_file(
             socket.assigns.project,
             file_uuid,
             Activity.actor_uuid(socket)
           ) do
        :ok ->
          Activity.log("projects.file_removed",
            actor_uuid: Activity.actor_uuid(socket),
            resource_type: "project",
            resource_uuid: socket.assigns.project.uuid,
            metadata: %{"file_uuid" => file_uuid}
          )

          {:noreply, socket |> load_project_files() |> put_flash(:info, gettext("File removed."))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Could not remove the file."))}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You don't have permission to manage files here."))}
    end
  end

  def handle_event("resume_project", _params, socket),
    do: {:noreply, end_or_resume(socket, :resume)}

  def handle_event("cancel", _params, socket) do
    {:noreply, WebHelpers.close_or_navigate(socket, back_path(socket, Paths.projects()))}
  end

  # The form's id, one per popup: the Save button sits outside the form
  # (`form=`), and two project popups stacked on one page must each submit
  # their own (panel review, list 3). On its own page it stays "project-form".
  defp form_dom_id(%{embed_frame_ref: ref}) when is_integer(ref), do: "project-form-f#{ref}"
  defp form_dom_id(_assigns), do: "project-form"

  defp dom_suffix(%{embed_frame_ref: ref}) when is_integer(ref), do: "-f#{ref}"
  defp dom_suffix(_assigns), do: ""

  # The saved project this form opened (its persisted fields), for the
  # reconnect's draft check; nil while it is new (nothing to write over).
  defp record_version(%Project{uuid: uuid} = project) when is_binary(uuid) do
    fields = Map.take(project, Project.__schema__(:fields))
    data = :erlang.term_to_binary(fields, [:deterministic])
    :crypto.hash(:sha256, data) |> Base.url_encode64(padding: false)
  end

  defp record_version(_), do: nil

  # ── Creation-state tracking (:new only; no-op on :edit) ──────────

  defp track_creation_state(%{assigns: %{live_action: :new}} = socket, params) do
    # A template/archetype switch RESEEDS the checked states — the
    # checkbox params in that same cycle reflect the PRE-switch render,
    # so applying them would immediately undo the reseed (and mint
    # spurious overrides). Skip diff-tracking on switch cycles.
    switched? = template_switching?(socket, params) or archetype_switching?(socket, params)
    before = capability_snapshot(socket.assigns)

    socket
    |> track_template(params)
    |> track_archetype(params)
    |> then(fn s ->
      if switched?, do: s, else: s |> track_extensions(params) |> track_flags(params)
    end)
    |> track_authz(params)
    |> track_visibility(params)
    |> assign(add_role: valid_participant_role(Map.get(params, "role", socket.assigns.add_role)))
    |> flash_changed_sections(before)
  end

  defp track_creation_state(socket, _params), do: socket

  # Which collapsed sections did this change actually touch? Picking a
  # starting point rewrites the capability checklists, and enabling an
  # extension can add or remove a permission row — all of it inside
  # sections the reader isn't looking at. Flashing the ones that changed
  # says "that click landed here" without opening anything or moving the
  # page. Nothing flashes when nothing changed, so typing a name is silent.
  defp capability_snapshot(assigns) do
    %{
      flags: assigns.flag_states,
      exts: assigns.ext_states,
      authz_rows: assigns |> visible_authz_actions() |> Enum.map(& &1.settings_key),
      # Blank-normalised: the form's value is the RAW param once anything has
      # been posted, so "Use global default" read as `""` against a `nil`
      # baseline and cued the Start-from drawer on the first change of
      # anything (Max, 2026-10-05: a dot with nothing to see).
      statuses: Values.blank_to_nil(assigns.form[:status_entity_uuid].value),
      start_mode: assigns.form[:start_mode].value
    }
  end

  # Diffed against what the reader last SAW in each section, not against the
  # previous keystroke. Flipping a preset back and forth used to leave every
  # section marked even though nothing differed from where they started —
  # the mark had come to mean "an event happened" rather than "there is
  # something here you haven't seen".
  defp flash_changed_sections(socket, _before) do
    now = capability_snapshot(socket.assigns)
    seen = socket.assigns.cue_seen

    changes =
      Map.new(cue_regions(), fn region ->
        {region, region_diff(region, Map.get(seen, region, %{}), now)}
      end)

    {changed, settled} = Enum.split_with(changes, fn {_region, ids} -> ids != [] end)
    marked = socket.assigns.cue_marked

    # Only clear what is actually marked. Sending a clear for every settled
    # section would fire on each keystroke — the same noise the diff exists
    # to avoid.
    to_clear = settled |> Enum.map(&elem(&1, 0)) |> Enum.filter(&MapSet.member?(marked, &1))

    socket
    |> assign(cue_marked: changed |> Enum.map(&elem(&1, 0)) |> MapSet.new())
    |> ChangeCue.clear(to_clear)
    |> ChangeCue.push(Map.new(changed), announce: gettext("Project setup updated"))
  end

  # The baseline starts at what the page renders, not empty — otherwise the
  # first change reports every row as new, because nothing had been "seen".
  defp assign_cue_baseline(%{assigns: %{live_action: :new}} = socket) do
    snap = capability_snapshot(socket.assigns)
    assign(socket, cue_seen: Map.new(cue_regions(), &{&1, region_state(&1, snap)}))
  rescue
    _ -> socket
  end

  defp assign_cue_baseline(socket), do: socket

  defp mark_region_seen(socket, region) do
    if region in cue_regions() do
      state = region_state(region, capability_snapshot(socket.assigns))

      assign(socket,
        cue_seen: Map.put(socket.assigns.cue_seen, region, state),
        cue_marked: MapSet.delete(socket.assigns.cue_marked, region)
      )
    else
      socket
    end
  end

  defp cue_regions, do: ~w(create-features create-extensions create-people create-start)

  # What each section shows the reader, as a flat map — the unit the
  # baseline is compared against.
  defp region_state("create-features", snap), do: snap.flags
  defp region_state("create-extensions", snap), do: snap.exts
  defp region_state("create-people", snap), do: Map.new(snap.authz_rows, &{&1, true})

  defp region_state("create-start", snap),
    do: %{
      "statuses" => snap.statuses,
      "start_mode" => snap.start_mode,
      "scheduling" => Map.get(snap.flags, "scheduling"),
      "statuses_flag" => Map.get(snap.flags, "statuses")
    }

  defp region_diff(region, seen, now) do
    current = region_state(region, now)

    keys =
      (Map.keys(seen) ++ Map.keys(current))
      |> Enum.uniq()
      |> Enum.filter(&(Map.get(seen, &1) != Map.get(current, &1)))

    Enum.map(keys, &cue_target_id(region, &1))
  end

  defp cue_target_id("create-features", key), do: "flag-row-" <> key
  defp cue_target_id("create-extensions", key), do: "ext-row-" <> key
  defp cue_target_id("create-people", key), do: "authz-row-" <> key
  # Start-from has no per-row ids worth highlighting, so any change there
  # cues the section itself.
  defp cue_target_id("create-start", _key), do: "create-start"

  # "Who can X" floors. Only known actions with known choices survive;
  # anything else keeps whatever the socket already held, so a crafted
  # param can neither invent an action nor smuggle an unknown floor.
  defp track_visibility(socket, params) do
    case Map.get(params, "visibility") do
      v when v in ["private", "everyone"] -> assign(socket, visibility: v)
      _ -> socket
    end
  end

  defp track_authz(socket, params) do
    case Map.get(params, "authz") do
      submitted when is_map(submitted) ->
        choices =
          Enum.reduce(socket.assigns.authz_actions, socket.assigns.authz_choices, fn action,
                                                                                     acc ->
            case Map.get(submitted, action.settings_key) do
              value when value in ["anyone", "members", "managers"] ->
                Map.put(acc, action.settings_key, value)

              _ ->
                acc
            end
          end)

        assign(socket, authz_choices: choices)

      _ ->
        socket
    end
  end

  # Compared against template_ref, NOT the preview: a bogus/deleted uuid
  # leaves the preview nil, and comparing against it made EVERY validate a
  # "switch" — permanently dead checkbox tracking + a preview query per
  # keystroke (the panel's stuck-guard find).
  defp template_switching?(socket, params) do
    case Map.get(params, "template_uuid") do
      nil -> false
      value -> value != (socket.assigns.template_ref || "")
    end
  end

  defp archetype_switching?(socket, params) do
    case Map.get(params, "archetype") do
      nil -> false
      key -> key != socket.assigns.archetype_key and Archetypes.get(key) != nil
    end
  end

  defp track_template(socket, params) do
    case Map.get(params, "template_uuid") do
      nil -> socket
      value -> apply_template_selection(socket, value)
    end
  end

  # Shared by validate-tracking AND the mount-time ?template= deep link
  # (which previously mounted unseeded). template_ref records what we
  # PROCESSED, valid or not — the switching? comparison keys on it.
  defp apply_template_selection(socket, value) do
    cond do
      value == (socket.assigns.template_ref || "") ->
        socket

      value == "" ->
        socket
        |> assign(template_ref: nil, template_preview: nil)
        |> seed_capability_states()

      true ->
        preview = Projects.template_preview(value)

        socket
        |> assign(
          template_ref: value,
          template_preview: preview && Map.put(preview, :uuid, value)
        )
        |> seed_capability_states()
    end
  end

  # Archetype switch: soft-reset the flags to the new preset, keep the
  # user's explicit EXTENSION overrides (Grok's semantics).
  defp track_archetype(socket, %{"archetype" => key}) do
    if is_binary(key) and key != socket.assigns.archetype_key and Archetypes.get(key) do
      socket |> assign(archetype_key: key) |> seed_capability_states()
    else
      socket
    end
  end

  defp track_archetype(socket, _params), do: socket

  # Extension checkbox diffs become explicit overrides (they survive an
  # archetype switch); config fields merge per extension.
  defp track_extensions(socket, params) do
    ext_params = Map.get(params, "ext", %{})

    {states, overrides} =
      Enum.reduce(
        socket.assigns.ext_types,
        {socket.assigns.ext_states, socket.assigns.ext_overrides},
        fn ext, {states, overrides} ->
          case Map.get(ext_params, ext.key) do
            nil ->
              {states, overrides}

            value ->
              checked = value == "true"

              if checked == Map.get(states, ext.key) do
                {states, overrides}
              else
                {Map.put(states, ext.key, checked), Map.put(overrides, ext.key, checked)}
              end
          end
        end
      )

    configs =
      params
      |> Map.get("ext_config", %{})
      |> Enum.reduce(socket.assigns.ext_configs, fn {key, fields}, acc ->
        if is_map(fields), do: Map.put(acc, key, fields), else: acc
      end)

    assign(socket,
      ext_states: states,
      ext_overrides: overrides,
      ext_configs: configs,
      customized?: socket.assigns.customized? or overrides != socket.assigns.ext_overrides
    )
  end

  defp track_flags(socket, params) do
    flag_params = Map.get(params, "flag", %{})

    if flag_params == %{} do
      socket
    else
      states =
        Map.new(socket.assigns.flag_states, fn {key, current} ->
          case Map.get(flag_params, key) do
            nil -> {key, current}
            value -> {key, value == "true"}
          end
        end)

      assign(socket,
        flag_states: states,
        customized?: socket.assigns.customized? or states != socket.assigns.flag_states
      )
    end
  end

  defp reset_add_form(socket) do
    assign(socket, add_open: false, add_staged: nil)
  end

  defp valid_participant_kind(kind) when kind in ~w(person team department), do: kind
  defp valid_participant_kind(_), do: "person"

  # {:ai_translation, ...} events folded into the form by `use ...AITranslate.Embed`.

  defp merge_attrs(attrs, socket) do
    in_flight = WebHelpers.in_flight_record(socket, :form, :project)

    attrs
    # The start picker posts its parts (`TimeInput`).
    |> TimeInput.normalize(["scheduled_start_date"])
    |> WebHelpers.normalize_datetime_local_attrs(["scheduled_start_date"])
    |> WebHelpers.merge_translations_attrs(in_flight, Project.translatable_fields())
  end

  defp do_generate_default_statuses(socket) do
    case Statuses.create_default_status_entity(actor_uuid: Activity.actor_uuid(socket)) do
      {:ok, entity} ->
        Activity.log("projects.status_entity_provisioned",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: socket.assigns.project.uuid,
          metadata: %{"entity_name" => entity.name, "scope" => "shared"}
        )

        cs =
          Projects.change_project(socket.assigns.project, %{"status_entity_uuid" => entity.uuid})

        {:noreply,
         socket
         |> assign(status_entities: status_entity_options())
         |> assign_form(cs)
         |> assign_status_preview()
         |> put_flash(:info, gettext("Default statuses entity created."))}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, gettext("Could not create the default statuses entity."))}
    end
  end

  defp fresh_project(%Project{uuid: uuid} = project) when is_binary(uuid),
    do: Projects.get_project(uuid) || project

  defp fresh_project(project), do: project

  defp save_time_fx(socket) do
    case socket.assigns[:project] do
      %Project{uuid: uuid} when is_binary(uuid) -> Features.gates(socket.assigns.project.uuid)
      _ -> Features.default_gates()
    end
  end

  # How the project ends and what an agent may do — both live in the
  # settings JSONB beside the status-mode key, so the fold starts from
  # whatever the earlier folds built (never from an empty map: a posted
  # settings map replaces every key the project holds).
  defp apply_project_type(attrs, params, project, can_manage?)

  # Without `manage_modules` the controls are not on the page, and a
  # crafted post must not reach the settings either.
  defp apply_project_type(attrs, _params, _project, false), do: attrs

  defp apply_project_type(attrs, params, project, true) do
    base = Map.get(attrs, "settings") || (project && project.settings) || %{}

    settings =
      base
      |> put_completion(Map.get(params, "completion"))
      |> put_agent_policy(Map.get(params, "agents"))
      |> put_outline(Map.get(params, "outline"))
      |> put_header(Map.get(params, "header"))

    if settings == base and not Map.has_key?(attrs, "settings"),
      do: attrs,
      else: Map.put(attrs, "settings", settings)
  end

  defp put_completion(settings, mode) when mode in ["auto", "manual"],
    do: Map.put(settings, "completion", mode)

  defp put_completion(settings, _), do: settings

  # A new project is its creator's to shape: "Ongoing" under its name is
  # written whoever creates it. "Has an end" is the default, so it writes
  # nothing — a template's own choice still comes through its settings.
  defp apply_new_completion(attrs, %{"completion" => "manual"}, :new) do
    settings = Map.get(attrs, "settings") || %{}
    Map.put(attrs, "settings", Map.put(settings, "completion", "manual"))
  end

  defp apply_new_completion(attrs, _params, _live_action), do: attrs

  # "Has an end | Ongoing" (the panel, 2026-10-31): what the control shows —
  # the project's own setting, then what the form last posted.
  defp assign_completion_choice(socket) do
    assign(socket, completion_choice: Project.completion(socket.assigns[:project]))
  end

  defp assign_completion_choice(socket, posted) when posted in ["auto", "manual"],
    do: assign(socket, completion_choice: posted)

  defp assign_completion_choice(socket, _posted), do: socket

  # The pane a popup opens on (the header's "∞ Ongoing" badge asks for the
  # first one, where the control is); anything else is the first.
  defp session_pane(%{"pane" => pane}) when pane in @panes, do: pane
  defp session_pane(_session), do: "project"

  # How the task list looks (`Web.OutlineList`): the style, whether the last
  # subtask ticked ticks its parent, and which features stay off the rows.
  defp put_outline(settings, %{} = posted) do
    current = Map.get(settings, "outline") || %{}

    style =
      if posted["style"] in OutlineList.styles(),
        do: posted["style"],
        else: current["style"] || "auto"

    row =
      case posted["row"] do
        %{} = row ->
          Map.new(outline_row_features(), fn {key, _label} -> {key, row[key] != "false"} end)

        _ ->
          current["row"] || %{}
      end

    lines =
      case posted["lines"] do
        %{} = l -> %{"delete" => l["delete"] != "false", "handles" => l["handles"] == "true"}
        _ -> current["lines"] || %{}
      end

    outline =
      current
      |> Map.put("lines", lines)
      |> Map.put("style", style)
      |> Map.put("complete_parent", posted["complete_parent"] != "false")
      |> Map.put("row", row)

    Map.put(settings, "outline", outline)
  end

  defp put_outline(settings, _), do: settings

  # What the header settings say as typed, so a validate of another field
  # does not redraw them from the saved project (panel review, grok).
  defp assign_posted_header(socket, %{} = posted) do
    settings = (socket.assigns[:project] && socket.assigns.project.settings) || %{}
    assign(socket, posted_header: Project.header(%{settings: put_header(settings, posted)}))
  end

  defp assign_posted_header(socket, _), do: socket

  # The header's settings (`Project.header/1`): only known keys and values.
  defp put_header(settings, %{} = posted) do
    current = Project.header(%{settings: settings})
    choices = Project.header_choices()

    header =
      Map.new(current, fn {key, value} ->
        case {Map.get(choices, key), Map.get(posted, key)} do
          {nil, nil} ->
            {key, value}

          {nil, posted_value} ->
            {key, posted_value == "true"}

          {_allowed, nil} ->
            {key, value}

          {allowed, posted_value} ->
            {key, if(posted_value in allowed, do: posted_value, else: value)}
        end
      end)

    Map.put(settings, "header", header)
  end

  defp put_header(settings, _), do: settings

  # The features whose value a task row can show, for "show on the row".
  @doc false
  def outline_row_features do
    [
      {"assignees", gettext("Who it is assigned to")},
      {"priorities", gettext("Priority")},
      {"labels", gettext("Labels")},
      {"estimates", gettext("Estimate and dates")},
      {"progress", gettext("Progress")},
      {"ledger", gettext("Hours and AI usage")},
      {"dependencies", gettext("Dependencies")},
      {"discussion", gettext("Discussion and agent notes")}
    ]
  end

  defp put_agent_policy(settings, %{} = posted) do
    policy =
      Map.new(Project.agent_policy_defaults(), fn {key, default} ->
        {key, policy_param(key, Map.get(posted, key), default)}
      end)

    Map.put(settings, "agents", policy)
  end

  defp put_agent_policy(settings, _), do: settings

  defp policy_param("delete_tasks", v, default),
    do: if(v in Project.delete_choices(), do: v, else: default)

  defp policy_param(_key, "true", _default), do: true
  defp policy_param(_key, "false", _default), do: false
  defp policy_param(_key, _v, default), do: default

  # The status translation-mode fold also writes into settings — it rides
  # the same statuses gate as the source field (panel R3-5).
  defp maybe_apply_status_mode(attrs, params, project, fx) do
    if fx.statuses, do: apply_status_mode_to_attrs(attrs, params, project), else: attrs
  end

  # Server-side mate of the render gates: with `statuses` off a crafted
  # submit can't pick a status source; with `assignees` off it can't smuggle
  # project-assignee fields past the hidden picker.
  defp strip_gated_project_attrs(attrs, fx) do
    attrs
    |> then(fn a -> if fx.statuses, do: a, else: Map.drop(a, ~w(status_entity_uuid)) end)
    |> then(fn a ->
      if fx.assignees,
        do: a,
        else:
          Map.drop(
            a,
            ~w(assignees assigned_team_uuid assigned_department_uuid assigned_person_uuid)
          )
    end)
    |> then(fn a -> if fx.scheduling, do: a, else: Map.drop(a, ~w(counts_weekends)) end)
  end

  # Applies the creation-page capability choices after a successful
  # create (both the scratch AND template paths — the old preset apply
  # silently skipped templates). Layering: the template's carried
  # settings/extensions are already on the project; these are the FORM's
  # effective states (archetype seed + explicit user overrides), so the
  # user's visible truth wins. Each unit is isolated best-effort (one
  # failing extension must not skip the rest or the invites — a panel
  # find); nothing here can undo the successful create.
  defp apply_creation_capabilities(socket, project) do
    actor_uuid = Activity.actor_uuid(socket)

    # MINIMAL-DIFF flag write: only flags differing from their catalog
    # default get pinned. Writing the whole rendered map froze catalog/
    # site-default drift for untouched flags (a panel find) — the old
    # "standard preset writes nothing" inheritance behavior is preserved.
    # Task flags, plus the flags owned by extensions the user is turning ON
    # (a disabled extension's flags are inert anyway — Features.on?/2 needs
    # the owning extension enabled — so pinning them would be noise).
    enabled_ext_flags =
      socket.assigns.ext_flag_defs
      |> Enum.filter(fn {ext_key, _flags} ->
        Map.get(socket.assigns.ext_states, ext_key, false)
      end)
      |> Enum.flat_map(fn {_ext_key, flags} -> flags end)

    flags_to_pin = flags_to_pin(socket.assigns, socket.assigns.flag_defs ++ enabled_ext_flags)

    best_effort("set_flags", fn ->
      if flags_to_pin != %{} do
        Features.set_flags(project, flags_to_pin, actor_uuid: actor_uuid)
      end
    end)

    # Same minimal-diff rule as the flags: only floors the user actually
    # moved off the default get stored, so a project that took the defaults
    # keeps inheriting them if the site's matrix ever changes.
    # Only floors for capabilities the project is actually getting: turning
    # Discussions off after restricting comments would otherwise store a
    # floor for something that isn't there.
    authz_to_store =
      visible_authz_actions(socket.assigns)
      |> Enum.filter(fn action ->
        Map.get(socket.assigns.authz_choices, action.settings_key, action.default) !=
          action.default
      end)
      |> Map.new(fn action ->
        {action.settings_key, Map.get(socket.assigns.authz_choices, action.settings_key)}
      end)

    best_effort("set_authz", fn ->
      if authz_to_store != %{} do
        Authz.set_overrides(project, authz_to_store, actor_uuid: actor_uuid)
      end
    end)

    # Same minimal-diff rule: "private" is the default, so only an explicit
    # opening is written.
    best_effort("set_visibility", fn ->
      if socket.assigns.visibility == "everyone" do
        Projects.set_visibility(project, "everyone", actor_uuid: actor_uuid)
      end
    end)

    # Reconcile extensions to the rendered checklist: enable checked
    # (with any inline config — BLANK values dropped so an untouched
    # empty field never clobbers a template-carried config), disable
    # unchecked-but-on (default_enabled or template-carried).
    Enum.each(socket.assigns.ext_types, fn ext ->
      best_effort("ext #{ext.key}", fn ->
        desired = Map.get(socket.assigns.ext_states, ext.key, false)

        config =
          socket.assigns.ext_configs
          |> Map.get(ext.key, %{})
          |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

        cond do
          desired ->
            Extensions.enable(project.uuid, ext.key, config: config, actor_uuid: actor_uuid)

          Extensions.enabled?(project.uuid, ext.key) ->
            Extensions.disable(project.uuid, ext.key, actor_uuid: actor_uuid)

          true ->
            :ok
        end
      end)
    end)

    # Apply the queued participants: people become membership rows, groups
    # become access grants. The creator's owner seat already exists.
    Enum.each(socket.assigns.participants, fn entry ->
      best_effort("participant #{entry.kind}:#{entry.label}", fn ->
        case entry.kind do
          "person" ->
            Members.add_member(project, entry.uuid, role: entry.role, actor_uuid: actor_uuid)

          kind when kind in ["team", "department"] ->
            Grants.grant(project, kind, entry.uuid, entry.role, actor_uuid: actor_uuid)

          _ ->
            :ok
        end
      end)
    end)

    :ok
  end

  # Which flags the create writes explicitly: those the user moved off the
  # catalog default — and, when creating from a template, those the
  # TEMPLATE pinned that the user moved back to the default. The clone
  # carries the template's pins as its base layer, so a minimal diff
  # against the catalog alone left such a pin standing against the form
  # (codex, 2026-09-05); the form is the user's visible truth.
  # A box differing from what the project would get unpinned — the site's
  # default for a `site_default` flag, else the catalog's — is pinned: one
  # left as shown follows the site, one changed from it is the project's.
  defp flags_to_pin(assigns, flag_defs) do
    carried =
      case assigns.template_preview do
        %{features: %{} = features} -> features
        _ -> %{}
      end

    site = Features.site_default_values()

    flag_defs
    |> Enum.filter(fn flag ->
      default = Map.get(site, flag.key, flag.default)
      state = Map.get(assigns.flag_states, flag.key, default)
      state != default or (Map.has_key?(carried, flag.key) and carried[flag.key] != state)
    end)
    |> Map.new(fn flag -> {flag.key, Map.get(assigns.flag_states, flag.key)} end)
  end

  defp best_effort(label, fun) do
    case fun.() do
      {:error, reason} ->
        Logger.warning("[Projects] creation apply (#{label}) failed: #{inspect(reason)}")
        :ok

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning("[Projects] creation apply (#{label}) raised: #{Exception.message(e)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("[Projects] creation apply (#{label}) #{kind}: #{inspect(reason)}")
      :ok
  end

  defp save(socket, :new, attrs, nil) do
    case Projects.create_project(attrs, actor_uuid: Activity.actor_uuid(socket)) do
      {:ok, project} ->
        apply_creation_capabilities(socket, project)
        sync_mentions(socket, project)

        Activity.log("projects.project_created",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: project.uuid,
          metadata: %{"name" => project.name}
        )

        {:noreply,
         socket
         |> put_flash(:info, gettext("Project created."))
         |> WebHelpers.navigate_after_save(Paths.project(project.uuid),
           kind: :project,
           record: project,
           action: :create,
           # Emit-mode chain: close the form modal, open the project
           # show on top (mirrors navigate-mode's `push_navigate(to:
           # Paths.project(uuid))`).
           next: {PhoenixKitProjects.Web.ProjectShowLive, %{"id" => project.uuid}}
         )}

      {:error, cs} ->
        Activity.log_failed("projects.project_created",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          metadata: %{"name" => Map.get(attrs, "name") || Ecto.Changeset.get_field(cs, :name)}
        )

        {:noreply, on_save_error(socket, cs)}
    end
  end

  defp save(socket, :new, attrs, template_uuid) do
    case Projects.create_project_from_template(template_uuid, attrs,
           actor_uuid: Activity.actor_uuid(socket)
         ) do
      {:ok, project} ->
        apply_creation_capabilities(socket, project)

        Activity.log("projects.project_created_from_template",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: project.uuid,
          metadata: %{"name" => project.name, "template_uuid" => template_uuid}
        )

        {:noreply,
         socket
         |> put_flash(
           :info,
           gettext("Project created from template with all tasks and dependencies.")
         )
         |> WebHelpers.navigate_after_save(Paths.project(project.uuid),
           kind: :project,
           record: project,
           action: :create,
           next: {PhoenixKitProjects.Web.ProjectShowLive, %{"id" => project.uuid}}
         )}

      {:error, :template_not_found} ->
        Activity.log_failed("projects.project_created_from_template",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          metadata: %{"template_uuid" => template_uuid, "reason" => "template_not_found"}
        )

        {:noreply, put_flash(socket, :error, Errors.message(:template_not_found))}

      # Changeset errors that originate from the cloned project itself get
      # re-assigned to the form so the user sees inline validation.
      {:error, %Ecto.Changeset{data: %Project{}} = cs} ->
        Activity.log_failed("projects.project_created_from_template",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          metadata: %{
            "template_uuid" => template_uuid,
            "name" => Map.get(attrs, "name") || Ecto.Changeset.get_field(cs, :name)
          }
        )

        {:noreply, on_save_error(socket, cs)}

      # Changesets from deeper in the transaction (assignment / dependency
      # cloning) don't map cleanly onto the project form — surface a
      # generic error message instead.
      {:error, %Ecto.Changeset{}} ->
        Activity.log_failed("projects.project_created_from_template",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          metadata: %{"template_uuid" => template_uuid, "reason" => "cascade_changeset"}
        )

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Could not copy the template. Please check the source and try again.")
         )}

      # Any other shape (e.g. `{:error, reason}` from a transaction that
      # caught an unexpected exception) — fail closed with a flash
      # instead of a pattern-match crash.
      {:error, other} ->
        Activity.log_failed("projects.project_created_from_template",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          metadata: %{"template_uuid" => template_uuid, "reason" => inspect(other)}
        )

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Something went wrong while creating the project. Please try again.")
         )}
    end
  end

  defp save(socket, :edit, attrs, _template_uuid) do
    # A started project's status source is frozen (cemented at start): the
    # picker is locked in the form and this strips any forced change. With the
    # source unchanged, the re-cement branch inside
    # `update_project_with_statuses/2` never fires for a started project;
    # unstarted projects (source still editable) cement at start as usual.
    #
    # Locked against the project as stored NOW — one started (its statuses
    # cemented) since this form opened is frozen too — while the update
    # still diffs against the held record, which keeps others' edits.
    attrs = Statuses.lock_status_source(attrs, fresh_project(socket.assigns.project))

    case Statuses.update_project_with_statuses(socket.assigns.project, attrs) do
      {:ok, project} ->
        sync_mentions(socket, project)

        # What changed, from what to what (the history shows it).
        changes = PhoenixKitProjects.Changes.project(socket.assigns.project, project)

        Activity.log("projects.project_updated",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: project.uuid,
          metadata:
            if(changes == [],
              do: %{"name" => project.name},
              else: %{"name" => project.name, "changes" => changes}
            )
        )

        {:noreply,
         socket
         |> put_flash(:info, gettext("Project updated."))
         |> WebHelpers.navigate_after_save(back_path(socket, Paths.project(project.uuid)),
           kind: :project,
           record: project,
           action: :update
         )}

      {:error, cs} ->
        Activity.log_failed("projects.project_updated",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: socket.assigns.project.uuid,
          metadata: %{"name" => socket.assigns.project.name}
        )

        {:noreply, on_save_error(socket, cs)}
    end
  end

  # Handles the form-error path uniformly: re-assigns the changeset, and
  # if the error sits on a primary translatable field while the user is
  # on a secondary tab, flips `:current_lang` back to primary so the
  # error becomes visible (without this, the user gets no visible
  # feedback on save failure — e.g. a unique-name conflict on a HE
  # tab session would silently no-op the form). Also flashes the first
  # error message so even users on the primary tab get a top-level
  # signal.
  defp on_save_error(socket, %Ecto.Changeset{} = cs) do
    socket
    |> assign_form(cs)
    |> WebHelpers.maybe_switch_to_primary_on_error(cs, [:name, :description])
    |> put_flash(:error, first_error_message(cs))
  end

  # The field named by its label and the message translated
  # (`WebHelpers.changeset_error_text/3`) — never a raw `%{count}`.
  defp first_error_message(cs),
    do: WebHelpers.changeset_error_text(cs, gettext("Could not save the project."))

  # ── Creation-page render helpers ─────────────────────────────────

  # Archetype names/descriptions, extension names, flag and group labels
  # are catalog DATA (plain strings) — runtime-translated.
  defp translate_catalog_string(s), do: WebHelpers.translate_catalog(s)

  defp ext_name(ext_types, key) do
    Enum.find_value(ext_types, key, fn ext ->
      if ext.key == key, do: WebHelpers.translate_catalog(ext.name)
    end)
  end

  defp ext_config_value(configs, ext_key, field_key) do
    configs |> Map.get(ext_key, %{}) |> Map.get(field_key, "")
  end

  # The receipt line for ONE archetype: what Create would produce if that
  # card were the selection (simulated via the shared seed math). One
  # variant renders per card, CSS-revealed by the checked radio — so the
  # receipt answers a card click INSTANTLY; server re-renders refine all
  # variants when the template/customize state changes.
  defp creation_summary(assigns, archetype_key) do
    archetype = Archetypes.get(archetype_key)
    {flag_states, ext_states} = compute_seed_states(assigns, archetype_key)
    current? = archetype_key == assigns.archetype_key

    kind =
      case {archetype, current? and assigns.customized?} do
        {nil, _} -> gettext("Custom")
        {a, true} -> translate_catalog_string(a.name) <> " · " <> gettext("customized")
        {a, false} -> translate_catalog_string(a.name)
      end

    tasks? = Map.get(ext_states, "tasks", true)

    ons =
      assigns.ext_types
      |> Enum.filter(&(&1.key != "tasks" and ext_states[&1.key]))
      |> Enum.map_join(", ", &translate_catalog_string(&1.name))

    [
      kind,
      if(not tasks?, do: gettext("No tasks")),
      if(ons != "", do: gettext("With: %{list}", list: ons)),
      if(tasks?, do: statuses_summary(assigns, flag_states)),
      if(tasks?, do: template_summary(assigns.template_preview))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp statuses_summary(assigns, flag_states) do
    cond do
      flag_states["statuses"] == false -> nil
      assigns.form[:status_entity_uuid].value in [nil, ""] -> gettext("Statuses: site default")
      true -> gettext("Statuses: custom set")
    end
  end

  defp template_summary(%{task_count: n}),
    do: ngettext("Template: 1 task", "Template: %{count} tasks", n)

  defp template_summary(_preview), do: nil

  # ── Collapsed-section summaries ─────────────────────────────────────
  #
  # Every drawer header carries its CURRENT ANSWER, not a count of the
  # controls inside (the panel was unanimous: "13 options" describes the
  # form, "Starts immediately · Site default statuses" describes the
  # project). They recompute on the phx-change the form already fires, so
  # no extra round trip is introduced.

  # The Start-from drawer disappears when the site has promoted everything
  # inside it to top-level cards.
  defp setup_section_shown?(assigns) do
    ("template" not in assigns.top_blocks and assigns.templates != []) or
      ("start" not in assigns.top_blocks and assigns.flag_states["lifecycle"] != false) or
      ("statuses" not in assigns.top_blocks and assigns.flag_states["statuses"] != false) or
      assigns.flag_states["scheduling"] != false
  end

  defp setup_summary(assigns) do
    join_summary([
      setup_template_summary(assigns),
      setup_start_summary(assigns),
      setup_statuses_summary(assigns)
    ])
  end

  defp setup_template_summary(assigns) do
    cond do
      "template" in assigns.top_blocks -> nil
      match?(%{task_count: _}, assigns.template_preview) -> gettext("From a template")
      # Nothing to pick (Max, 2026-11-25: "it states no template but I
      # don't see a way to set a template there"): say nothing.
      assigns.templates == [] -> nil
      true -> gettext("No template")
    end
  end

  defp setup_start_summary(assigns) do
    cond do
      "start" in assigns.top_blocks -> nil
      assigns.flag_states["lifecycle"] == false -> nil
      assigns.form[:start_mode].value in ["scheduled", :scheduled] -> gettext("Scheduled start")
      true -> gettext("Starts immediately")
    end
  end

  defp setup_statuses_summary(assigns) do
    cond do
      "statuses" in assigns.top_blocks or assigns.flag_states["statuses"] == false -> nil
      assigns.form[:status_entity_uuid].value in [nil, ""] -> gettext("Site default statuses")
      true -> gettext("Custom statuses")
    end
  end

  defp people_summary(assigns) do
    invites =
      case length(assigns.participants) do
        0 -> gettext("Just you")
        n -> ngettext("You + %{count} added", "You + %{count} added", n, count: n)
      end

    # Only mention permissions when they differ from the site defaults —
    # a summary that always says the same thing is noise.
    tightened =
      Enum.count(assigns.authz_actions, fn action ->
        Map.get(assigns.authz_choices, action.settings_key, action.default) != action.default
      end)

    permissions =
      if tightened > 0,
        do:
          ngettext("%{count} permission changed", "%{count} permissions changed", tightened,
            count: tightened
          )

    join_summary([invites, permissions])
  end

  defp features_summary(%{ext_states: %{"tasks" => false}}), do: gettext("Off — no task list")

  defp features_summary(assigns) do
    changed =
      Enum.count(assigns.flag_defs, fn flag ->
        Map.get(assigns.flag_states, flag.key, flag.default) != flag.default
      end)

    on = Enum.count(assigns.flag_defs, &Map.get(assigns.flag_states, &1.key, &1.default))

    base = ngettext("%{count} feature on", "%{count} features on", on, count: on)

    if changed > 0, do: base <> " · " <> gettext("customized"), else: base
  end

  defp extensions_summary(assigns) do
    on =
      Enum.filter(
        assigns.ext_types,
        &(&1.key != "tasks" and Map.get(assigns.ext_states, &1.key, false))
      )

    case on do
      [] ->
        gettext("None")

      exts when length(exts) <= 2 ->
        Enum.map_join(exts, ", ", &translate_catalog_string(&1.name))

      [a, b | rest] ->
        "#{translate_catalog_string(a.name)}, #{translate_catalog_string(b.name)} +#{length(rest)}"
    end
  end

  defp join_summary(parts) do
    parts |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end

  # The Customize drawers take the shape of core's own collapsibles
  # (`collapse collapse-arrow bg-base-200`, Settings → Media and friends): a
  # panel one shade apart from the page. Core's accordion draws
  # `bg-base-100` with a `border-base-200` line, which on a dark theme is a
  # hair off the page's own colour — Max, 2026-10-05: "it's kind of hard to
  # tell where the drawer is". A literal string, so Tailwind's scanner sees
  # the class.
  @drawer_class "bg-base-200"

  defp drawer_class, do: @drawer_class

  # LITERAL class strings per archetype key — Tailwind's scanner needs
  # them verbatim in source (an interpolated variant never compiles).
  defp receipt_reveal_class("quick_todo"),
    do: "hidden group-has-[[data-arch=quick-todo]:checked]/kind:block"

  defp receipt_reveal_class("standard"),
    do: "hidden group-has-[[data-arch=standard]:checked]/kind:block"

  defp receipt_reveal_class("public_intake"),
    do: "hidden group-has-[[data-arch=public-intake]:checked]/kind:block"

  defp receipt_reveal_class("space"),
    do: "hidden group-has-[[data-arch=space]:checked]/kind:block"

  defp receipt_reveal_class(_), do: "hidden"

  # Indexes the description's mentions and delivers its pings, on the
  # durable save. Never allowed to cost the save: a missing backlink is a
  # smaller loss than a rolled-back project.
  # A `#` in the project's own description offers the project's records
  # and its sub-projects' — nothing on a new project, which has none yet.
  defp mention_context(%{uuid: uuid}) when is_binary(uuid), do: JSON.encode!(%{project: uuid})
  defp mention_context(_), do: nil

  defp sync_mentions(socket, project) do
    case Mentions.sync("project", project.uuid, project.description,
           field: "description",
           actor_uuid: Activity.actor_uuid(socket)
         ) do
      {:ok, new} ->
        Mentions.notify(new,
          source_type: "project",
          source_uuid: project.uuid,
          preview: project.description
        )

      _ ->
        :ok
    end
  end

  # The floors panel is shared with the members page — see
  # Web.Components.AccessPanel. Which rows are RELEVANT depends on this
  # form's live flag/extension state, so the filtering stays here.
  defp visible_authz_actions(assigns) do
    AccessPanel.visible_actions(assigns.authz_actions, assigns.flag_states, assigns.ext_states)
  end

  # ── Creation-page blocks (promotable via Settings → Projects) ──────

  attr(:templates, :list, required: true)
  attr(:selected_template, :any, required: true)
  attr(:template_preview, :any, required: true)
  attr(:ext_types, :list, required: true)

  defp template_block(assigns) do
    ~H"""
    <.select
      name="template_uuid"
      label={gettext("From template")}
      value={@selected_template}
      options={Enum.map(@templates, &{&1.name, &1.uuid})}
      prompt={gettext("Start from scratch")}
    />

    <%!-- What the template brings (server-rendered preview). --%>
    <div :if={@template_preview} class="rounded-lg border border-base-200 bg-base-200/40 p-3 text-xs">
      <p class="font-semibold">
        {ngettext(
          "1 task from this template",
          "%{count} tasks from this template",
          @template_preview.task_count
        )}
      </p>
      <p :if={@template_preview.sample_titles != []} class="mt-1 opacity-70">
        {Enum.join(@template_preview.sample_titles, " · ")}<span :if={@template_preview.task_count > 5}> …</span>
      </p>
      <p :if={@template_preview.extensions != []} class="mt-1 opacity-70">
        {gettext("Brings extensions:")} {Enum.map_join(@template_preview.extensions, ", ", &ext_name(@ext_types, &1))}
      </p>
      <p class="mt-1 opacity-50">
        {gettext("Template capabilities carry over; your choices below win.")}
      </p>
    </div>
    """
  end

  attr(:form, :any, required: true)
  attr(:lifecycle, :boolean, default: true)
  attr(:zone, :string, default: nil)
  # This mount's part of the ids (`dom_suffix/1`): two project forms on one
  # page (stacked frames) must not share the zone note's hooked id.
  attr(:dom_suffix, :string, default: "")

  # Renders nothing when the project has no start and no finish: asking a
  # shared checklist when it begins is the question that has no answer.
  # The `:if` lives HERE rather than at the two call sites so they can't
  # drift apart.
  defp start_block(assigns) do
    ~H"""
    <%!-- The date field reveals via CSS the instant "Scheduled" is
         picked (group-has on the option) — no round trip. --%>
    <div :if={@lifecycle} class="group/start flex flex-col gap-3">
      <.select
        field={@form[:start_mode]}
        label={gettext("Start")}
        options={[
          {gettext("Immediately (set up tasks first)"), "immediate"},
          {gettext("Scheduled date"), "scheduled"}
        ]}
      />
      <%!-- The server shows it too once the choice is in the form: the CSS
           variant alone left the field hidden whenever that one rule was
           missing from the stylesheet (Max, 2026-11-25: no field to type
           the date the save then required). --%>
      <div class={[
        !scheduled?(@form) && "hidden",
        "group-has-[option[value=scheduled]:checked]/start:block"
      ]}>
        <.datetime_input
          id={"project-scheduled-start#{@dom_suffix}"}
          field={@form[:scheduled_start_date]}
          value={local_input_value(@form[:scheduled_start_date].value)}
          label={gettext("Start date and time")}
        />
        <.zone_note id={"project-zone#{@dom_suffix}"} zone={@zone} class="mt-1" />
      </div>
    </div>
    """
  end

  defp scheduled?(form), do: form[:start_mode].value in ["scheduled", :scheduled]

  attr(:statuses_available, :boolean, required: true)
  attr(:form, :any, required: true)
  attr(:status_entities, :list, required: true)
  attr(:status_preview, :list, required: true)
  attr(:status_translation_mode, :string, required: true)

  defp statuses_block(assigns) do
    ~H"""
    <.workflow_status_fields
      statuses_available={@statuses_available}
      field={@form[:status_entity_uuid]}
      status_entities={@status_entities}
      status_preview={@status_preview}
      status_translation_mode={@status_translation_mode}
      locked={false}
    />
    <p class="text-xs opacity-50">
      {gettext("Statuses lock in when the project starts.")}
    </p>
    """
  end

  attr(:participants, :list, required: true)

  defp people_block(assigns) do
    ~H"""
    <div class="flex flex-col gap-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <p class="text-xs opacity-70">
          <span class="badge badge-ghost badge-sm">{gettext("You — Owner")}</span>
        </p>
        <button
          type="button"
          phx-click="open_add_participant"
          class="btn btn-primary btn-sm gap-1"
        >
          <.icon name="hero-user-plus" class="w-4 h-4" /> {gettext("Add to project")}
        </button>
      </div>

      <%!-- Queued entries. People become membership rows and groups become
           access grants when the project is created; both carry their own
           role, and there is no limit on either — the old UI offered one
           email row plus a single "Responsible" picker, which read like you
           could only ever add one of anything. --%>
      <div :if={@participants != []} class="divide-y divide-base-200 rounded-lg border border-base-200">
        <div
          :for={entry <- @participants}
          class="flex flex-wrap items-center gap-2 px-3 py-2"
        >
          <.icon name={participant_icon(entry.kind)} class="w-4 h-4 opacity-60 shrink-0" />
          <span class="grow min-w-0 truncate text-sm">{entry.label}</span>
          <span class="text-xs opacity-50">{participant_kind_label(entry.kind)}</span>
          <span class="badge badge-ghost badge-sm">{participant_role_label(entry.role)}</span>
          <button
            type="button"
            phx-click="remove_participant"
            phx-value-uuid={entry.uuid}
            class="btn btn-ghost btn-xs btn-circle"
            aria-label={gettext("Remove")}
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </div>

      <p :if={@participants == []} class="text-xs opacity-50">
        {gettext("Nobody else yet — the project starts private to you and site admins.")}
      </p>
    </div>
    """
  end

  defp participant_icon("person"), do: "hero-user"
  defp participant_icon("team"), do: "hero-user-group"
  defp participant_icon("department"), do: "hero-building-office"
  defp participant_icon(_), do: "hero-identification"

  defp participant_kind_label("person"), do: gettext("Person")
  defp participant_kind_label("team"), do: gettext("Team")
  defp participant_kind_label("department"), do: gettext("Department")
  defp participant_kind_label(_), do: gettext("Site role")

  defp participant_role_label("manager"), do: gettext("Manager")
  defp participant_role_label("member"), do: gettext("Member")
  defp participant_role_label("viewer"), do: gettext("Viewer")
  defp participant_role_label(role), do: role

  attr(:open, :boolean, required: true)
  attr(:role, :string, required: true)
  attr(:staged, :any, required: true)

  # The add dialog. Kept in the DOM so the trigger opens it instantly, and
  # the kind switch is a radio + CSS reveal for the same reason — only the
  # submit needs the server.
  defp add_participant_dialog(assigns) do
    ~H"""
    <.modal
      keep_in_dom
      id="add-participant-dialog"
      show={@open}
      on_close="close_add_participant"
      max_width="md"
    >
      <:title>
        <.icon name="hero-user-plus" class="w-5 h-5" /> {gettext("Add to project")}
      </:title>

      <div class="flex flex-col gap-3">
        <%!-- ONE box for people, teams and departments. Rows carry their own
             kind, so there is nothing to pick first and no way to pair a
             kind with another kind's id. `search_on_focus` means a click
             offers a list before any typing — the workspace picker rule. --%>
        <div>
          <span class="mb-1 block text-xs font-semibold uppercase opacity-50">
            {gettext("Who")}
          </span>
          <.search_picker
            id="participant-search"
            dropdown_id="participant-dropdown"
            search_event="participant_search"
            results_event="participant_results"
            pick_event="participant_pick"
            staged_event="participant_staged"
            placeholder={gettext("Search people, teams, departments…")}
            class="input input-sm w-full"
            searching_label={gettext("Searching…")}
            more_label={gettext("Load more")}
            no_matches_label={gettext("No matches")}
            search_on_focus
          />
        </div>

        <div :if={@staged} class="flex items-center gap-2 rounded-lg border border-base-200 p-2">
          <.icon name={participant_icon(@staged.kind)} class="w-4 h-4 opacity-60 shrink-0" />
          <span class="grow min-w-0 truncate text-sm font-medium">{@staged.label}</span>
          <span class="text-xs opacity-50">{participant_kind_label(@staged.kind)}</span>
          <button
            type="button"
            phx-click="clear_staged_participant"
            class="btn btn-ghost btn-xs btn-circle"
            aria-label={gettext("Clear")}
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>

        <form id="add-participant-form" phx-submit="add_participant" class="flex flex-col gap-3">
          <div>
            <.select
              name="role"
              value={@role}
              label={gettext("Role on this project")}
              class="select-sm"
              options={[
                {gettext("Viewer — can look, not change"), "viewer"},
                {gettext("Member — normal access"), "member"},
                {gettext("Manager — can also restrict what others do"), "manager"}
              ]}
            />
            <p :if={@staged && @staged.kind != "person"} class="mt-1 text-xs opacity-50">
              {gettext("Everyone in it gets this role, including people who join later.")}
            </p>
          </div>

          <.form_actions
            class="gap-2"
            cancel_click="close_add_participant"
            submit_label={gettext("Add")}
            submitting_label={gettext("Adding…")}
            submit_class="btn btn-primary btn-sm"
            submit_disabled={is_nil(@staged)}
          />
        </form>
      </div>
    </.modal>
    """
  end

  attr(:choice, :string, required: true)
  attr(:project, :map, required: true)
  attr(:editing?, :boolean, default: false)

  # How the project ends, as an explicit choice instead of a select on the
  # Schedule tab nobody found (Max, 2026-10-31: "I just couldn't find a way
  # to make a project into ongoing"). Posts `completion` like the select it
  # replaces (`apply_project_type/4`).
  defp completion_control(assigns) do
    ~H"""
    <div id="project-completion" class="flex flex-col gap-1.5">
      <div class="join" role="radiogroup" aria-label={gettext("How it ends")}>
        <label
          :for={{value, label} <- [{"auto", gettext("Has an end")}, {"manual", gettext("Ongoing")}]}
          class={[
            "btn btn-sm join-item",
            if(@choice == value, do: "btn-primary", else: "btn-outline border-base-300 font-normal")
          ]}
        >
          <input
            type="radio"
            name="completion"
            value={value}
            checked={@choice == value}
            class="sr-only"
            id={"project-completion-#{value}"}
          />
          {label}
        </label>
      </div>
      <p class="text-xs text-base-content/60">
        <%= if @choice == "manual" do %>
          {gettext("It never finishes on its own: with every task done it is all caught up, and it ends only when someone ends it.")}
        <% else %>
          {gettext("It finishes when its last task is done.")}
        <% end %>
      </p>
      <%!-- Ongoing work has no end to reach, so nothing on its page
           ends it; the one way is here, beside the setting that makes
           it ongoing (Max, 2026-10-13: "we could just hide the way to
           end it in the settings"). --%>
      <div
        :if={@editing? and @choice == "manual" and Project.ongoing?(@project)}
        id="project-end"
        class="flex flex-wrap items-center gap-2 text-sm"
      >
        <%= if @project.completed_at do %>
          <span class="opacity-70">
            {gettext("Ended %{when}", when: L10n.format_date(@project.completed_at))}
          </span>
          <button type="button" phx-click="resume_project" class="btn btn-ghost btn-xs">
            {gettext("Reopen it")}
          </button>
        <% else %>
          <span class="opacity-60">{gettext("Finished with it for good?")}</span>
          <%!-- A real button (the boss, 2026-11-02: red text did not read as
               one). --%>
          <button
            type="button"
            class="btn btn-outline btn-error btn-sm"
            {ConfirmAction.ask("end_project",
              title: gettext("End this project?"),
              message: gettext("The project is marked completed and leaves the active lists. Its tasks stay as they are, and it can be reopened here."),
              confirm: gettext("End project")
            )}
          >
            {gettext("End this project")}
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  # The multilang name+description card — the house pattern shared by
  # BOTH actions (Max: every create form offers all languages from the
  # start). One definition so the two branches can never drift.
  attr(:form, :any, required: true)
  attr(:multilang_enabled, :boolean, required: true)
  attr(:language_tabs, :list, required: true)
  attr(:current_lang, :string, required: true)
  attr(:primary_language, :string, required: true)
  attr(:ai_in_flight, :list, required: true)
  attr(:ai_translate, :any, required: true)
  attr(:key_field, :any, default: nil)
  attr(:scope, :any, default: nil)
  attr(:project, :any, default: nil)
  attr(:uploads, :any, default: nil)
  attr(:completion, :map, default: nil, doc: "`completion_control/1`'s attrs; nil hides it")

  defp translatable_card(assigns) do
    ~H"""
    <div class="flex flex-col gap-3">
          <%!-- The task popup's language block (`FormParts.words_block/1`):
               the tabs with AI translate, over the two translatable fields. --%>
          <.words_block
            id="project-words"
            multilang_enabled={@multilang_enabled}
            language_tabs={@language_tabs}
            current_lang={@current_lang}
            ai_translate={@ai_translate}
          >

            <.translatable_field
              field_name="name"
              form_prefix="project"
              changeset={@form.source}
              schema_field={:name}
              multilang_enabled={@multilang_enabled}
              current_lang={@current_lang}
              primary_language={@primary_language}
              lang_data={WebHelpers.lang_data(@form, @current_lang)}
              secondary_name={"project[translations][#{@current_lang}][name]"}
              lang_data_key="name"
              label=""
              placeholder={gettext("Project name")}
              aria-label={gettext("Project name")}
              disabled={@current_lang in @ai_in_flight}
            />

            <%!-- Pictures are intercepted (`uploads`): pasted or added with
                 the button, kept in the project's folder and placed by file
                 (`DescriptionImages`); never a `data:` address in the text. --%>
            <.description_editor
                id={DescriptionEditor.editor_id("project-description", @current_lang)}
                name={DescriptionEditor.field_name("project", @current_lang, @primary_language, @multilang_enabled)}
                value={description_value(@form, @current_lang, @primary_language, @multilang_enabled)}
                content={
                  PhoenixKitProjects.InlineImages.resolve(
                    description_value(@form, @current_lang, @primary_language, @multilang_enabled),
                    assigns[:scope],
                    keep_missing: true,
                    holder: assigns[:project]
                  )
                }
                placeholder={gettext("Description…")}
                mention_context={mention_context(assigns[:project])}
                readonly={@current_lang in @ai_in_flight}
                uploads
                image_button={!!assigns[:uploads]}
              />
              <DescriptionImages.file_input :if={assigns[:uploads]} uploads={assigns[:uploads]} />
          </.words_block>

          <%!-- "Has an end | Ongoing", right under the name (the panel,
               2026-10-31): not translated, so outside the language block. --%>
          <.completion_control :if={assigns[:completion]} {@completion} />

          <%!-- The project's short name (`ACME`): its tasks are ACME-1,
               ACME-2, … in links, search and on the API. Not translated,
               so it sits under the language tabs' fields. --%>
          <div :if={@key_field}>
            <.input
              field={@form[:key]}
              type="text"
              label={gettext("Key")}
              placeholder={@key_field.suggestion}
              maxlength="10"
              autocomplete="off"
              phx-debounce="300"
              class="font-mono uppercase w-40"
            />
            <p class="text-xs text-base-content/60 mt-1.5">
              <%= if @form.source.data.uuid do %>
                {gettext("The short name of this project: its tasks are %{example}, and the key works in links and on the API. You can change it — the old key keeps working.",
                  example: "#{@form[:key].value || @key_field.suggestion}-1"
                )}
                <span :if={@key_field.former != []}>
                  {gettext("Also answers to: %{keys}.", keys: Enum.join(@key_field.former, ", "))}
                </span>
              <% else %>
                {gettext("The short name of this project: its tasks will be %{example}, … Leave it empty to get %{suggestion}.",
                  example: "#{@key_field.suggestion}-1",
                  suggestion: @key_field.suggestion
                )}
              <% end %>
            </p>
          </div>
    </div>
    """
  end

  @impl true
  def render(%{refused?: true} = assigns), do: WebHelpers.refused_frame(assigns)

  def render(assigns) do
    assigns = prepare_render(assigns)

    ~H"""
    <div class={@wrapper_class}>
      <%!-- The task popup's header: the way back, and the name as typed. --%>
      <.form_header
        id="project-form-header"
        title={project_title(assigns)}
        show_title={@embed_mode != :navigate}
        untitled={@live_action != :edit && gettext("New project")}
        mode={if @live_action == :edit, do: gettext("Editing"), else: gettext("New project")}
        close_event={@embed_mode not in [:navigate, :emit] && "cancel"}
        close_confirm={@dirty? && gettext("Discard your changes?")}
      >
        <%!-- In the popup no "Projects" line above the title (the boss): the
             popup closes on its own; the page keeps its way back. --%>
        <:context>
          <.link
            :if={@embed_mode == :navigate}
            navigate={Paths.projects()}
            class="btn btn-ghost btn-sm btn-square shrink-0"
            title={gettext("Projects")}
            aria-label={gettext("Projects")}
          >
            <.icon name="hero-arrow-left" class="w-4 h-4" />
          </.link>
          <%!-- The task popup's shape (the walk-through, 2026-10-31): the
               record's short name beside the mode, its state beside the
               title. --%>
          <.ref_chip :if={@live_action == :edit and not @project.is_template} ref={@project.key} />
        </:context>
      </.form_header>

      <%!-- Header, tabs, ONE scroll area, the Save row (the boss,
           2026-11-02: the Settings tab lost its tabs). The scroll area holds
           the form and, on Settings, the modules panel, which writes on its
           own and so cannot sit inside the form (nested forms): the tabs
           and the Save row are outside both, the Save button submits the
           form by its id. --%>
      <.form_tabs id="project-form-tabs" prefix="project" panes={@panes} active={@pane} errors={@pane_errors} />

      <div data-pkp-scroll class="flex flex-col gap-3">
      <%!-- `data-pkp-version`: the project as this form has it. After a
           dropped connection `PkpKeepStack` puts what was typed back only
           while the project is still that version; otherwise the note
           offers it, as the task form does. --%>
      <.form
        for={@form}
        id={form_dom_id(assigns)}
        phx-change="validate"
        phx-submit="save"
        phx-debounce="300"
        class="flex flex-col gap-3"
        data-pkp-version={record_version(@project)}
      >
        <div
          id={"project-kept-note#{dom_suffix(assigns)}"}
          phx-update="ignore"
          data-pkp-kept-note
          hidden
          role="status"
          class="alert alert-warning text-sm py-2"
        >
          <span>
            {gettext("This project changed while you were offline. What you typed was not put back.")}
          </span>
          <button type="button" class="btn btn-sm" data-pkp-apply-kept>
            {gettext("Put my edits back")}
          </button>
        </div>

        <%!-- ══ :new — the 2026-08-06 redesign: basics, starting-point
             cards, capability customize, statuses, invites. ══ --%>
        <%= if @live_action == :new do %>
          <.form_pane prefix="project" pane="project" active={@pane}>
          <%!-- The house pattern: the SAME multilang tabs card every other
               create form uses — all languages fillable from the start. --%>
          <.translatable_card
          key_field={assigns[:key_field]}
            completion={%{choice: @completion_choice, project: @project, editing?: false}}
            form={@form}
            multilang_enabled={@multilang_enabled}
            language_tabs={@language_tabs}
            current_lang={@current_lang}
            primary_language={@primary_language}
            ai_in_flight={@ai_in_flight}
            ai_translate={FormGlue.ai_translate_config(assigns)}
            scope={assigns[:phoenix_kit_current_scope]}
          />

          <%!-- Starting point: outcome cards bundling preset + extension
               seeds (the panel's strongest consensus). The radio is real
               and visible — works without JS. --%>
          <.form_section
            title={gettext("Choose a starting point")}
            body_class="group/kind gap-3"
          >
            <:subtitle>
              {gettext("Pick the closest fit — you can change everything below.")}
            </:subtitle>
              <div class="grid grid-cols-1 gap-2 sm:grid-cols-2">
                <%!-- The quorum card face: icon + intent name, radio far
                     right, description, two plain-language outcome lines
                     (the internal-vocabulary chips are gone). Selection
                     highlight is PURE CSS (has-[:checked]) — instant; the
                     server round-trip only reseeds Customize. --%>
                <label
                  :for={a <- @archetypes}
                  class={[
                    "flex cursor-pointer flex-col gap-1 rounded-lg border p-3 transition-colors",
                    "border-base-300 hover:border-base-content/30",
                    "has-[:checked]:border-primary has-[:checked]:bg-primary/5",
                    "has-[:checked]:ring-1 has-[:checked]:ring-primary"
                  ]}
                >
                  <span class="flex items-center justify-between gap-2">
                    <span class="flex min-w-0 items-center gap-2">
                      <.icon name={a.icon} class="w-5 h-5 opacity-70" />
                      <span class="truncate text-sm font-semibold">
                        {translate_catalog_string(a.name)}
                      </span>
                    </span>
                    <input
                      type="radio"
                      name="archetype"
                      value={a.key}
                      checked={@archetype_key == a.key}
                      data-arch={String.replace(a.key, "_", "-")}
                      class="radio radio-primary radio-xs shrink-0"
                    />
                  </span>
                  <span class="text-xs opacity-60">{translate_catalog_string(a.description)}</span>
                  <span class="mt-1 flex flex-col gap-0.5">
                    <span :for={outcome <- a.outcomes} class="flex items-center gap-1 text-xs opacity-50">
                      <.icon name="hero-check" class="w-3 h-3 shrink-0" />
                      {translate_catalog_string(outcome)}
                    </span>
                  </span>
                </label>
              </div>

              <%!-- The receipt: one PRE-RENDERED line per card, revealed by
                   the checked radio (pure CSS — instant on click; the
                   server refines all variants on template/customize
                   changes). --%>
              <div aria-live="polite" class="flex flex-wrap items-baseline justify-between gap-2 border-t border-base-200 pt-2 text-xs">
                <div class="opacity-70">
                  <p :for={a <- @archetypes} class={receipt_reveal_class(a.key)}>
                    <span class="opacity-60">{gettext("Current setup:")}</span> {creation_summary(assigns, a.key)}
                  </p>
                </div>
                <button
                  type="button"
                  phx-click="set_form_pane"
                  phx-value-pane="settings"
                  class="link link-hover shrink-0 opacity-60"
                >
                  {gettext("Customize capabilities ↓")}
                </button>
              </div>
          </.form_section>

          <%!-- Site-PROMOTED blocks (Settings → Projects → New project
               page): each renders as its own top-level card; everything
               not promoted lives in the Setup options accordion below. --%>
          <div :if={"template" in @top_blocks and @templates != []} id="create-top-template" class="card bg-base-100 shadow">
            <div class="card-body flex flex-col gap-3">
              <.template_block
                templates={@templates}
                selected_template={@selected_template}
                template_preview={@template_preview}
                ext_types={@ext_types}
              />
            </div>
          </div>

          <div :if={"start" in @top_blocks} id="create-top-start" class="card bg-base-100 shadow">
            <div class="card-body flex flex-col gap-3">
              <.start_block
                form={@form}
                lifecycle={@flag_states["lifecycle"] != false}
                zone={assigns[:viewer_zone]}
                dom_suffix={dom_suffix(assigns)}
              />

            </div>
          </div>

          <div
            :if={"statuses" in @top_blocks and @flag_states["statuses"] != false}
            id="create-top-statuses"
            class="card bg-base-100 shadow"
          >
            <div class="card-body flex flex-col gap-2">
              <.statuses_block
                statuses_available={@statuses_available}
                form={@form}
                status_entities={@status_entities}
                status_preview={@status_preview}
                status_translation_mode={@status_translation_mode}
              />
            </div>
          </div>

          <.form_section
            :if={"people" in @top_blocks}
            id="create-top-people"
            title={gettext("People")}
            body_class="gap-3"
          >
            <:actions :if={@participants != []}>
              <span class="badge badge-ghost badge-sm">{length(@participants)}</span>
            </:actions>
            <.people_block participants={@participants} />
          </.form_section>
          </.form_pane>

          <%!-- The four sections below replace three grab-bags ("Customize
               capabilities" / "People" / "Setup options"). The 2026-08-07
               four-AI panel was unanimous on the diagnosis: those labels
               describe the FORM, not the decisions, and 26 unrelated
               toggles in one drawer is the findability failure. Each
               section is now one question, and each header carries its
               CURRENT ANSWER so nobody opens a drawer to check a default.
               Sections the site promoted to top-level cards drop out
               entirely (and out of their own summaries). --%>

          <%!-- 1. What it starts from — template, timing, statuses. --%>
          <.form_pane prefix="project" pane="schedule" active={@pane}>
          <%!-- The tab holds only this section: open from the start (Max,
               2026-11-25: one closed drawer to click before anything). --%>
          <.accordion :if={setup_section_shown?(assigns)} id="create-start" open={true} cue={true} class={drawer_class()}>
            <:title>
              {gettext("Start from")}
              <span class="ml-2 text-xs font-normal opacity-50">{setup_summary(assigns)}</span>
            </:title>
            <:content>
              <div class="flex flex-col gap-4">
                <div :if={"template" not in @top_blocks and @templates != []} class="flex flex-col gap-3">
                  <.template_block
                    templates={@templates}
                    selected_template={@selected_template}
                    template_preview={@template_preview}
                    ext_types={@ext_types}
                  />
                </div>

                <div :if={"start" not in @top_blocks}>
                  <.start_block
                form={@form}
                lifecycle={@flag_states["lifecycle"] != false}
                zone={assigns[:viewer_zone]}
                dom_suffix={dom_suffix(assigns)}
              />
                </div>

                <div
                  :if={"statuses" not in @top_blocks and @flag_states["statuses"] != false}
                  class="flex flex-col gap-2 border-t border-base-200 pt-3"
                >
                  <.statuses_block
                    statuses_available={@statuses_available}
                    form={@form}
                    status_entities={@status_entities}
                    status_preview={@status_preview}
                    status_translation_mode={@status_translation_mode}
                  />
                </div>

                <.checkbox
                  :if={@flag_states["scheduling"] != false}
                  field={@form[:counts_weekends]}
                  label={gettext("Count weekends")}
                  class="checkbox-primary checkbox-sm"
                />
              </div>
            </:content>
          </.accordion>
          </.form_pane>

          <.form_pane prefix="project" pane="settings" active={@pane}>
          <%!-- 2. Who's on it and what they may do. Permissions live here
               rather than in their own drawer: "who is on this project" and
               "what can they do" is one question, and the roles picked
               above are exactly what the floors below apply to. --%>
          <.accordion :if={"people" not in @top_blocks} id="create-people" cue={true} class={drawer_class()}>
            <:title>
              {gettext("People & permissions")}
              <span class="ml-2 text-xs font-normal opacity-50">{people_summary(assigns)}</span>
            </:title>
            <:content>
              <div class="flex flex-col gap-4">
                <.people_block participants={@participants} />

                <div :if={@authz_actions != []} class="border-t border-base-200 pt-3">
                  <h3 class="mb-2 text-xs font-semibold uppercase opacity-50">
                    {gettext("Who can do what")}
                  </h3>
                  <AccessPanel.access_panel
                    authz_choices={@authz_choices}
                    authz_actions={visible_authz_actions(assigns)}
                    visibility={@visibility}
                    public_link?={@ext_states["portal"] == true}
                  />
                </div>
              </div>
            </:content>
          </.accordion>

          <%!-- 3. The task-tracker's own shape. Grouped by what the flag
               DOES — one flat wall of 13 was the panel's example of the
               problem. Prerequisites stay inline on the flag they gate. --%>
          <.accordion
            :if={@flag_defs != [] or Enum.any?(@ext_types, &(&1.key == "tasks"))}
            id="create-features"
            cue={true}
            class={drawer_class()}
          >
            <:title>
              {gettext("Task features")}
              <span class="ml-2 text-xs font-normal opacity-50">{features_summary(assigns)}</span>
            </:title>
            <:content>
              <div class="flex flex-col gap-4">
                <%!-- The task list itself, first: off makes this a project
                     with no Tasks tab — only the extension tabs it picks
                     (the boss's "each thing stands alone", 2026-09-05).
                     The flags below are what the list does, so they hide
                     with it. --%>
                <%!-- Each toggle right before its label (the boss, 2026-11-02). --%>
                <label id="ext-row-tasks" class="flex items-start gap-3 py-0.5">
                  <input type="hidden" name="ext[tasks]" value="false" />
                  <input
                    type="checkbox"
                    name="ext[tasks]"
                    value="true"
                    checked={tasks_on?(assigns)}
                    class="toggle toggle-primary toggle-sm shrink-0 mt-0.5"
                  />
                  <span class="text-sm">
                    <span class="flex items-center gap-2 font-medium">
                      <.icon name="hero-clipboard-document-list" class="w-4 h-4 opacity-60" />
                      {gettext("Tasks")}
                    </span>
                    <span class="block text-xs opacity-50">
                      {gettext("A task list with its board, timeline and calendar. Off: a project made only of the tabs you pick below.")}
                    </span>
                  </span>
                </label>
                <div
                  :for={{group_key, group_label, flags} <- grouped_flag_defs(@flag_defs)}
                  :if={tasks_on?(assigns)}
                  id={"create-flags-#{group_key}"}
                >
                  <h3 class="mb-1 text-xs font-semibold uppercase opacity-50">{translate_catalog_string(group_label)}</h3>
                  <div class="flex flex-col gap-1">
                    <label
                      :for={flag <- flags}
                      id={"flag-row-#{flag.key}"}
                      class="flex items-start gap-3 py-0.5"
                    >
                      <input type="hidden" name={"flag[#{flag.key}]"} value="false" />
                      <input
                        type="checkbox"
                        name={"flag[#{flag.key}]"}
                        value="true"
                        checked={@flag_states[flag.key]}
                        class="toggle toggle-primary toggle-sm shrink-0"
                      />
                      <span class="text-sm">
                        {translate_catalog_string(flag.label)}
                        <span :if={flag.requires != []} class="block text-xs opacity-40">
                          {gettext("Needs: %{list}",
                            list:
                              flag.requires
                              |> Features.flag_labels()
                              |> Enum.map_join(", ", &translate_catalog_string/1)
                          )}
                        </span>
                      </span>
                    </label>
                  </div>
                </div>
              </div>
            </:content>
          </.accordion>

          <%!-- 4. Add-ons, grouped by the job they do rather than by which
               package shipped them (the panel's unanimous criterion — the
               list grows every time the site installs a module, and nobody
               hunting for "publish documents" thinks in package names).
               Inline config stays inert until its toggle is on: pure CSS
               reveal, and the server ignores unchecked rows at save. --%>
          <.accordion :if={@ext_types != []} id="create-extensions" cue={true} class={drawer_class()}>
            <:title>
              {gettext("Extensions")}
              <span class="ml-2 text-xs font-normal opacity-50">{extensions_summary(assigns)}</span>
            </:title>
            <:content>
              <div class="flex flex-col gap-4">
                <div :for={{group_key, group_label, exts} <- creation_ext_groups(@ext_types)} id={"create-exts-#{group_key}"}>
                  <h3 class="mb-1 text-xs font-semibold uppercase opacity-50">{translate_catalog_string(group_label)}</h3>
                  <div class="flex flex-col gap-2">
                    <div
                      :for={ext <- exts}
                      id={"ext-row-#{ext.key}"}
                      class="group/extbox rounded-lg border border-base-200 p-2"
                    >
                      <label class="flex items-start gap-3">
                        <input type="hidden" name={"ext[#{ext.key}]"} value="false" />
                        <%!-- data-ext-toggle, not a bare :checked, is what the
                             reveals below key on: `group-has-[:checked]` matches
                             ANY checked descendant, and the capability toggles
                             inside the reveal are themselves checked by default
                             — so the block triggered its own reveal while the
                             extension was off. --%>
                        <input
                          type="checkbox"
                          name={"ext[#{ext.key}]"}
                          value="true"
                          checked={@ext_states[ext.key]}
                          data-ext-toggle
                          class="toggle toggle-primary toggle-sm shrink-0 mt-0.5"
                        />
                        <span class="min-w-0">
                          <span class="flex items-center gap-2 text-sm font-medium">
                            <.icon name={ext.icon} class="w-4 h-4 opacity-60" /> {translate_catalog_string(ext.name)}
                          </span>
                          <span :if={ext.description} class="block text-xs opacity-50">{translate_catalog_string(ext.description)}</span>
                        </span>
                      </label>
                      <%!-- The extension's OWN capability flags, revealed
                           by the same CSS group-has as its config (instant,
                           no round trip) and inert until it is switched on.
                           This is where the portal's public capabilities
                           live: turning the portal on publishes a link, and
                           these decide what that link exposes. --%>
                      <div
                        :if={Map.get(@ext_flag_defs, ext.key, []) != []}
                        class="mt-2 hidden flex-col gap-1 border-t border-base-200 pt-2 group-has-[[data-ext-toggle]:checked]/extbox:flex"
                      >
                        <label
                          :for={flag <- Map.get(@ext_flag_defs, ext.key, [])}
                          class="flex items-center gap-3 py-0.5"
                        >
                          <input type="hidden" name={"flag[#{flag.key}]"} value="false" />
                          <input
                            type="checkbox"
                            name={"flag[#{flag.key}]"}
                            value="true"
                            checked={@flag_states[flag.key]}
                            class="toggle toggle-primary toggle-sm shrink-0"
                          />
                          <span class="text-sm">{translate_catalog_string(flag.label)}</span>
                        </label>
                      </div>

                      <div
                        :if={ext.config_schema != []}
                        class="mt-2 hidden flex-wrap gap-2 border-t border-base-200 pt-2 group-has-[[data-ext-toggle]:checked]/extbox:flex"
                      >
                        <div :for={field <- ext.config_schema} class="w-full max-w-xs">
                          <.select
                            :if={field.type == :select}
                            name={"ext_config[#{ext.key}][#{field.key}]"}
                            value={ext_config_value(@ext_configs, ext.key, field.key)}
                            label={field[:label] || field.key}
                            class="select-sm"
                            prompt={gettext("—")}
                            options={
                              for opt <-
                                    ConfigOptions.resolve(
                                      field,
                                      ext_config_value(@ext_configs, ext.key, field.key)
                                    ),
                                  do: {opt.label, opt.value}
                            }
                          />
                          <.input
                            :if={field.type != :select}
                            type="text"
                            name={"ext_config[#{ext.key}][#{field.key}]"}
                            value={ext_config_value(@ext_configs, ext.key, field.key)}
                            label={field[:label] || field.key}
                            class="input-sm"
                            phx-debounce="300"
                          />
                        </div>
                      </div>
                    </div>
                  </div>
                </div>
                <p class="text-xs opacity-40">
                  {gettext("Everything here can be changed later in Modules & features.")}
                </p>
              </div>
            </:content>
          </.accordion>
          </.form_pane>

          <.form_actions
            class="gap-2"
            submit_label={gettext("Create")}
            submitting_label={gettext("Creating…")}
            submit_class="btn btn-primary btn-sm"
          >
            <:cancel>
            <button
              type="button"
              {ConfirmAction.close("cancel", @dirty?)}
              class="btn btn-ghost btn-sm"
            >
              {gettext("Close")}
            </button>
          </:cancel>
          </.form_actions>
        <% end %>

        <%!-- ══ :edit — the task popup's shape (the boss, 2026-10-30): the
             header above, tabs Project · Schedule · Settings. Every pane
             stays in the form, only hidden, so Save posts all of them. ══ --%>
        <%= if @live_action == :edit do %>
          <.form_pane prefix="project" pane="project" active={@pane}>
            <.translatable_card
              key_field={assigns[:key_field]}
              completion={
                @can_manage_modules &&
                  %{choice: @completion_choice, project: @project, editing?: true}
              }
              form={@form}
              multilang_enabled={@multilang_enabled}
              language_tabs={@language_tabs}
              current_lang={@current_lang}
              primary_language={@primary_language}
              ai_in_flight={@ai_in_flight}
              ai_translate={FormGlue.ai_translate_config(assigns)}
              scope={assigns[:phoenix_kit_current_scope]}
              uploads={@uploads}
            />

            <%!-- Whose it is (V30: any number of people, teams and
                 departments, as a task's): the task popup's picker. --%>
            <.assignee_field
              :if={@fx.assignees}
              id="project-assignee"
              name="project[assignees][]"
              label={gettext("Assignees")}
              selected={@assignee_selected}
              can_assign={@can_assign?}
              project_uuid={@assignee_project_uuid}
              source={@assignee_source}
              viewer_uuid={@assignee_viewer_uuid}
            />

            <%!-- The project's files (item 47), as the task popup's More
                 tab shows a task's: the input belongs to a form of its
                 own, drawn after this one. --%>
            <fieldset
              :if={@show_files?}
              id="project-files"
              class="rounded-box border border-base-300 p-3 flex flex-col gap-2"
              phx-drop-target={@can_files? && @uploads.project_files.ref}
            >
              <legend class="px-1 text-sm font-semibold">{gettext("Files")}</legend>
              <.task_files
                id="project-file-list"
                files={@project_files}
                urls={@project_file_urls}
                remove_event={if @can_files?, do: "remove_project_file"}
                remove_title={gettext("Remove this file from the project?")}
                empty_text={if not @can_files?, do: gettext("No files yet.")}
              />
              <label
                :if={@can_files?}
                class="flex flex-col items-center justify-center gap-1 rounded-box border border-dashed border-base-300 px-3 py-4 text-sm text-base-content/60 cursor-pointer hover:bg-base-200/50"
              >
                <.icon name="hero-arrow-up-tray" class="w-5 h-5" />
                <span>{gettext("Drop files here or choose them")}</span>
                <.live_file_input upload={@uploads.project_files} form="project-files-form" class="sr-only" />
              </label>
              <div :for={entry <- (@can_files? && @uploads.project_files.entries) || []} class="flex items-center gap-2 text-xs">
                <span class="truncate flex-1">{entry.client_name}</span>
                <progress class="progress progress-primary w-24" value={entry.progress} max="100"></progress>
                <button
                  type="button"
                  phx-click="cancel_project_upload"
                  phx-value-ref={entry.ref}
                  class="btn btn-ghost btn-xs btn-circle"
                  aria-label={gettext("Cancel")}
                >
                  <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
                </button>
                <span :for={err <- upload_errors(@uploads.project_files, entry)} class="text-error">
                  {project_upload_error(err)}
                </span>
              </div>
            </fieldset>
          </.form_pane>

          <.form_pane prefix="project" pane="schedule" active={@pane}>
              <%!-- An existing project's own lifecycle flag (`@fx`);
                   `@flag_states` is the creation page's and is empty here. --%>
              <.start_block
                form={@form}
                zone={assigns[:viewer_zone]}
                dom_suffix={dom_suffix(assigns)}
                lifecycle={
                  if @live_action == :edit,
                    do: @fx[:lifecycle] != false,
                    else: @flag_states["lifecycle"] != false
                }
              />

              <%!-- Schedule math config — gated on `scheduling` (start mode /
                   date below stay: they're lifecycle, not schedule math). --%>
              <.checkbox
                :if={@fx.scheduling}
                field={@form[:counts_weekends]}
                label={gettext("Count weekends")}
                class="checkbox-primary checkbox-sm"
              />

              <%!-- A sub-project is also a row of its parent's list: what it
                   waits on there (the boss, 2026-11-02 — the sub-project's
                   popup is this one, with everything a project has). --%>
              <.subproject_waits_on :if={@sp_link} link={@sp_link} deps={@sp_link_deps} available={@sp_link_available} />
          </.form_pane>

          <.form_pane prefix="project" pane="settings" active={@pane}>
              <%!-- A cover picture: optional, shown nowhere yet (the boss,
                   2026-10-31); saved as soon as it is chosen. --%>
              <fieldset id="project-cover-settings" class="flex flex-col gap-2 rounded-box border border-base-300 p-3">
                <legend class="px-1 text-sm font-medium">{gettext("Cover image")}</legend>
                <div class="flex items-center gap-3">
                  <img
                    :if={@cover_url}
                    src={@cover_url}
                    alt=""
                    class="h-16 w-28 rounded-box border border-base-300 object-cover"
                  />
                  <label for={@uploads.project_cover.ref} class="btn btn-sm btn-ghost border-base-300 gap-1 font-normal">
                    <.icon name="hero-photo" class="w-4 h-4" />
                    {if @cover_url, do: gettext("Change"), else: gettext("Choose an image")}
                  </label>
                  <.live_file_input upload={@uploads.project_cover} class="hidden" />
                  <button :if={@cover_url} type="button" phx-click="remove_cover" class="btn btn-sm btn-ghost text-error font-normal">
                    {gettext("Remove")}
                  </button>
                </div>
              </fieldset>

              <%!-- On Settings, not the first tab (the boss, 2026-10-31: the first
                   tab holds only what you need to set a project up). A link out (V26): where this project belongs elsewhere — the
                   order a host app made it for, a client folder. It shows as
                   a button in the project's header on every tab. A path on
                   this site ("/admin/…") stays right when the database moves
                   between servers; hence a text field, not type="url". --%>
              <fieldset id="project-link-settings" class="flex flex-col gap-2 rounded-box border border-base-300 p-3">
                <legend class="px-1 text-sm font-medium">{gettext("Link")}</legend>
                <.input
                  field={@form[:external_url]}
                  type="text"
                  inputmode="url"
                  label={gettext("Address")}
                  placeholder="https://…"
                />
                <.input
                  field={@form[:external_label]}
                  type="text"
                  label={gettext("Button text")}
                  placeholder={gettext("Open link")}
                />
                <%!-- When the button shows, its icon, how it opens (the boss,
                     2026-11-02): inside a host page it points where the
                     reader already is, so "Auto" hides it there. --%>
                <% header = assigns[:posted_header] || Project.header(@project) %>
                <div class="grid gap-2 sm:grid-cols-3">
                  <label class="flex flex-col gap-1 text-sm">
                    <span class="font-semibold">{gettext("Show the button")}</span>
                    <select name="header[link_show]" class="select select-sm w-full">
                      <option :for={{v, l} <- [{"auto", gettext("On its own page only")}, {"always", gettext("Always")}, {"never", gettext("Never")}]} value={v} selected={header["link_show"] == v}>{l}</option>
                    </select>
                  </label>
                  <label class="flex flex-col gap-1 text-sm">
                    <span class="font-semibold">{gettext("Icon")}</span>
                    <select name="header[link_icon]" class="select select-sm w-full">
                      <option :for={{v, l} <- [{"external", gettext("↗ Opens elsewhere")}, {"back", gettext("↖ Back")}, {"left", gettext("← Arrow")}, {"none", gettext("None")}]} value={v} selected={header["link_icon"] == v}>{l}</option>
                    </select>
                  </label>
                  <label class="flex flex-col gap-1 text-sm">
                    <span class="font-semibold">{gettext("Opens")}</span>
                    <select name="header[link_target]" class="select select-sm w-full">
                      <option :for={{v, l} <- [{"new_tab", gettext("In a new tab")}, {"here", gettext("Here, without a reload")}]} value={v} selected={header["link_target"] == v}>{l}</option>
                    </select>
                  </label>
                </div>
              </fieldset>

              <%!-- What the header shows beside the name: off unless switched
                   on (the boss, 2026-11-02). --%>
              <fieldset id="project-header-settings" class="flex flex-col gap-2 rounded-box border border-base-300 p-3">
                <legend class="px-1 text-sm font-medium">{gettext("Header")}</legend>
                <label :for={{key, label} <- [{"ongoing", gettext("“Ongoing” beside the name")}, {"since", gettext("Since when it runs")}, {"open_tasks", gettext("How many tasks are open")}]} class="flex items-center gap-2 text-sm cursor-pointer">
                  <input type="hidden" name={"header[#{key}]"} value="false" />
                  <input type="checkbox" class="toggle toggle-sm" name={"header[#{key}]"} value="true" checked={header[key] == true} />
                  <span>{label}</span>
                </label>
              </fieldset>

              <%!-- How the task list looks (`Web.OutlineList`): typed like a
                   text, or rows that carry what the features add — and which
                   of those stay in the task's form (Max, 2026-10-14: "the more
                   settings, the better… the main important stuff clearly
                   visible", the rest folded away). --%>
              <% outline = Map.get(@project.settings || %{}, "outline") || %{} %>
              <fieldset :if={@can_manage_modules and not @project.is_template} id="project-outline-settings" class="flex flex-col gap-2 rounded-box border border-base-300 p-3">
                <legend class="px-1 text-sm font-medium">{gettext("The task list")}</legend>
                <.select
                  name="outline[style]"
                  label={gettext("How it looks")}
                  value={outline["style"] || "auto"}
                  options={[
                    {gettext("Automatic — a text list until a feature needs more room"), "auto"},
                    {gettext("Always a text list — type, paste, Enter for the next"), "text"},
                    {gettext("Always task cards"), "cards"}
                  ]}
                />
                <label class="flex items-center gap-2 cursor-pointer text-sm">
                  <input type="hidden" name="outline[complete_parent]" value="false" />
                  <input
                    type="checkbox"
                    name="outline[complete_parent]"
                    value="true"
                    checked={outline["complete_parent"] != false}
                    class="checkbox checkbox-primary checkbox-sm"
                  />
                  {gettext("Tick a task when its last subtask is ticked")}
                </label>
                <%!-- The text list's extras (Max, 2026-10-14: "an X to delete
                     the task, or maybe even like drag handles… maybe that
                     should be all in the settings"). --%>
                <% lines = outline["lines"] || %{} %>
                <label class="flex items-center gap-2 cursor-pointer text-sm">
                  <input type="hidden" name="outline[lines][delete]" value="false" />
                  <input
                    type="checkbox"
                    name="outline[lines][delete]"
                    value="true"
                    checked={lines["delete"] != false}
                    class="checkbox checkbox-primary checkbox-sm"
                  />
                  {gettext("In the text list, an × at the end of each line deletes it")}
                </label>
                <label class="flex items-center gap-2 cursor-pointer text-sm">
                  <input type="hidden" name="outline[lines][handles]" value="false" />
                  <input
                    type="checkbox"
                    name="outline[lines][handles]"
                    value="true"
                    checked={lines["handles"] == true}
                    class="checkbox checkbox-primary checkbox-sm"
                  />
                  {gettext("In the text list, drag handles before each line")}
                </label>
                <details class="text-sm">
                  <summary class="cursor-pointer opacity-70">{gettext("What the task cards show")}</summary>
                  <p class="text-xs opacity-60 mt-1 mb-2">
                    {gettext("Unticked, a feature stays in the task's form and off the card.")}
                  </p>
                  <% row = outline["row"] || %{} %>
                  <label :for={{key, label} <- outline_row_features()} class="flex items-center gap-2 cursor-pointer py-0.5">
                    <input type="hidden" name={"outline[row][#{key}]"} value="false" />
                    <input
                      type="checkbox"
                      name={"outline[row][#{key}]"}
                      value="true"
                      checked={row[key] != false}
                      class="checkbox checkbox-sm"
                    />
                    {label}
                  </label>
                </details>
              </fieldset>

              <%!-- What an AI agent on the API may do here. Every row is a
                   project setting (`Project.agent_policy/1`), so the same
                   module serves a locked-down client project and an open
                   sandbox. --%>
              <% policy = Project.agent_policy(@project) %>
              <fieldset :if={@can_manage_modules} class="flex flex-col gap-2 rounded-box border border-base-300 p-3">
                <legend class="px-1 text-sm font-medium">{gettext("What an AI agent may do here")}</legend>
                <label :for={{key, label} <- agent_policy_switches()} class="flex items-center gap-2 cursor-pointer text-sm">
                  <input type="hidden" name={"agents[#{key}]"} value="false" />
                  <input
                    type="checkbox"
                    name={"agents[#{key}]"}
                    value="true"
                    checked={policy[key] == true}
                    class="checkbox checkbox-primary checkbox-sm"
                  />
                  <span>{label}</span>
                </label>
                <div class="w-72">
                  <.select
                    name="agents[delete_tasks]"
                    label={gettext("Delete tasks")}
                    value={policy["delete_tasks"]}
                    class="select-sm"
                    options={[
                      {gettext("Never"), "none"},
                      {gettext("Only the ones it created"), "own"},
                      {gettext("Any task"), "any"}
                    ]}
                  />
                </div>
                <p class="text-xs opacity-60">
                  {gettext("An agent always acts with the role of the person its key acts for; these rows narrow what it may do on top of that.")}
                </p>
              </fieldset>

              <%!-- Workflow-status list selection (entities-backed), via the
                   shared `<.workflow_status_fields>` so projects, templates and
                   sub-projects render an identical section. The source is a
                   pre-start choice — `locked` once the project has started,
                   since its statuses were cemented at `started_at`. --%>
              <%!-- Feature-gated (Step 4): with `statuses` off for this project
                   the whole workflow-status section disappears; the save path
                   strips the field so a crafted submit can't set a source. --%>
              <.workflow_status_fields
                :if={@fx.statuses}
                statuses_available={@statuses_available}
                field={@form[:status_entity_uuid]}
                status_entities={@status_entities}
                status_preview={@status_preview}
                status_translation_mode={@status_translation_mode}
                locked={Statuses.started?(@project)}
              />

          </.form_pane>
        <% end %>

      </.form>

      <%!-- Owns the project's file input drawn inside the form above. --%>
      <form
        :if={@show_files? and @can_files?}
        id="project-files-form"
        phx-change="project_files_validate"
        phx-submit="project_files_validate"
        class="hidden"
      ></form>

      <.confirm_action_modal confirm={assigns[:confirm_action]} />

      <%!-- Modules & Features, embedded — OUTSIDE the project form (and
           after its Save row), where its own forms (labels, extension
           settings, API keys) can post:
           a <form> inside a <form> is invalid HTML and the browser drops
           the inner one, so "Create key" was submitting the project form
           and navigating away with nothing created (Max, 2026-10-05).
           Rendered only when the viewer may actually manage modules. The
           embedded LV enforces that itself, but its refusal is a REDIRECT —
           inside a host page that navigates the whole edit form away, so a
           manager who can rename a project but not change its modules
           would be bounced out of editing it. Identity has to be threaded
           explicitly: an embed mounts off-router, so the hooks that build
           a scope never run and the LV rebuilds it from this uuid. --%>
      <%!-- Shown with the Settings tab: it is the project's modules and
           permissions, though it cannot sit inside the form. --%>
      <div
        :if={@live_action == :edit and @can_manage_modules}
        id="project-modules-card"
        class={["card bg-base-100 shadow", @pane != "settings" && "hidden"]}
      >
        <div class="card-body">
          {live_render(@socket, PhoenixKitProjects.Web.ProjectModulesLive,
            id: "edit-modules-#{@project.uuid}",
            session: PhoenixKitProjects.Web.CSP.nested_session(%{
              "id" => @project.uuid,
              # A nested LiveView is a process of its own and starts on the
              # app's default language: it was Estonian on an English page
              # (the boss, 2026-11-02). It takes this page's.
              "locale" => L10n.current_content_lang(),
              "embedded_in_form" => true,
              "current_user_uuid" => @current_user_uuid,
              "wrapper_class" => "flex flex-col gap-6"
            })
          )}
        </div>
      </div>
      </div>

      <%!-- Close + Save belong to the FIELDS: the modules panel writes as
           it is changed and says so (Max, 2026-10-05: "I doubt the API key
           will be removed if I click cancel"). :edit only — the creation
           form has its own action row. --%>
      <div :if={@live_action == :edit} class="flex items-center justify-end gap-2 shrink-0 pt-1">
        <button type="button" {ConfirmAction.close("cancel", @dirty?)} class="btn btn-ghost btn-sm">
          {gettext("Close")}
        </button>
        <button
          type="submit"
          form={form_dom_id(assigns)}
          class="btn btn-primary btn-sm"
          disabled={@ai_in_flight != []}
          phx-disable-with={gettext("Saving…")}
        >
          {gettext("Save")}
        </button>
      </div>


      <%!-- Outside the project form on purpose: nested <form> elements are
           invalid HTML, so the browser silently drops the inner one — its
           phx-submit never fires and its submit button posts the OUTER
           form, which here would CREATE the project. --%>
      <.add_participant_dialog open={@add_open} role={@add_role} staged={@add_staged} />

      <%!--
        AI translate modal lives OUTSIDE the project form on purpose
        — HTML doesn't permit nested `<form>` elements, so a `<form
        phx-change="select_ai_endpoint">` rendered inside the outer
        project form gets flattened by the browser: select changes
        end up firing the outer form's `validate` event instead.
        Rendering the modal here sidesteps that.
      --%>
      <.ai_translate_modal ai_translate={FormGlue.ai_translate_config(assigns)} />
    </div>
    """
  end

  # The description editor (Leaf): its text into the form, as if the field
  # had posted it; `@` and `#` suggestions as the textarea offered them.
  @impl true
  # The assignee picker's new list (core's `PeoplePicker`): taken only while
  # the viewer may assign now (`AssigneeField.handle_info/3`).
  def handle_info({PhoenixKitWeb.Components.PeoplePicker, _id, {:changed, _}} = msg, socket),
    do: AssigneeField.handle_info(msg, socket, __MODULE__)

  def handle_info({:leaf_changed, _} = msg, socket) do
    case DescriptionEditor.changed(msg) do
      {"project-description", lang, markdown} ->
        {:noreply, put_description(socket, lang, markdown)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:leaf_suggest, _} = msg, socket),
    do:
      {:noreply,
       DescriptionEditor.suggest(
         socket,
         msg,
         DescriptionEditor.decode_context(mention_context(socket.assigns[:project]))
       )}

  # The editor's own image button: opens the description picture upload's
  # file chooser (`DescriptionImages.pick/1`).
  def handle_info(
        {:leaf_insert_request, %{editor_id: "project-description--" <> _, type: :image}},
        socket
      ),
      do: {:noreply, DescriptionImages.pick(socket)}

  def handle_info(
        {:leaf_toolbar_action, %{editor_id: "project-description--" <> _, id: "pkp-image"}},
        socket
      ),
      do: {:noreply, DescriptionImages.pick(socket)}

  # An image pasted into the description: kept in the project's folder and
  # placed at the cursor, as a task's (the boss, 2026-10-31).
  def handle_info(
        {:leaf_paste_image, %{editor_id: "project-description--" <> _ = id} = paste},
        socket
      ),
      do: {:noreply, DescriptionImages.paste(socket, id, paste)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Where a picture for the description goes (`DescriptionImages`): the
  # saved record's folder; nowhere before it is saved.
  defp description_image_target(
         %{assigns: %{live_action: :edit, project: %Project{uuid: uuid} = project}} = socket
       )
       when is_binary(uuid),
       do:
         {project,
          DescriptionEditor.editor_id("project-description", socket.assigns[:current_lang])}

  defp description_image_target(_socket), do: nil

  # ── A sub-project edited here (opened from its row in the parent) ───
  #
  # The boss, 2026-11-02: "Everything that the project has should be in the
  # subproject as well". A sub-project IS a project, so its row's editor
  # opens this form (`AssignmentFormLive` nests it); the one thing it has
  # beyond a project is its place in the parent's list — what that row
  # waits on — shown on the Schedule tab for whoever may edit the parent's
  # tasks.

  defp subproject_link_uuid(params, session) do
    Map.get(session, "subproject_link_uuid") ||
      if(is_map(params), do: params["subproject_link"])
  end

  defp assign_subproject_link(
         %{assigns: %{live_action: :edit, project: %Project{uuid: uuid}}} = socket,
         link_uuid
       )
       when is_binary(link_uuid) and is_binary(uuid) do
    with %Assignment{child_project_uuid: ^uuid} = link <- Projects.get_assignment(link_uuid),
         %Project{} = parent <- Projects.get_project(link.project_uuid) do
      # The way back is the parent's page whatever the rights; the row's
      # "Waits on" only for whoever may edit the parent's tasks.
      socket = assign(socket, return_to_project: parent.uuid)

      if may_edit_link?(socket, parent),
        do: socket |> assign(sp_link: link, sp_parent: parent) |> reload_link_deps(),
        else: assign(socket, sp_link: nil, sp_parent: nil)
    else
      _ -> assign(socket, sp_link: nil, sp_parent: nil, return_to_project: nil)
    end
  end

  defp assign_subproject_link(socket, _),
    do: assign(socket, sp_link: nil, sp_parent: nil, return_to_project: nil)

  # Where Close and a save go: the parent project the sub-project was opened
  # from (codex review), else the project list / the project.
  defp back_path(socket, fallback) do
    case socket.assigns[:return_to_project] do
      uuid when is_binary(uuid) -> Paths.project(uuid)
      _ -> fallback
    end
  end

  # Re-read at every write too: the parent's tasks are the parent's.
  defp may_edit_link?(socket, %Project{} = parent) do
    Authz.can?(socket.assigns[:phoenix_kit_current_scope], parent, :edit_tasks) and
      Features.on?(parent, "dependencies")
  end

  defp reload_link_deps(%{assigns: %{sp_link: %Assignment{} = link, sp_parent: parent}} = socket) do
    assign(socket,
      sp_link_deps: Projects.list_dependencies(link.uuid),
      sp_link_available: Projects.available_dependencies(parent.uuid, link.uuid)
    )
  end

  defp change_link_dep(socket, dep_uuid, how) do
    %{sp_link: link, sp_parent: parent} = socket.assigns

    case link_dep_result(socket, Projects.get_project(parent.uuid), link, dep_uuid, how) do
      :refused ->
        put_flash(socket, :error, gettext("You don't have permission to do that here."))

      {action, {:ok, _}, log} ->
        Activity.log(action, log)
        reload_link_deps(socket)

      {action, _error, log} ->
        Activity.log_failed(action, log)
        put_flash(socket, :error, gettext("Could not change the dependency."))
    end
  end

  defp link_dep_result(socket, %Project{} = parent, link, dep_uuid, how) do
    if may_edit_link?(socket, parent) and link_dep_known?(parent, link, dep_uuid, how) do
      action =
        if how == :add, do: "projects.dependency_added", else: "projects.dependency_removed"

      log = [
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "assignment",
        resource_uuid: link.uuid,
        metadata: %{"depends_on_uuid" => dep_uuid}
      ]

      result =
        if how == :add,
          do: Projects.add_dependency(link.uuid, dep_uuid),
          else: Projects.remove_dependency(link.uuid, dep_uuid)

      {action, result, log}
    else
      :refused
    end
  end

  defp link_dep_result(_socket, _parent, _link, _dep_uuid, _how), do: :refused

  defp link_dep_known?(parent, link, dep_uuid, :add),
    do: Enum.any?(Projects.available_dependencies(parent.uuid, link.uuid), &(&1.uuid == dep_uuid))

  defp link_dep_known?(_parent, link, dep_uuid, :remove),
    do: Enum.any?(Projects.list_dependencies(link.uuid), &(&1.depends_on_uuid == dep_uuid))

  attr(:link, :map, required: true)
  attr(:deps, :list, required: true)
  attr(:available, :list, required: true)

  defp subproject_waits_on(assigns) do
    assigns = assign(assigns, :lang, L10n.current_content_lang())

    ~H"""
    <fieldset id="subproject-waits-on" class="rounded-box border border-base-300 p-3 flex flex-col gap-2">
      <legend class="px-1 text-sm font-semibold">{gettext("Waits on")}</legend>
      <p class="text-xs text-base-content/60">
        {gettext("Items in this project that must finish before this sub-project can start.")}
      </p>
      <ul :if={@deps != []} class="flex flex-col gap-1">
        <li :for={dep <- @deps} class="flex items-center gap-2 text-sm">
          <.assignment_status_badge status={dep.depends_on.status} class="shrink-0" />
          <span class="truncate flex-1">{Assignment.label(dep.depends_on, @lang)}</span>
          <button
            type="button"
            phx-click="remove_link_dep"
            phx-value-uuid={dep.depends_on_uuid}
            phx-disable-with={gettext("Removing…")}
            class="btn btn-ghost btn-xs btn-circle hover:text-error"
            aria-label={gettext("Remove")}
          >
            <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
          </button>
        </li>
      </ul>
      <%!-- Inside the project's form (no nested form): the select sends
           its own event, as the task popup's does. --%>
      <.select
        :if={@available != []}
        name="depends_on_uuid"
        label={gettext("Add dependency")}
        value=""
        options={Enum.map(@available, &{Assignment.label(&1, @lang), &1.uuid})}
        prompt={gettext("Select")}
        phx-change="add_link_dep"
      />
      <p :if={@deps == [] and @available == []} class="text-sm text-base-content/50">
        {gettext("No other items in this project to depend on.")}
      </p>
    </fieldset>
    """
  end

  # ── The cover picture (Settings tab) ────────────────────────────────
  #
  # Optional, shown nowhere yet (the boss, 2026-10-31). Kept in the
  # project's folder and named in `settings["cover_file_uuid"]`, saved as
  # soon as it is chosen or removed — not with the form.

  defp assign_cover(%{assigns: %{project: %Project{} = project}} = socket) do
    url =
      with uuid when is_binary(uuid) <- Project.cover_file_uuid(project),
           %{} = file <- Storage.get_file(uuid) do
        Attachments.download_url(file)
      else
        _ -> nil
      end

    assign(socket, cover_url: url)
  rescue
    _ -> assign(socket, cover_url: nil)
  end

  defp assign_cover(socket), do: assign(socket, cover_url: nil)

  # An upload's progress is no event, so the form's `WriteGate` hook never
  # sees it: the right the form's save needs is asked here.
  defp cover_progress(:project_cover, %{done?: true} = entry, socket) do
    if WriteGate.allowed?(socket),
      do: store_cover(socket, entry),
      else:
        {:noreply,
         socket
         |> cancel_upload(:project_cover, entry.ref)
         |> put_flash(:error, gettext("You don't have permission to do that here."))}
  end

  defp cover_progress(_upload, _entry, socket), do: {:noreply, socket}

  defp store_cover(socket, entry) do
    project = socket.assigns.project

    result =
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        {:ok,
         Attachments.store_description_image(
           project,
           path,
           [
             filename: entry.client_name,
             content_type: entry.client_type,
             size_bytes: entry.client_size
           ],
           Activity.actor_uuid(socket)
         )}
      end)

    case result do
      {:ok, file} -> {:noreply, put_cover(socket, to_string(file.uuid))}
      _ -> {:noreply, put_flash(socket, :error, gettext("Upload failed. Please try again."))}
    end
  end

  # ── The project's files, in the popup (item 47) ─────────────────────
  #
  # The boss, 2026-11-03: "in the project edit pop-up, I'm not seeing an
  # image or file attachment … We should have that." The task popup's More
  # tab, for the project: the files of its Files tab (the project's folder,
  # `Attachments`), thumbnails, a drop zone, ✕ asked first. Shown while the
  # Files extension is on; changed by whoever the Files tab lets change
  # them (`:upload_files`), asked again of the project as stored now on
  # every change. A template has no files.
  @project_file_max_mb 25

  defp assign_project_files(
         %{assigns: %{live_action: :edit, project: %Project{uuid: uuid} = project}} = socket
       )
       when is_binary(uuid) do
    if project.is_template != true and Extensions.enabled?(project, "files") do
      socket
      |> assign(show_files?: true, can_files?: project_files_allowed?(socket))
      |> allow_upload(:project_files,
        accept: :any,
        max_entries: 10,
        max_file_size: @project_file_max_mb * 1_048_576,
        auto_upload: true,
        progress: &project_file_progress/3
      )
      |> load_project_files()
    else
      no_project_files(socket)
    end
  end

  defp assign_project_files(socket), do: no_project_files(socket)

  defp no_project_files(socket),
    do:
      assign(socket,
        show_files?: false,
        can_files?: false,
        project_files: [],
        project_file_urls: %{}
      )

  defp load_project_files(socket) do
    files = Attachments.list_files(socket.assigns.project, Activity.actor_uuid(socket))

    assign(socket,
      project_files: Enum.map(files, &%{file: &1, inline: false}),
      project_file_urls: Attachments.download_urls(files)
    )
  end

  defp project_files_allowed?(%{assigns: %{project: %Project{uuid: uuid}}} = socket)
       when is_binary(uuid) do
    case Projects.get_project(uuid) do
      %Project{} = project ->
        Extensions.enabled?(project, "files") and
          Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, :upload_files)

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp project_files_allowed?(_socket), do: false

  defp project_file_progress(:project_files, %{done?: true} = entry, socket) do
    if project_files_allowed?(socket) do
      result =
        consume_uploaded_entry(socket, entry, fn %{path: path} ->
          {:ok,
           Attachments.store_project_file(
             socket.assigns.project,
             path,
             [
               filename: entry.client_name,
               content_type: entry.client_type,
               size_bytes: entry.client_size
             ],
             Activity.actor_uuid(socket)
           )}
        end)

      case result do
        {:ok, file} ->
          Activity.log("projects.file_added",
            actor_uuid: Activity.actor_uuid(socket),
            resource_type: "project",
            resource_uuid: socket.assigns.project.uuid,
            metadata: %{"count" => 1, "file_uuid" => to_string(file.uuid)}
          )

          {:noreply, load_project_files(socket)}

        _ ->
          {:noreply, put_flash(socket, :error, gettext("Upload failed. Please try again."))}
      end
    else
      {:noreply,
       socket
       |> cancel_upload(:project_files, entry.ref)
       |> put_flash(:error, gettext("You don't have permission to manage files here."))}
    end
  end

  defp project_file_progress(_upload, _entry, socket), do: {:noreply, socket}

  defp project_upload_error(:too_large),
    do: gettext("Too large (at most %{mb} MB).", mb: @project_file_max_mb)

  defp project_upload_error(:not_accepted), do: gettext("This kind of file is not accepted.")
  defp project_upload_error(:too_many_files), do: gettext("Too many files at once.")
  defp project_upload_error(_), do: gettext("Upload failed. Please try again.")

  # The one key, written atomically (`Projects.set_cover/2`): the settings
  # this form read at mount are not written back over newer ones.
  defp put_cover(%{assigns: %{project: %Project{} = project}} = socket, uuid) do
    case Projects.set_cover(project, uuid) do
      {:ok, project} -> socket |> assign(project: project) |> assign_cover()
      _ -> put_flash(socket, :error, gettext("Something went wrong. Please try again."))
    end
  end

  defp put_description(%{assigns: %{form: form}} = socket, lang, markdown) do
    %{primary_language: primary, multilang_enabled: multi?} = socket.assigns

    if description_value(form, lang, primary, multi?) == markdown do
      socket
    else
      attrs =
        form.params
        |> Map.merge(DescriptionEditor.params(markdown, lang, primary, multi?))
        |> merge_attrs(socket)

      socket
      |> assign_form(
        Projects.change_project(socket.assigns.project, attrs,
          enforce_scheduled_date_required: false
        )
      )
      |> WebHelpers.mark_dirty()
    end
  end

  # Ends ongoing work, or takes that back. The buttons render only for
  # someone who manages the project's settings; the event is a message
  # anyone on the page can send, so it is asked again here.
  defp end_or_resume(
         %{assigns: %{live_action: :edit, project: %Project{} = project}} = socket,
         act
       ) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    with true <- Authz.can?(scope, project, :manage_modules),
         {:ok, updated} <- do_end_or_resume(project, act) do
      Activity.log(
        # The project lifecycle's own actions, which History tells as
        # "finished the project" / "reopened the project".
        if(act == :end, do: "projects.project_completed", else: "projects.project_reopened"),
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "project",
        resource_uuid: updated.uuid,
        metadata: %{"name" => updated.name}
      )

      socket
      |> assign(:project, updated)
      |> put_flash(
        :info,
        if(act == :end, do: gettext("Project ended."), else: gettext("Project reopened."))
      )
    else
      _ -> put_flash(socket, :error, gettext("That could not be done."))
    end
  end

  defp end_or_resume(socket, _act), do: socket

  defp do_end_or_resume(project, :end), do: Projects.end_project(project)
  defp do_end_or_resume(project, :resume), do: Projects.resume_project(project)

  # A stored start instant on the viewer's wall clock for the
  # `datetime-local` input (what was typed comes back as typed).
  defp local_input_value(%DateTime{} = dt) do
    dt
    |> PhoenixKitProjects.L10n.local()
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  defp local_input_value(other), do: other
end
