defmodule PhoenixKitProjects.Web.Helpers do
  @moduledoc """
  Cross-cutting helpers for the projects module's LiveView layer.

  Two surfaces live here:

  ## Multilang form merge helpers

  `lang_data/2`, `merge_translations_attrs/3`, `in_flight_record/3`,
  `normalize_datetime_local_attrs/2`, `maybe_switch_to_primary_on_error/3`
  — shared between `ProjectFormLive`, `TaskFormLive`, and
  `AssignmentFormLive`. See each function's docstring for the contract.

  ## Embed-mode helpers (PR follow-up to PR #6 audit)

  `assign_embed_state/2`, `assign_embed_user/2`, `navigate_or_open/2`,
  `close_or_navigate/2`, `navigate_after_save/3`, `notify_deleted/3`,
  `attach_open_embed_hook/1`, `embeddable_lv?/1`, plus the
  `decode_embeddable_lv/1` and `decode_session/1` decoders used by the
  shared `open_embed` event handler.

  `assign_embed_user/2` bridges the current user across the `live_render`
  process boundary (the `on_mount` auth hook doesn't run for embedded
  LVs); the host passes `session["current_user_uuid"]`. See its docstring.

  When a host mounts an embedded LV with `session["mode"] = "emit"` +
  `session["pubsub_topic"] = topic`, no `push_navigate` ever fires from
  this module. Instead, UI-intent events are broadcast on the host's
  topic so the host can render the requested LV inside a popup/drawer/
  inline panel on the existing page — no URL change, no DOM replacement.
  See `dev_docs/embedding_emit.md` for the full contract.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Utils.RecipientLocale
  alias PhoenixKitComments.Web.CommentsComponent
  alias PhoenixKitProjects.{Authz, Extensions, Paths, Projects}
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Web.WriteGate
  alias PhoenixKitWeb.Components.Core.Input

  import Phoenix.Component, only: [sigil_H: 2]

  require Logger

  # ─────────────────────────────────────────────────────────────────
  # Schedule & assignee helpers
  #
  # Shared by ProjectShowLive (vertical list) and ProjectGanttLive
  # (Timeline) — the gantt was split out of the show page, so these
  # live here rather than duplicated in both LVs.
  # ─────────────────────────────────────────────────────────────────

  @doc """
  The display label for an assignment's assignee (the person's name — staff
  name, else the account's name, else its email — or the team / department
  name), or `nil` when unassigned. Requires the assignee assocs to be
  preloaded.
  """
  @spec assignee_label(
          PhoenixKitProjects.Schemas.Assignment.t()
          | PhoenixKitProjects.Schemas.Project.t()
        ) :: String.t() | nil
  def assignee_label(%m{} = a)
      when m in [PhoenixKitProjects.Schemas.Assignment, PhoenixKitProjects.Schemas.Project] do
    # Every assignee (a task V29, a project V30), in chip order.
    case PhoenixKitProjects.AssigneeSet.names(a) do
      [] -> nil
      names -> Enum.join(names, ", ")
    end
  end

  def assignee_label(_), do: nil

  @doc """
  Whether an assignment counts weekends — its own override, falling back to
  the project's setting. Delegates to `PhoenixKitProjects.ScheduleLayout`,
  where the schedule math lives; kept here so LV imports stay one-stop.
  """
  defdelegate task_counts_weekends?(a, project), to: PhoenixKitProjects.ScheduleLayout

  @doc """
  The version of a saved record as a form opened it: a digest of its stored
  fields, `nil` for a new one (nothing to write over). A form in a window
  carries it as `data-pkp-version`, so what was typed before a dropped
  connection goes back only over the record it was typed on. A digest and not
  `updated_at`, which counts whole seconds.
  """
  @spec record_version(struct()) :: String.t() | nil
  def record_version(%schema{uuid: uuid} = record) when is_binary(uuid) do
    fields = Map.take(record, schema.__schema__(:fields))
    data = :erlang.term_to_binary(fields, [:deterministic])
    :crypto.hash(:sha256, data) |> Base.url_encode64(padding: false)
  end

  def record_version(_record), do: nil

  # ─────────────────────────────────────────────────────────────────
  # Embeddable LV whitelist
  # ─────────────────────────────────────────────────────────────────

  @embeddable_lvs [
    PhoenixKitProjects.Web.OverviewLive,
    PhoenixKitProjects.Web.ProjectsLive,
    PhoenixKitProjects.Web.TemplatesLive,
    PhoenixKitProjects.Web.TasksLive,
    PhoenixKitProjects.Web.ProjectShowLive,
    # The Timeline view. Embed-ready (off-router mount, requires session["id"]
    # like ProjectShowLive). The admin tab renders it via a direct live_render,
    # which never needed this list — but host-driven insertion (PopupHost
    # root_view, <.smart_link emit>, emit :opened, `next` frames) all gate on
    # the whitelist, so it must be listed to be insertable by other apps.
    PhoenixKitProjects.Web.ProjectGanttLive,
    # The Calendar view — same embed contract as the gantt (off-router mount,
    # requires session["id"]).
    PhoenixKitProjects.Web.ProjectCalendarLive,
    PhoenixKitProjects.Web.ProjectFormLive,
    PhoenixKitProjects.Web.TaskFormLive,
    PhoenixKitProjects.Web.TemplateFormLive,
    PhoenixKitProjects.Web.AssignmentFormLive,
    PhoenixKitProjects.Web.AssignmentViewLive
  ]

  @doc """
  Translates a CATALOG string — an extension's name or description, a
  feature flag's label, a category or archetype label: plain data in the
  descriptors, so the `gettext/1` macro cannot see it. The literals are
  registered with `gettext_noop/1` where they are declared (the built-ins
  in `PhoenixKitProjects`, `Extensions.Registry`, `Archetypes`), which is
  what keeps them in the `.pot`; a sibling module's contributed string
  passes through unchanged unless it happens to be a msgid here. `nil`
  stays `nil`.
  """
  @spec translate_catalog(String.t() | nil) :: String.t() | nil
  def translate_catalog(nil), do: nil

  def translate_catalog(s) when is_binary(s),
    do: Gettext.gettext(PhoenixKitProjects.Gettext, s)

  @doc """
  A changeset's errors as one line for a flash, in the viewer's language:
  each field by its label (`field_label/1`, or the caller's `labels` for a
  field of its own) and core's translation of the message
  (`PhoenixKitWeb.Components.Core.Input.translate_error/1`), its bindings
  filled in — never a raw `%{count}` or an English column name. `fallback`
  when there is nothing to say. `:all` joins every error; the default is
  the first.
  """
  @spec changeset_error_text(term(), String.t(), keyword()) :: String.t()
  def changeset_error_text(changeset, fallback, opts \\ [])

  def changeset_error_text(%Ecto.Changeset{errors: [_ | _] = errors}, _fallback, opts) do
    labels = Keyword.get(opts, :labels, %{})
    errors = if Keyword.get(opts, :all, false), do: errors, else: Enum.take(errors, 1)

    Enum.map_join(errors, "; ", fn {field, error} ->
      gettext("%{field}: %{message}",
        field: Map.get(labels, field) || field_label(field),
        message: Input.translate_error(error)
      )
    end)
  end

  def changeset_error_text(_changeset, fallback, _opts), do: fallback

  @doc """
  The label of a field this module's forms save, in the viewer's language.
  A field without one is named from its column (`"estimated_duration"` →
  "Estimated duration"), the last resort.
  """
  @spec field_label(atom()) :: String.t()
  def field_label(:name), do: gettext("Name")
  def field_label(:title), do: gettext("Title")
  def field_label(:description), do: gettext("Description")
  def field_label(:key), do: gettext("Key")
  def field_label(:estimated_duration), do: gettext("Estimate")
  def field_label(:estimated_duration_unit), do: gettext("Estimate")
  def field_label(:deadline), do: gettext("Deadline")
  def field_label(:started_at), do: gettext("Started at")
  def field_label(:completed_at), do: gettext("Finished at")
  def field_label(:start_time), do: gettext("Start time")
  def field_label(:end_time), do: gettext("End time")
  def field_label(:start_date), do: gettext("Start date")
  def field_label(:end_date), do: gettext("End date")
  def field_label(:repeat_rule), do: gettext("Repeats")
  def field_label(:external_url), do: gettext("Address")
  def field_label(:external_label), do: gettext("Button text")
  def field_label(:scheduled_start_date), do: gettext("Start date")
  def field_label(:task_uuid), do: gettext("Task")
  def field_label(:status), do: gettext("Status")
  def field_label(:progress_pct), do: gettext("Progress")
  def field_label(:priority), do: gettext("Priority")
  def field_label(:waiting_on), do: gettext("Waiting on")
  def field_label(:translations), do: gettext("Translations")
  def field_label(:role), do: gettext("Role")
  def field_label(:scopes), do: gettext("Access")
  def field_label(:expires_at), do: gettext("Expires")

  def field_label(field)
      when field in [
             :assigned_person_uuid,
             :assigned_team_uuid,
             :assigned_department_uuid,
             :assignees
           ],
      do: gettext("Assignees")

  def field_label(field),
    do: field |> to_string() |> String.replace("_", " ") |> String.capitalize()

  @doc """
  A contributed tab's write right, asked again at the write. The hub hands
  the tab `can_write` once, at the tab's first mount, and keeps it mounted;
  a viewer demoted or removed meanwhile would go on writing. So a tab whose
  session names its viewer (`current_user_uuid`) re-asks `action` of that
  viewer's live scope on the project as stored now, with the extension
  still on. A session that names nobody is a host's own embed: its
  `can_write` is the host's decision (the documented trust model).
  """
  @spec tab_write?(boolean(), String.t() | nil, String.t() | nil, atom(), String.t()) ::
          boolean()
  def tab_write?(false, _user_uuid, _project_uuid, _action, _ext_key), do: false
  def tab_write?(true, nil, _project_uuid, _action, _ext_key), do: true

  def tab_write?(true, user_uuid, project_uuid, action, ext_key)
      when is_binary(user_uuid) and is_binary(project_uuid) do
    with %{is_active: true} = user <- Auth.get_user(user_uuid),
         %{} = project <- Projects.get_project(project_uuid) do
      Extensions.enabled?(project, ext_key) and Authz.can?(Scope.for_user(user), project, action)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def tab_write?(_can_write, _user_uuid, _project_uuid, _action, _ext_key), do: false

  @doc "The canonical list of LVs eligible for embed-mode mounting."
  @spec embeddable_lvs() :: [module()]
  def embeddable_lvs, do: @embeddable_lvs

  @doc """
  Returns `true` iff `mod` is in the embeddable whitelist.

  Used by `PopupHostLive` and the shared `open_embed` event handler
  before passing a module atom to `live_render` or
  `String.to_existing_atom/1`. Protects against hot-reload renames and
  arbitrary-atom injection if the contract is ever wired to an
  untrusted HTTP boundary.
  """
  @spec embeddable_lv?(module()) :: boolean()
  def embeddable_lv?(mod) when is_atom(mod), do: mod in @embeddable_lvs
  def embeddable_lv?(_), do: false

  @doc """
  Render-time JSON encoding of an emit-target session for the
  `phx-value-session` attribute on an `open_embed` button.

  Wrapped (an encoding error is caught) so a caller passing a struct or
  atom value never crashes the whole view at render time — `<.smart_link>`
  / `<.smart_menu_link>` are the canonical navigation primitives and a
  single bad payload would take down every button rendered on the page.
  On failure we fall back to `"{}"`: the click still fires, and the
  target LV's fail-closed `mount(:not_mounted_at_router, session,
  socket)` clause (every embeddable LV has one) flashes "not found" and
  closes the modal — the same shape as a deliberately empty session.
  The warning surfaces the misuse in logs without the page crashing.

  `source` is the calling component module, included in the log line so
  the misuse is traceable to the offending button.
  """
  @spec encode_emit_session(term(), module(), module()) :: String.t()
  def encode_emit_session(session_overrides, source, target_lv) do
    JSON.encode!(session_overrides)
  rescue
    reason in [ErlangError, Protocol.UndefinedError] ->
      Logger.warning(
        "[phoenix_kit_projects] #{inspect(source)} session encode failed for " <>
          "#{inspect(target_lv)}: #{inspect(reason)} " <>
          "(session=#{inspect(session_overrides)}). " <>
          "Falling back to empty session — target LV will fail-closed."
      )

      "{}"
  end

  @doc """
  Reads the `translations` field off the current changeset and returns
  the sub-map for `current_lang` (or `%{}`).

  Used as the `lang_data` attr on `<.translatable_field>` so secondary
  tabs see in-flight overrides — without this, switching between two
  secondary tabs would lose unsaved edits.
  """
  @spec lang_data(Phoenix.HTML.Form.t(), String.t() | nil) :: map()
  def lang_data(form, current_lang) do
    case form.source do
      %Ecto.Changeset{} = cs ->
        cs
        |> Ecto.Changeset.get_field(:translations)
        |> case do
          %{} = m -> Map.get(m, current_lang) || %{}
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  @doc """
  Folds secondary-language form params into the in-flight record's
  `translations` JSONB and preserves primary-language column values
  that the current secondary-tab DOM didn't render. A blank value removes
  its override, and a save from the primary tab, which renders no
  translation inputs, keeps what was typed on the others.

  `record` is the in-flight one (`in_flight_record/3`), not the row as it
  was mounted: it is where those values live until the save.

  `primary_fields` is the list of DB column names (as strings) that are
  translatable — e.g. `["name", "description"]` for Project,
  `["title", "description"]` for Task. Same as
  `Project.translatable_fields/0` etc.
  """
  @spec merge_translations_attrs(map(), struct(), [String.t()]) :: map()
  def merge_translations_attrs(attrs, record, primary_fields) do
    attrs
    |> merge_translations_map(record)
    |> preserve_primary_fields(record, primary_fields)
  end

  # The in-flight map holds what was typed on every tab, so it is what gets
  # saved even when this submit posts none of it: the primary tab renders no
  # translation inputs. Unchanged, it casts to no change.
  defp merge_translations_map(attrs, record) do
    existing = Map.get(record, :translations) || %{}

    case Map.get(attrs, "translations") do
      submitted when is_map(submitted) and submitted != %{} ->
        Map.put(attrs, "translations", apply_submitted_translations(existing, submitted))

      _ ->
        Map.put(attrs, "translations", existing)
    end
  end

  # A submitted value replaces its override and a blank one removes it, so
  # clearing a secondary-tab field falls back to the primary value at render
  # time rather than persisting a `""` the localized-read helpers would have
  # to special-case. A language left with nothing goes too.
  defp apply_submitted_translations(existing, submitted) do
    Enum.reduce(submitted, existing, fn {lang, fields}, acc ->
      lang_map =
        fields
        |> submitted_fields()
        |> Enum.reduce(Map.get(acc, lang) || %{}, fn
          {field, blank}, lang_map when blank in ["", nil] -> Map.delete(lang_map, field)
          {field, value}, lang_map -> Map.put(lang_map, field, value)
        end)

      if lang_map == %{}, do: Map.delete(acc, lang), else: Map.put(acc, lang, lang_map)
    end)
  end

  # Strips Phoenix LV's `_unused_*` sentinel keys (added by the form helper to
  # drive `used_input?/1`).
  defp submitted_fields(fields) when is_map(fields) do
    Map.reject(fields, fn {key, _value} -> String.starts_with?(key, "_unused_") end)
  end

  defp submitted_fields(_), do: %{}

  # `nil` is carried too: a primary field cleared on its tab is in-flight as
  # nil, and leaving it out would keep the stored value on a save from another
  # tab.
  defp preserve_primary_fields(attrs, record, primary_fields) do
    Enum.reduce(primary_fields, attrs, fn field, acc ->
      Map.put_new(acc, field, Map.get(record, String.to_existing_atom(field)))
    end)
  end

  @doc """
  Normalises `<input type="datetime-local">` form values to ISO 8601
  strings Ecto's `:utc_datetime` cast accepts.

  Browsers post `YYYY-MM-DDTHH:mm` (or `:ss`) with no timezone info: the
  wall clock where the viewer is. It is read in the viewer's zone
  (`L10n.from_wall/1`, settled per LiveView) and handed to the changeset
  as a UTC ISO 8601 string — the pages print every instant back in the
  same zone.

  `fields` is a list of string keys to normalise (typically
  `["scheduled_start_date"]` for the project form). Missing/empty
  values pass through untouched so the changeset's required-validation
  fires on its own.
  """
  @spec normalize_datetime_local_attrs(map(), [String.t()]) :: map()
  def normalize_datetime_local_attrs(attrs, fields) when is_map(attrs) do
    Enum.reduce(fields, attrs, fn field, acc ->
      case Map.get(acc, field) do
        val when is_binary(val) and val != "" ->
          Map.put(acc, field, normalize_local_to_utc(val))

        _ ->
          acc
      end
    end)
  end

  defp normalize_local_to_utc(val) do
    # `datetime-local` posts `YYYY-MM-DDTHH:mm` (16 chars, no seconds)
    # or `YYYY-MM-DDTHH:mm:ss`. Pad seconds when missing, then read it in
    # the viewer's zone. Pass-through on parse failure —
    # let Ecto's cast surface the actual validation error rather than
    # eating it here.
    with_seconds = if String.length(val) == 16, do: val <> ":00", else: val

    case NaiveDateTime.from_iso8601(with_seconds) do
      {:ok, ndt} ->
        case PhoenixKitProjects.L10n.from_wall(ndt) do
          %DateTime{} = at -> DateTime.to_iso8601(at)
          # A wall clock that does not exist in the viewer's zone (the hour
          # skipped when clocks go forward): refused, never stored as UTC.
          nil -> "invalid"
        end

      _ ->
        val
    end
  end

  @doc """
  When a save fails with errors on translatable primary fields, the
  inline error renders on the primary tab — `<.translatable_field>`
  suppresses errors on secondary tabs by design (it's the wrong field
  to attach them to). If the user submitted from a secondary tab,
  they'll see no visible change. This helper detects that case and
  flips `:current_lang` back to `:primary_language` so the error is
  immediately visible after the form re-renders.

  `translatable_fields` is the list of DB column names (atoms) tracked
  by the schema's `translatable_fields/0` — e.g. `[:name, :description]`.
  """
  @spec maybe_switch_to_primary_on_error(Phoenix.LiveView.Socket.t(), Ecto.Changeset.t(), [
          atom()
        ]) ::
          Phoenix.LiveView.Socket.t()
  def maybe_switch_to_primary_on_error(
        socket,
        %Ecto.Changeset{errors: errors},
        translatable_fields
      ) do
    on_secondary? =
      socket.assigns[:multilang_enabled] == true and
        socket.assigns[:current_lang] != socket.assigns[:primary_language]

    has_primary_error? = Enum.any?(errors, fn {field, _} -> field in translatable_fields end)

    if on_secondary? and has_primary_error? do
      Phoenix.Component.assign(socket, :current_lang, socket.assigns[:primary_language])
    else
      socket
    end
  end

  def maybe_switch_to_primary_on_error(socket, _other, _fields), do: socket

  @doc """
  Returns the user's in-flight record by applying the current changeset.

  When the user has been typing in a primary-tab field and switches to a
  secondary tab, the server-side changeset already captures those primary
  values from prior `validate` events. Re-using `socket.assigns[:project]`
  (or `:task`, etc.) would lose them because that struct is the
  pristine pre-form-edit version. Apply the changeset to get the
  baseline that has both the primary fields AND the existing
  translations the user has already typed.
  """
  @spec in_flight_record(Phoenix.LiveView.Socket.t(), atom(), atom()) :: struct() | nil
  def in_flight_record(socket, form_assign, fallback_assign) do
    case socket.assigns[form_assign] do
      %Phoenix.HTML.Form{source: %Ecto.Changeset{} = cs} ->
        Ecto.Changeset.apply_changes(cs)

      _ ->
        socket.assigns[fallback_assign]
    end
  end

  @doc """
  Restores the Gettext locale in an embedded LiveView process.

  When an LV is mounted via `live_render/3`, Phoenix spawns a new process
  that does not inherit the parent's process dictionary. The active Gettext
  locale is lost, so all translations fall back to the backend default
  (English). Embedders can pass the current locale via
  `session["locale"]`; calling this helper at the top of `mount/3`
  reapplies it before any `gettext/1` or `L10n.current_content_lang/0`
  call runs.

  `"locale"` may be a dialect (`"es-ES"`) or a base code: the catalogues get
  what core's own hook would give them (`es`), and the content language keeps
  the full code, which is how a form stores it.

  Backward-compatible: when `"locale"` is absent, this is a no-op.

  Only where nothing set a locale yet. A router mount has its language
  from the URL already (core's `on_mount` runs before `mount/3`), and the
  `session` it gets is the browser's cookie session — where a host's own
  locale plug, or an older core, may have left a `"locale"` from some
  earlier page. Applying that one switched the page to another language
  than its `/et/…` address on the next mount, a Back included (the boss,
  2026-10-30: "the language changed"). The URL is the language, never the
  session.
  """
  @spec maybe_put_locale(map()) :: :ok | nil
  def maybe_put_locale(session) do
    with locale when is_binary(locale) and locale != "" <- Map.get(session, "locale"),
         nil <- Process.get(PhoenixKitWeb.Gettext) do
      gettext_locale = RecipientLocale.gettext_locale(locale)
      Gettext.put_locale(PhoenixKitWeb.Gettext, gettext_locale)
      Gettext.put_locale(gettext_locale)
      Languages.put_request_locale(locale)
    else
      _ -> nil
    end
  end

  @doc """
  Resolves the `live_action` for the embedded mount path.

  Router-mounted LVs get `live_action` set by Phoenix LV before
  `mount/3` runs (from the `live "/...", Mod, :action` macro). Embedded
  LVs mounted via `live_render` get nothing — the host has to pass it
  via session. Falls back to `default` (typically `:new`) when neither
  source is present.

  Accepts strings (`"new"`, `"edit"`) from session, converts via
  `String.to_existing_atom/1`, **then validates against an allowlist
  (`[:new, :edit]`)** — anything else falls back to `default`. Without
  the allowlist a tampered `"live_action": "show"` would mint `:show`
  (an existing atom from Phoenix.LiveView land) and then crash inside
  `apply_action/3` which has no `:show` clause.
  """
  @valid_live_actions [:new, :edit]

  @spec resolve_live_action(Phoenix.LiveView.Socket.t(), map(), atom()) :: atom()
  def resolve_live_action(socket, session, default \\ :new) do
    cond do
      action = socket.assigns[:live_action] -> action
      raw = Map.get(session, "live_action") -> normalize_action(raw, default)
      true -> default
    end
  end

  defp normalize_action(value, default) when is_atom(value) do
    if value in @valid_live_actions, do: value, else: default
  end

  defp normalize_action(value, default) when is_binary(value) do
    candidate = String.to_existing_atom(value)
    if candidate in @valid_live_actions, do: candidate, else: default
  rescue
    ArgumentError -> default
  end

  defp normalize_action(_, default), do: default

  @doc """
  Builds the params map an `apply_action/3` clause expects.

  Router mount passes URL params as a map; embed mount passes the atom
  `:not_mounted_at_router`. This helper unifies both: if `params` is a
  map, returns it as-is; otherwise extracts the same string keys from
  `session` (`"id"`, `"project_id"`, `"template"`). Embedders pass those
  keys explicitly when they want `:edit` or template-prefill behavior.
  """
  @spec resolve_action_params(map() | atom(), map()) :: map()
  def resolve_action_params(params, _session) when is_map(params), do: params

  def resolve_action_params(_atom, session) do
    session
    |> Map.take(["id", "project_id", "template", "kind", "title", "focus"])
  end

  @doc """
  Routes a form-save transition per the socket's `:embed_mode`.

  In navigate mode (default) — push_navigates to `default_path` unless
  the embedder supplied `session["redirect_to"]` (already on socket as
  `:embed_redirect_to`), with the same-host open-redirect guard.

  In emit mode — broadcasts `{:projects, :saved, %{kind, action, record,
  frame_ref}}` on the host topic and returns the socket unchanged. No
  navigation fires. `opts` must include `:kind` and `:record`; `:action`
  defaults to `:update`.

  The broadcast `record` in the payload is **only `%{uuid: record.uuid}`**,
  never the full struct (it may ride the client-readable wire and a
  preloaded record would leak PII). `kind` conveys the type; a host that
  needs the record re-fetches it by uuid.

  ## Opts

    * `:kind` (atom) — `:project | :task | :template | :assignment`.
      Required in emit mode; ignored in navigate mode.
    * `:record` (struct) — the saved record. Required in emit mode. Only
      its `uuid` is broadcast (see above).
    * `:action` (atom) — `:create | :update`. Defaults to `:update`.
    * `:next` (`{module(), map()} | nil`) — optional follow-up LV the
      host should open after the save. When set, `PopupHostLive` pops
      the current frame and pushes a new frame for `next` — this is
      how form LVs offer a "create then edit" flow in emit mode that
      mirrors their navigate-mode `push_navigate(to: edit_path)`.

  ## Open-redirect guard (navigate mode)

  The `:embed_redirect_to` override is validated as a *relative* path
  before use: must start with `/`, must not start with `//`, must not
  contain `://`. Protects naive embedders who forward an unvalidated
  `params["return_to"]` from a request query string. Invalid overrides
  silently fall back to `default_path`.
  """
  @spec navigate_after_save(Phoenix.LiveView.Socket.t(), String.t(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def navigate_after_save(socket, default_path, opts \\ []) do
    case socket.assigns[:embed_mode] do
      :emit ->
        emit_saved(socket, opts)
        socket

      _ ->
        target =
          case socket.assigns[:embed_redirect_to] do
            path when is_binary(path) and path != "" ->
              if safe_internal_path?(path), do: path, else: default_path

            _ ->
              default_path
          end

        Phoenix.LiveView.push_navigate(socket, to: target)
    end
  end

  # ─────────────────────────────────────────────────────────────────
  # Embed-mode primitives
  # ─────────────────────────────────────────────────────────────────

  @doc """
  Reads the four embed-mode session keys, validates them, and assigns
  them onto the socket. Call from every embeddable LV's `mount/3` after
  `wrapper_class` resolution.

  Session keys read:
    * `"mode"` — `"navigate"` (default), `"emit"`, or `"popup"` (the
      router-mounted project page: it hosts its own `PopupHostLive` and
      opens forms as frames over itself — links `emit` into that host)
    * `"pubsub_topic"` — string; required when mode is `"emit"` or `"popup"`
    * `"frame_ref"` — opaque integer stamped by `PopupHostLive` (may be nil)
    * `"host_ref"` — opaque string stamped by `PopupHostLive`, which of the
      hosts on the topic this view is in (nil without one)

  Socket assigns produced:
    * `:embed_mode` — `:navigate | :emit | :popup`
    * `:embed_pubsub_topic` — string or nil
    * `:embed_frame_ref` — integer or nil
    * `:embed_host_ref` — string or nil

  Raises `ArgumentError` if the mode is `"emit"` or `"popup"` but
  `pubsub_topic` is missing — fail-fast at mount rather than silently
  no-op every later emit call.
  """
  @spec assign_embed_state(Phoenix.LiveView.Socket.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def assign_embed_state(socket, session) when is_map(session) do
    mode = decode_mode(Map.get(session, "mode"))
    topic = Map.get(session, "pubsub_topic")
    frame_ref = decode_frame_ref(Map.get(session, "frame_ref"))

    if mode in [:emit, :popup] and (not is_binary(topic) or topic == "") do
      raise ArgumentError,
            "embed mode is #{inspect(mode)} but session[\"pubsub_topic\"] is missing or empty"
    end

    if mode == :emit and is_binary(Map.get(session, "redirect_to", nil)) and
         Map.get(session, "redirect_to") != "" do
      Logger.warning(
        "[phoenix_kit_projects] both `mode: \"emit\"` and `redirect_to` " <>
          "supplied — preferring emit; `redirect_to` ignored."
      )
    end

    Phoenix.Component.assign(socket,
      embed_mode: mode,
      embed_pubsub_topic: topic,
      embed_frame_ref: frame_ref,
      embed_host_ref: Map.get(session, "host_ref"),
      dom_scope: decode_dom_scope(Map.get(session, "dom_scope"))
    )
  end

  # A second copy of a view on one page (the project page's side panel
  # beside the same view's own tab) passes `"dom_scope"`, a short lowercase
  # word, and its DOM ids are prefixed with it, so neither copy's hooks,
  # dialogs or labels land on the other's elements. Anything else is "".
  defp decode_dom_scope(scope) when is_binary(scope) do
    if Regex.match?(~r/\A[a-z]{1,16}\z/, scope), do: scope <> "-", else: ""
  end

  defp decode_dom_scope(_), do: ""

  defp decode_mode("emit"), do: :emit
  defp decode_mode(:emit), do: :emit
  # `:popup` — a router-mounted page that hosts its OWN popup: page
  # semantics everywhere (save/cancel/delete navigate), except that
  # "open a form" broadcasts `:opened` on the page's popup topic, so forms
  # open as a drawer over the page. Set by the page itself (the project
  # show page) and inherited by its nested tabs through their session.
  defp decode_mode("popup"), do: :popup
  defp decode_mode(:popup), do: :popup
  defp decode_mode("navigate"), do: :navigate
  defp decode_mode(:navigate), do: :navigate
  defp decode_mode(nil), do: :navigate

  defp decode_mode(other) do
    Logger.warning(
      "[phoenix_kit_projects] unknown embed mode #{inspect(other)} — defaulting to :navigate"
    )

    :navigate
  end

  defp decode_frame_ref(n) when is_integer(n), do: n

  defp decode_frame_ref(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} ->
        n

      _ ->
        Logger.warning(
          "[phoenix_kit_projects] ignoring malformed frame_ref #{inspect(s)} — defaulting to nil"
        )

        nil
    end
  end

  defp decode_frame_ref(_), do: nil

  @doc """
  Reconstructs the current user + scope for an **embedded** LiveView mount.

  Router-mounted LVs receive `:phoenix_kit_current_scope` /
  `:phoenix_kit_current_user` from core's `:phoenix_kit_ensure_admin`
  `on_mount` hook, which runs *before* `mount/3`. An LV mounted via
  `live_render` (`:not_mounted_at_router`) never enters that
  `live_session`, so the hook never runs and both assigns are absent —
  leaving user-aware embedded UI blind to who's acting: the comments
  drawer's composer flips to "Sign in to post a comment." and
  `PhoenixKitProjects.Activity.actor_uuid/1` records `nil`.

  The host bridges identity across the `live_render` process boundary by
  passing its **own authenticated user's** uuid as
  `session["current_user_uuid"]` — a string, never the `%User{}` struct
  (a `live_render` session is serialized into the client-readable,
  signed-but-not-encrypted `data-phx-session` token, so a struct would
  leak the password hash to the browser). This helper reloads that user
  and assigns both `:phoenix_kit_current_user` and
  `:phoenix_kit_current_scope`.

  Contract:

    * If `:phoenix_kit_current_scope` is **already present** (router
      mount — the hook ran before `mount/3`) this is a **no-op**: the
      canonical scope is never clobbered.
    * Else if `session["current_user_uuid"]` resolves to an **active**
      user → assigns that user + `Scope.for_user(user)`.
    * Else → assigns a `nil` user + `Scope.for_user(nil)` (anonymous), so
      the assigns always exist and downstream `scope.user` reads stay
      nil-safe.

  A provided-but-unresolvable uuid (unknown, inactive, or a transient DB
  error) degrades to the anonymous branch and logs a warning — comments
  fall back to "Sign in to post a comment." rather than crashing the
  embed.

  > ## Host responsibilities
  >
  > The uuid MUST come from the host's trusted server-side assign — its
  > `phoenix_kit_current_scope` assign, i.e. `scope.user.uuid` — and
  > **never** from request params: the host owns the page and must not
  > forward attacker-controlled input. The signed `live_render` session
  > only stops a *client* from swapping the value after render; it is **not**
  > server-side authorization — nothing here re-verifies the uuid belongs to
  > a projects-authorized user.
  >
  > **This helper reconstructs identity, NOT authorization.** Core's
  > `:phoenix_kit_ensure_admin` `on_mount` (the `permission: "projects"`
  > gate) runs only for router-mounted admin pages — never for an
  > off-router `live_render` mount. So every embeddable page asks its own
  > rights of this user's scope (`Authz`), at mount and at its events, and
  > an embed without the uuid is refused what needs one. The user it names
  > is what those checks trust, besides audit attribution
  > (`Activity.actor_uuid/1`) and the comments composer.
  >
  > The reconstructed scope is a **snapshot** taken at mount. Unlike the
  > standalone admin page it carries no live scope-refresh hook, so a
  > permission change / account switch mid-session is not reflected until
  > the embed remounts. Acceptable for an embedded panel/drawer.
  """
  @spec assign_embed_user(Phoenix.LiveView.Socket.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def assign_embed_user(socket, session) when is_map(session) do
    socket
    |> PhoenixKitWeb.Users.Auth.assign_embedded_current_user(session)
    |> declare_ref_writer()
  end

  def assign_embed_user(socket, _session), do: declare_ref_writer(socket)

  @doc """
  Settles the zone this LiveView prints times in for a page that has no scope
  of its own — an extension tab mounted with only `"current_user_uuid"` in its
  session. Unknown or absent → the site's zone.
  """
  @spec put_session_viewer_zone(map()) :: :ok
  def put_session_viewer_zone(session) when is_map(session) do
    user =
      case Map.get(session, "current_user_uuid") do
        uuid when is_binary(uuid) and uuid != "" -> PhoenixKit.Users.Auth.get_user(uuid)
        _ -> nil
      end

    PhoenixKitProjects.L10n.put_viewer_zone(user)
  rescue
    _ -> PhoenixKitProjects.L10n.put_viewer_zone(nil)
  end

  # The viewer is settled here for every page of the module, router-mounted
  # or embedded, so this is where the LiveView's process says who writes
  # the text it saves: `RefText` links a typed `#KEY-42` only when that
  # person may open what it names. Same place, same reason: the zone this
  # process prints times in, and who is acting (`Actor`).
  defp declare_ref_writer(socket) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    PhoenixKitProjects.RefText.put_writer({:scope, scope})
    PhoenixKitProjects.L10n.put_viewer_zone(scope)
    PhoenixKitProjects.Actor.put(PhoenixKitProjects.Activity.actor_uuid(socket))
    socket
  end

  @doc """
  Routes per `:embed_mode`. In navigate mode: `push_navigate(to: opts[:to])`.
  In emit mode: broadcasts `{:projects, :opened, %{lv, session, frame_ref}}`
  and returns the socket unchanged.

  ## Opts

    * `:to` (string) — fallback path used in navigate mode
    * `:open` (`{module(), map()}`) — `{TargetLV, session_overrides}` used
      in emit mode
    * `:popup` (boolean, default `true`) — in **popup** mode only: whether
      this target belongs in the page's drawer. Forms do; a page target
      (another project, a sub-page) passes `popup: false` and navigates,
      the same split `<.smart_link popup={false}>` makes for links.

  `:to` and `:open` are required. In emit mode the open-target's module
  is validated against `embeddable_lvs/0`; an unlisted module logs a
  warning and is dropped (no broadcast, no navigation — caller's bug).
  """
  @spec navigate_or_open(Phoenix.LiveView.Socket.t(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def navigate_or_open(socket, opts) when is_list(opts) do
    mode = socket.assigns[:embed_mode]

    if mode == :emit or (mode == :popup and Keyword.get(opts, :popup, true)) do
      {lv, session_overrides} = Keyword.fetch!(opts, :open)
      emit_opened(socket, lv, session_overrides)
      socket
    else
      path = Keyword.fetch!(opts, :to)
      Phoenix.LiveView.push_navigate(socket, to: path)
    end
  end

  @doc """
  Cancel / Back behaviour.

  In emit mode: broadcasts `{:projects, :closed, %{frame_ref}}` and
  returns the socket unchanged.

  In navigate mode: `push_navigate(to: fallback_path)`, but if the
  embedder supplied `session["redirect_to"]` (already on socket as
  `:embed_redirect_to`) it takes precedence — same open-redirect guard
  as `navigate_after_save/3`. This honors the host-supplied exit point
  for both cancel/back AND save success in PR #6's contract.
  """
  @spec close_or_navigate(Phoenix.LiveView.Socket.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def close_or_navigate(socket, fallback_path) when is_binary(fallback_path) do
    case socket.assigns[:embed_mode] do
      :emit ->
        emit_closed(socket)
        socket

      _ ->
        target =
          case socket.assigns[:embed_redirect_to] do
            path when is_binary(path) and path != "" ->
              if safe_internal_path?(path), do: path, else: fallback_path

            _ ->
              fallback_path
          end

        Phoenix.LiveView.push_navigate(socket, to: target)
    end
  end

  @doc """
  Refuses a page of the module, at mount or later: says why, takes no
  further event (`Web.WriteGate.seal/1`) and closes it.

  A refusal at mount is final. One after the page opened lasts only while
  the right is missing: a page that asks again calls `lift_refusal/1` when
  the answer is yes.

  The seal halts the page's own events only. A component's events and the
  messages it sends the page run past it, so a page whose markup holds
  components renders `refused_frame/1` instead when `refused?` is set, and
  names its comment boxes (`comment_boxes/2`): one that is not drawn any more
  is still there until the browser lets it go. Hooks attached before the
  refusal still run first (`open_embed`, the AI translate gate).
  """
  @spec close_refused(Phoenix.LiveView.Socket.t(), String.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def close_refused(socket, message, fallback_path) do
    empty_comment_boxes(socket)

    socket
    |> Phoenix.LiveView.put_flash(:error, message)
    |> Phoenix.Component.assign(:refused?, true)
    |> WriteGate.seal()
    |> close_or_navigate(fallback_path)
  end

  @doc """
  Names the comment boxes the page may draw (their component ids), for
  `close_refused/3` to empty.

  LiveView removes a component on the server only when the browser says that
  it has let it go, and answers it until then. A client that never says so
  would go on reading the thread, and posting to it as the viewer the box was
  given.
  """
  @spec comment_boxes(Phoenix.LiveView.Socket.t(), [String.t()]) :: Phoenix.LiveView.Socket.t()
  def comment_boxes(socket, ids), do: Phoenix.Component.assign(socket, :comment_boxes, ids)

  # Nobody to post as, on a record nobody has written about. Drawn again, a
  # box gets both from the page.
  defp empty_comment_boxes(socket) do
    for id <- socket.assigns[:comment_boxes] || [] do
      Phoenix.LiveView.send_update(CommentsComponent,
        id: id,
        current_user: nil,
        resource_uuid: Ecto.UUID.generate()
      )
    end
  end

  @doc "Undoes `close_refused/3` on a page that was given the right back."
  @spec lift_refusal(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def lift_refusal(%{assigns: %{refused?: true}} = socket) do
    socket
    |> Phoenix.LiveView.clear_flash(:error)
    |> Phoenix.Component.assign(:refused?, false)
    |> WriteGate.unseal()
  end

  def lift_refusal(socket), do: socket

  @doc """
  Asks an open page's viewer again before `reload` reads `project` for
  them, as its mount did (`template_or_viewable?/2`). Somebody who may not
  view it any more is refused, once, however many changes follow; a refusal
  is lifted when the answer is yes again. Give it the project as it is now
  where the change may be to the project itself.
  """
  @spec while_viewable(
          Phoenix.LiveView.Socket.t(),
          map(),
          (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t())
        ) :: Phoenix.LiveView.Socket.t()
  def while_viewable(socket, project, reload) do
    if template_or_viewable?(project, socket.assigns[:phoenix_kit_current_scope]),
      do: socket |> lift_refusal() |> reload.(),
      else: refuse_view(socket)
  end

  @doc "Refuses an open page whose viewer may not view its project any more, once."
  @spec refuse_view(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refuse_view(%{assigns: %{refused?: true}} = socket), do: socket

  def refuse_view(socket) do
    close_refused(
      socket,
      gettext("You no longer have access to this project."),
      Paths.projects()
    )
  end

  @doc "What a refused page renders: the reason, and nothing to send events to."
  def refused_frame(assigns) do
    ~H"""
    <p class="p-4 text-sm text-base-content/70">{Phoenix.Flash.get(@flash, :error)}</p>
    """
  end

  @doc """
  The view's OWN record was deleted: in emit mode its frame goes from the
  host's stack wherever it sits (`:deleted` with `close: true`); otherwise
  `close_or_navigate/2`. `:closed` would pop only the TOP frame, so a covered
  view of a deleted record stayed and came back when the frame above it
  closed.
  """
  @spec close_deleted(Phoenix.LiveView.Socket.t(), atom(), binary(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def close_deleted(socket, kind, uuid, fallback_path)
      when is_atom(kind) and is_binary(uuid) and is_binary(fallback_path) do
    if socket.assigns[:embed_mode] == :emit do
      emit_deleted(socket, kind, uuid, true)
      socket
    else
      close_or_navigate(socket, fallback_path)
    end
  end

  @doc """
  Emits `{:projects, :deleted, %{kind, uuid, close: false, frame_ref}}`
  on the host topic when in emit mode, no-ops in navigate mode.

  Use at list-LV delete-success branches where the LV stays on the
  same page after delete (just reloads its own list). The broadcast is
  **informational** — `close: false` tells `PopupHostLive` not to pop
  the modal that hosts this list. The host learns about the delete
  through the canonical UI-intent vocabulary; the list itself stays
  open showing the post-delete state.

  An LV whose *own* resource was deleted reacts through
  `close_or_navigate/2` instead (pops the frame in emit mode) — the
  `:deleted` vocabulary reserves `close: true` for that shape should an
  emitter ever need it.
  """
  @spec notify_deleted(Phoenix.LiveView.Socket.t(), atom(), binary()) ::
          Phoenix.LiveView.Socket.t()
  def notify_deleted(socket, kind, uuid)
      when is_atom(kind) and is_binary(uuid) do
    if socket.assigns[:embed_mode] == :emit do
      emit_deleted(socket, kind, uuid, false)
    end

    socket
  end

  @doc """
  Marks a form as holding unsaved edits: `dirty?` becomes true and the
  host hears about it once (`notify_dirty/2`). Idempotent — pipe it into
  every handler that changes what a save would write (validate, pending
  dependency picks); later calls see `dirty?` already set and do nothing.
  Mount with `dirty?: false`; Close and the header's back link take
  `ConfirmAction.close(event, @dirty?)`, so they ask first in the page's
  own dialog — never the browser's confirm box.
  """
  @spec mark_dirty(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def mark_dirty(%{assigns: %{dirty?: true}} = socket), do: socket

  def mark_dirty(socket) do
    socket
    |> Phoenix.Component.assign(dirty?: true)
    |> notify_dirty(true)
  end

  @doc """
  Tells the host whether this form holds unsaved edits.

  In emit mode: broadcasts `{:projects, :dirty, %{frame_ref, dirty}}` on
  the host topic; `PopupHostLive` makes the frame's dialog ignore Esc and
  the backdrop while `dirty` is true, so a stray click never eats what
  was typed — the form's own Cancel is the way out. In navigate mode:
  no-op (a page has no dialog to guard). Idempotent per value: call it
  on every transition, not on every keystroke.
  """
  @spec notify_dirty(Phoenix.LiveView.Socket.t(), boolean()) :: Phoenix.LiveView.Socket.t()
  def notify_dirty(socket, dirty?) when is_boolean(dirty?) do
    if socket.assigns[:embed_mode] == :emit do
      do_broadcast(socket, :dirty, %{frame_ref: socket.assigns[:embed_frame_ref], dirty: dirty?})
    end

    socket
  end

  @doc """
  Keeps the browser tab's title with the page when this LV is embedded.

  LiveView applies *every* LV's `page_title` to `document.title`, nested
  ones included — a form opened in the project page's drawer retitled
  the tab "Add task" and left it there after closing. The header inside
  the form still wants the title, so this moves it to `heading` and
  clears `page_title` unless the LV is a page of its own (navigate
  mode). Call it at the end of a form's mount pipeline; render the
  header from `@heading`.

  A form may assign `heading` itself before this runs, and it is kept:
  an edit page's header names the record (`page_heading`, core's
  admin-header-trail guide), while a drawer or modal has no header, so
  its heading names the record ("Edit Measure"). An embedded form drops
  `page_heading` with `page_title`: they belong to a page of its own.
  """
  @spec keep_host_title(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def keep_host_title(socket) do
    heading = socket.assigns[:heading] || socket.assigns[:page_title]

    if socket.assigns[:embed_mode] == :navigate do
      Phoenix.Component.assign(socket, heading: heading)
    else
      Phoenix.Component.assign(socket,
        heading: heading,
        page_title: nil,
        page_heading: nil,
        page_heading_path: nil
      )
    end
  end

  @doc """
  Attaches the shared `open_embed` event handler to the socket via
  `Phoenix.LiveView.attach_hook/4`. Call from every LV that uses
  `<.smart_link>` (the conventional entry point is to chain it after
  `assign_embed_state/2` in `mount/3`).

  The hook intercepts `phx-click="open_embed"` events fired by
  `<.smart_link>` in emit mode, validates the `lv` value against
  `embeddable_lvs/0`, JSON-decodes the `session` value, and emits
  `:opened`. Halts the event so the host LV's own `handle_event/3`
  never sees it.

  In navigate mode `<.smart_link>` renders a plain `<.link navigate>`
  and no `open_embed` event ever fires — the hook is harmless then.
  """
  @spec attach_open_embed_hook(Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def attach_open_embed_hook(socket) do
    Phoenix.LiveView.attach_hook(
      socket,
      :phoenix_kit_projects_open_embed,
      :handle_event,
      &handle_open_embed/3
    )
  end

  defp handle_open_embed("open_embed", %{"lv" => lv_str} = params, socket) do
    # The `open_embed` event name is owned by this helper end-to-end.
    # `<.smart_link>` renders the button only in emit mode, so reaching
    # this handler in navigate mode means the payload is stale or
    # adversarial — most LVs do not implement `handle_event("open_embed",
    # ...)`, so a fall-through would crash them. Halt + log in both modes;
    # only emit mode actually fires the broadcast.
    case socket.assigns[:embed_mode] do
      mode when mode in [:emit, :popup] ->
        with {:ok, lv} <- decode_embeddable_lv(lv_str),
             {:ok, session} <- decode_session(Map.get(params, "session")) do
          session = session |> sanitize_session_overrides() |> from_page(socket)
          emit_opened(socket, lv, session)
        else
          _ ->
            Logger.warning(
              "[phoenix_kit_projects] dropping malformed open_embed event " <>
                "(lv=#{inspect(lv_str)})"
            )
        end

      _ ->
        Logger.warning(
          "[phoenix_kit_projects] dropping unexpected open_embed event in navigate mode " <>
            "(lv=#{inspect(lv_str)})"
        )
    end

    {:halt, socket}
  end

  defp handle_open_embed(_event, _params, socket), do: {:cont, socket}

  # A project's page runs the steps of the windows it opens itself.
  defp from_page(
         %{"step_intents" => _} = session,
         %{view: PhoenixKitProjects.Web.ProjectShowLive} = socket
       ),
       do: Map.put(session, "step_intents", socket.assigns.project.uuid)

  defp from_page(session, _socket), do: session

  @doc """
  Decodes a stringified module name into an atom, validating that the
  result is in `embeddable_lvs/0`. Used by the `open_embed` event
  handler and by `PopupHostLive`'s `root_view` decoder.

  Accepts both forms hosts can plausibly write:

    * `"Elixir.PhoenixKitProjects.Web.OverviewLive"` — the fully-
      qualified atom string (what `Atom.to_string/1` produces on a
      module, and what `<.smart_link>` puts on the wire)
    * `"PhoenixKitProjects.Web.OverviewLive"` — the human-friendly
      form used in docs and `PopupHostLive`'s `root_view` session
      example. Prepended with `Elixir.` before lookup.

  Returns `:error` if the resulting atom isn't in the whitelist (or
  doesn't exist as an atom yet — `String.to_existing_atom/1` raises,
  which we trap).
  """
  @spec decode_embeddable_lv(String.t()) :: {:ok, module()} | :error
  def decode_embeddable_lv(str) when is_binary(str) do
    normalized =
      if String.starts_with?(str, "Elixir."), do: str, else: "Elixir." <> str

    case String.to_existing_atom(normalized) do
      mod when is_atom(mod) ->
        if embeddable_lv?(mod), do: {:ok, mod}, else: :error
    end
  rescue
    ArgumentError -> :error
  end

  def decode_embeddable_lv(_), do: :error

  # Session keys the host owns. A session that came over the wire
  # (`phx-value-session` on an `open_embed` button is client-editable)
  # must never set identity or routing: `current_user_uuid` is what the
  # embedded LV rebuilds its scope from, the others route the frame's
  # events.
  @reserved_session_keys ~w(current_user_uuid mode pubsub_topic frame_ref host_ref)

  @doc """
  Drops the keys the host owns from a client-supplied session override.

  Applied to every `:opened` payload at both ends — by the emitter's
  `open_embed` handler and by `PopupHostLive` before it stamps the
  frame's session — so a crafted button payload cannot open a form as
  another user or point its events at another topic. Server-built
  sessions (`root_view`, `:saved`'s `next`) do not pass through here.
  """
  @spec sanitize_session_overrides(map()) :: map()
  def sanitize_session_overrides(session) when is_map(session),
    do: Map.drop(session, @reserved_session_keys)

  @doc """
  Decodes the `phx-value-session` JSON blob produced by `<.smart_link>`.
  Returns `{:ok, map}` on success, `:error` on malformed JSON.
  """
  @spec decode_session(any()) :: {:ok, map()} | :error
  def decode_session(nil), do: {:ok, %{}}
  def decode_session(""), do: {:ok, %{}}

  def decode_session(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> :error
    end
  end

  def decode_session(map) when is_map(map), do: {:ok, map}
  def decode_session(_), do: :error

  # ─────────────────────────────────────────────────────────────────
  # Emit primitives (internal — drive the helpers above)
  # ─────────────────────────────────────────────────────────────────

  defp emit_opened(socket, lv, session_overrides)
       when is_atom(lv) and is_map(session_overrides) do
    if embeddable_lv?(lv) do
      # `user_uuid` names whose click it was: a host topic is often per
      # RECORD (every viewer of an order shares it), and `PopupHostLive`
      # opens only its own viewer's — as `emit_intent/3` does for steps.
      payload = %{
        lv: lv,
        session: session_overrides,
        frame_ref: socket.assigns[:embed_frame_ref],
        user_uuid: PhoenixKitProjects.Activity.actor_uuid(socket)
      }

      do_broadcast(socket, :opened, payload)
      emit_telemetry(:open, lv: lv, mode: :emit)
    else
      Logger.warning(
        "[phoenix_kit_projects] refusing to emit :opened for #{inspect(lv)} — " <>
          "not in embeddable_lvs/0 whitelist"
      )
    end

    :ok
  end

  @doc """
  Swaps the frame this LV sits in for another LV in the same drawer
  (`PopupHostLive`'s `:swap`): a task's view ⇄ its edit form. Emit mode
  only; the caller handles navigate mode itself.
  """
  @spec emit_swap(Phoenix.LiveView.Socket.t(), module(), map()) :: :ok
  def emit_swap(socket, lv, session) when is_atom(lv) and is_map(session) do
    do_broadcast(socket, :swap, %{
      frame_ref: socket.assigns[:embed_frame_ref],
      lv: lv,
      session: session
    })

    :ok
  end

  @doc """
  Who runs the next step of a task's window, from its session: the uuid of the
  project whose page opened it, `"1"` when the host did not say which page, nil
  when nobody does (the window links to the project's page instead).
  """
  @spec step_intents(map()) :: String.t() | nil
  def step_intents(session) do
    case Map.get(session, "step_intents") do
      on when on in ["1", true] -> "1"
      page when is_binary(page) -> page |> Ecto.UUID.cast() |> cast_or_nil()
      _ -> nil
    end
  end

  defp cast_or_nil({:ok, uuid}), do: uuid
  defp cast_or_nil(:error), do: nil

  @doc """
  For the root of a page a host may lay in a flex item: on a phone what is in
  the page (a strip of tabs that does not wrap) must not widen the item past the
  screen. The page takes the width it is given and asks for none.
  """
  @spec phone_width() :: String.t()
  def phone_width, do: "max-sm:w-0 max-sm:min-w-full"

  @doc "The session of a window opened from this one: the same page runs its steps."
  @spec with_step_intents(map(), Phoenix.LiveView.Socket.t()) :: map()
  def with_step_intents(session, %{assigns: assigns}) do
    case assigns[:step_intents] do
      nil -> session
      page -> Map.put(session, "step_intents", page)
    end
  end

  @doc """
  Asks the page under the drawer to do something it owns — a task's
  "Ready to start", "Done" or "Reopen" opens that page's dialog
  (`ProjectShowLive` listens on its popup topic). The page runs it as its
  own event, under its own gates and permission checks.

  The intent names whose click it was (`user_uuid`): a host's topic is
  often one record's (an order) and shared by everyone who has it open, so
  every viewer's page hears it — and a page acts only on its own viewer's,
  never running one person's click under another's name.

  One viewer may have several pages on the topic too, a sub-project's open over
  its project's. The intent names the project whose page opened the window
  (`page`, nil when the host did not say), and only that page acts.
  """
  @spec emit_intent(Phoenix.LiveView.Socket.t(), String.t(), String.t(), map()) :: :ok
  def emit_intent(socket, event, uuid, extra \\ %{})
      when is_binary(event) and is_binary(uuid) do
    payload = %{
      event: event,
      uuid: uuid,
      user_uuid: PhoenixKitProjects.Activity.actor_uuid(socket),
      page: if(socket.assigns[:step_intents] != "1", do: socket.assigns[:step_intents])
    }

    do_broadcast(socket, :intent, Map.merge(extra, payload))

    :ok
  end

  defp emit_closed(socket) do
    do_broadcast(socket, :closed, %{frame_ref: socket.assigns[:embed_frame_ref]})
    :ok
  end

  defp emit_saved(socket, opts) do
    kind = Keyword.fetch!(opts, :kind)
    record = Keyword.fetch!(opts, :record)
    # Emit only the uuid, never the full Ecto struct: the `:saved` payload
    # rides a host-supplied PubSub topic that a host may relay over the
    # (client-readable, signed-not-encrypted) wire, and a preloaded record
    # (e.g. `assigned_person: [:user]`) would leak user PII. `kind` conveys
    # the type; the host re-fetches by uuid if it needs the record.
    record_ref = %{uuid: record.uuid}
    action = Keyword.get(opts, :action, :update)
    close = Keyword.get(opts, :close, true)
    next = Keyword.get(opts, :next)

    # R5-IM1: `next` only has well-defined semantics when the current
    # frame is also being closed (pop-then-push). `close: false, next:
    # {...}` would silently drop the next at the PopupHost layer —
    # surfacing it loudly here avoids the silent no-op.
    if next != nil and close != true do
      raise ArgumentError,
            "navigate_after_save/3 requires `close: true` when `next:` is set " <>
              "(got close=#{inspect(close)}, next=#{inspect(next)}). " <>
              "The next-frame chain replaces the current frame; stacking a " <>
              "follow-up while keeping the current form open is a separate " <>
              "flow that should emit :opened explicitly."
    end

    payload =
      %{
        kind: kind,
        action: action,
        record: record_ref,
        close: close,
        next: next,
        frame_ref: socket.assigns[:embed_frame_ref]
      }

    do_broadcast(socket, :saved, payload)
    emit_telemetry(:save, kind: kind, action: action, mode: :emit)
    :ok
  end

  # `close: true` signals to PopupHost "this resource is gone — pop the
  # modal frame that was showing it." `close: false` is informational
  # ("a row in my view was deleted; I'm staying open") — the shape
  # `notify_deleted/3` emits. `close: true` is currently reserved
  # vocabulary (own-resource-gone LVs pop via `close_or_navigate/2`).
  defp emit_deleted(socket, kind, uuid, close) do
    payload = %{
      kind: kind,
      uuid: uuid,
      close: close,
      frame_ref: socket.assigns[:embed_frame_ref]
    }

    do_broadcast(socket, :deleted, payload)
    emit_telemetry(:delete, kind: kind, mode: :emit)
    :ok
  end

  @doc """
  Whether an event of a host topic is for the popup host `host_ref`, or for a
  page in it: one person may have the same page open twice, and both hosts hear
  the topic. An event that names no host (the application's own) is for all, and
  so is every event for a page that is in none.
  """
  @spec for_host?(map(), String.t() | nil) :: boolean()
  def for_host?(payload, host_ref),
    do: is_nil(host_ref) or Map.get(payload, :host_ref) in [nil, host_ref]

  defp do_broadcast(socket, event, payload) do
    case socket.assigns[:embed_pubsub_topic] do
      topic when is_binary(topic) and topic != "" ->
        payload = Map.put(payload, :host_ref, socket.assigns[:embed_host_ref])
        ProjectsPubSub.broadcast_embed(topic, event, payload)

      _ ->
        Logger.warning(
          "[phoenix_kit_projects] cannot broadcast #{inspect(event)} — " <>
            "embed_pubsub_topic missing on socket"
        )
    end
  end

  defp emit_telemetry(event, metadata) do
    # Built outside the rescue on purpose: a failure here is a bug in
    # this module's own metadata construction and must crash loudly.
    measurements = %{system_time: System.system_time()}
    metadata = Map.new(metadata)

    try do
      :telemetry.execute([:phoenix_kit_projects, :embed, event], measurements, metadata)
    rescue
      # Host-attached handlers run synchronously inside `execute/3` and
      # may raise anything (including host-defined exception structs).
      # Telemetry is observability, not load-bearing, so a misbehaved
      # host handler must never crash the embed flow — rescue broadly
      # here, but here only, and log the full exception for postmortem.
      e ->
        Logger.warning(
          "[phoenix_kit_projects] telemetry handler raised: " <>
            Exception.format(:error, e, __STACKTRACE__)
        )

        :ok
    end
  end

  @doc """
  The read gate every project page shares: may this viewer open it?

  A regular project resolves through `Authz.can?(…, :view)`. A TEMPLATE
  has no membership rows for that to resolve against, so it falls back to
  module-level access — which is a real check, unlike the blanket
  `project.is_template or …` exemption this replaces. That exemption rested
  on templates being reachable only via the admin route, which stops being
  true the moment these LiveViews are embedded off-router with a
  host-supplied session and no identity.

  A refusal should be shaped exactly like "not found" at the call site:
  existence is itself information.
  """
  @spec template_or_viewable?(map(), term()) :: boolean()
  def template_or_viewable?(%{is_template: true}, scope),
    do: PhoenixKitProjects.Authz.can_use_templates?(scope)

  def template_or_viewable?(project, scope),
    do: PhoenixKitProjects.Authz.can?(scope, project, :view)

  # Accepts absolute paths under the current host (`/admin/...`,
  # `/host/orders/123`). Rejects schemes (`https://...`,
  # `javascript:...`) and protocol-relative URLs (`//evil.example.com/...`).
  # Only called from `navigate_after_save/2` where the outer `case` has
  # already narrowed the value to a non-empty binary — no catch-all
  # clause needed (Dialyzer flagged it as unreachable).
  defp safe_internal_path?(path) when is_binary(path) do
    String.starts_with?(path, "/") and
      not String.starts_with?(path, "//") and
      not String.contains?(path, "://")
  end
end
