defmodule PhoenixKitProjects.Web.PopupHostLive do
  @moduledoc """
  Opinionated wrapper LV that pairs the `<.popup_host>` function
  component with the emit-mode PubSub contract.

  A host app mounts this LV (typically via `live_render`) and gets
  popup-driven UX for free — no host-side `handle_info` subscription,
  no modal-stack state management, no frame-ref bookkeeping.

  ## What it does

  1. Subscribes to a host-supplied PubSub topic on connect.
  2. Optionally renders a "root view" inline (the always-visible LV;
     `OverviewLive` is the typical pick) by passing `session["root_view"]`.
  3. On `{:projects, :opened, ...}` — pushes a frame onto the modal
     stack and renders the target LV inside a `<dialog>` overlay.
  4. On `{:projects, :closed | :saved | :deleted, %{frame_ref: ref}}`
     — pops the top frame iff `ref` matches (race-safe against stale
     events). On `{:projects, :dirty, %{frame_ref: ref, dirty: bool}}`
     — marks that frame non-closeable (Esc / backdrop confirm first)
     while the form holds unsaved input.
  5. Generates a unique `frame_ref` per push and stamps it into the
     child LV's session along with `mode: "emit"` and the host topic,
     so the child's own emits flow back through this LV. A `host_ref` goes
     with them, so that the same person's other tab, a second host on the
     same topic, leaves these windows alone.
  6. Caps stack depth at `session["max_stack_depth"]` (defaults to 5;
     accepts an integer in `1..20`, anything outside that band resets
     to the default) to prevent runaway recursion if a misbehaved LV
     emits `:opened` on every mount.

  ## Session contract

  - `"pubsub_topic"` (required) — PubSub topic string. The host owns
    the topic name; this LV does not invent it (so two embeds on the
    same page can use different topics if needed).
  - `"root_view"` (optional) — `%{"lv" => "Module.Name", "session" =>
    %{...}}`. The always-visible LV. `:lv` is whitelist-validated.
  - `"wrapper_class"` (optional) — outer div class. Defaults to
    `"flex flex-col w-full"`.
  - `"max_stack_depth"` (optional) — positive integer in `1..20`
    overriding the default 5-frame cap. Values outside that band are
    clamped to the default with a logged warning.
  - `"placement"` (optional) — `"center"` (default) or `"end"`: the
    **drawer** — every frame is a full-height sheet sliding in from the
    right edge (core `<.modal placement={:end}>`), the shape for a
    create/edit form opened over the page it belongs to. The admin's
    project page used it for its task forms until the boss's 2026-11-18
    list; it now opens them centred (`"max_width" => "5xl"`).
  - `"max_width"` (optional) — core `<.modal>` `max_width` for every
    frame: `"6xl"` by default for the centered box, `"2xl"` by default
    for the drawer.
  - `"modal_box_class"` (optional) — extra classes on every frame's
    `modal-box` (a host that wants a specific width or padding).
  - `"url_param"` (optional, off by default) — the name of the parameter
    of the HOST page's address that carries the open task (`"task"`,
    `"pk_task"`, …: letters, digits, `_` and `-`, a letter first, at most
    32). Absent, nothing is written to the address and nothing is read
    from it. See "A task in the page's address".

  ## Example: dashboard root view (`OverviewLive`)

  For a dedicated admin page that lists projects/tasks/templates
  with modal-stacked detail views:

      live "/orders/:id/projects", MyApp.OrderProjectsLive

      # ... and in MyApp.OrderProjectsLive's render:
      {Phoenix.Component.live_render(@socket, PhoenixKitProjects.Web.PopupHostLive,
         id: "projects-popup-host",
         session: %{
           "pubsub_topic" => "host:orders:" <> @order_id,
           "root_view" => %{
             "lv" => "PhoenixKitProjects.Web.OverviewLive",
             "session" => %{
               "wrapper_class" => "flex flex-col w-full px-4 py-6 gap-6"
             }
           }
         })}

  ## Example: single project show inside a host record's edit page

  The common host-app shape — a host record (order, ticket, etc.)
  has one linked project and the edit page embeds its detail view:

      {Phoenix.Component.live_render(@socket, PhoenixKitProjects.Web.PopupHostLive,
         id: "embedded-project-host-#\{@host_record.uuid}",
         session: %{
           "pubsub_topic" => "host:foo:" <> @host_record.uuid,
           "root_view" => %{
             "lv" => "PhoenixKitProjects.Web.ProjectShowLive",
             "session" => %{"id" => @host_record.project_uuid}
           },
           "locale" => @locale
         })}

  Whenever the embedded LV (or anything it transitively opens) emits
  `:opened`, this LV renders the target inside a modal on the host's
  existing page. No DOM replacement.

  ## Under a nonce Content-Security-Policy

  A host serving `style-src 'nonce-…'` wraps the session in core's
  `PhoenixKitWeb.CSP.nested_session/1` (or this module's
  `PhoenixKitProjects.Web.CSP.nested_session/1`, which is a no-op on a core
  without it): the nested process has no nonce of its own after the
  connect, so a `<style>` a later patch adds is refused otherwise.

      session: PhoenixKitProjects.Web.CSP.nested_session(%{"pubsub_topic" => …})

  This LV hands the nonce on to every frame it renders.

  ## A task in the page's address

  Only when the host asks for it with `"url_param"` (Max, 2026-10-31:
  "by default, it's off, but they can turn it on, and they can even change
  what … goes into the URL"); the module's own project page asks for
  `"task"`. A task's view or edit form open in a frame puts the task in
  the PAGE's URL — `?task=ACME-12` (the host's name for the parameter),
  the host's own path and other parameters kept —
  so a reload or a shared link opens it again, and the browser's Back
  closes the frame instead of leaving the page (the boss, 2026-10-30, on
  an order page: "he refreshed the page, and the task is closed"). The
  `PkpDrawerUrl` hook owns the address bar: opening pushes one history
  entry, swapping to another task replaces it, closing goes back over it
  (or drops the parameter when the page was loaded with it). A `?task=`
  in the address when the host mounts opens that task (`"pkp_url_task"`),
  read by the hook since an embedded LiveView never sees the host's URL.
  Only that one parameter is ever written.
  """

  use Phoenix.LiveView, layout: false
  use Gettext, backend: PhoenixKitProjects.Gettext

  # The page's CSP nonce, handed over by the parent (`CSP.nested_session/1`):
  # this view is on bare `Phoenix.LiveView`, so core's `on_mount` is not there.
  on_mount(PhoenixKitProjects.Web.CSP)

  import PhoenixKitProjects.Web.Components.PopupHost

  alias PhoenixKitProjects.Projects
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Web.{AssignmentFormLive, AssignmentViewLive, ProjectShowLive}
  alias PhoenixKitProjects.Web.Components.ConfirmAction
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers

  require Logger

  @default_wrapper_class "flex flex-col w-full"
  # Default cap on simultaneously-stacked modal frames. Hosts can
  # override via `session["max_stack_depth"]`; the value is clamped to
  # `1..@absolute_max_stack_depth` so a misconfigured host can't
  # request an unbounded stack and DOS the process by recursing.
  @default_max_stack_depth 5
  @absolute_max_stack_depth 20

  @impl true
  def mount(_params, session, socket) do
    # Restore the locale in this process so anything PopupHost itself
    # renders (flash text, error markers) reads the right language.
    # Same fix as `WebHelpers.maybe_put_locale/1` applied in every
    # embeddable LV — `live_render` spawns a fresh process without the
    # parent's Gettext locale in its dict. See dev_docs/embedding_audit.md.
    WebHelpers.maybe_put_locale(session)

    topic =
      case Map.get(session, "pubsub_topic") do
        s when is_binary(s) and s != "" ->
          s

        _ ->
          raise ArgumentError,
                "PopupHostLive requires session[\"pubsub_topic\"] to be a non-empty string"
      end

    wrapper_class = Map.get(session, "wrapper_class", @default_wrapper_class)
    host_locale = Map.get(session, "locale")
    # The host's authenticated user uuid, forwarded into every child
    # session so embedded LVs can reconstruct the scope across the
    # `live_render` boundary (see `WebHelpers.assign_embed_user/2`).
    host_current_user_uuid = Map.get(session, "current_user_uuid")
    max_stack_depth = decode_max_stack_depth(Map.get(session, "max_stack_depth"))
    modal_box_class = Map.get(session, "modal_box_class")
    placement = decode_placement(Map.get(session, "placement"))
    max_width = decode_max_width(Map.get(session, "max_width"), placement)
    url_param = decode_url_param(Map.get(session, "url_param"))

    # Which host this is on its topic: the same page open in two tabs is two
    # hosts, and each has its own windows (`WebHelpers.for_host?/2`). Views in it
    # get it with their session, which a new mount of the host makes anew.
    host_ref = Base.url_encode64(:crypto.strong_rand_bytes(9))

    if connected?(socket) do
      ProjectsPubSub.subscribe(topic)
      open_first(Map.get(session, "open"))
    end

    root_view =
      session
      |> Map.get("root_view")
      |> decode_root_view(topic, host_locale, host_current_user_uuid)
      |> put_host_ref(host_ref)

    {:ok,
     assign(socket,
       host_topic: topic,
       host_ref: host_ref,
       host_locale: host_locale,
       host_current_user_uuid: host_current_user_uuid,
       wrapper_class: wrapper_class,
       max_stack_depth: max_stack_depth,
       modal_box_class: modal_box_class,
       placement: placement,
       max_width: max_width,
       url_param: url_param,
       modal_stack: [],
       root_view: root_view
     )}
  end

  defp put_host_ref(%{session: session} = root_view, host_ref),
    do: %{root_view | session: Map.put(session, "host_ref", host_ref)}

  defp put_host_ref(nil, _host_ref), do: nil

  # The host's name for the address parameter, or nil (off). A plain name,
  # so it can sit in a query string and a data attribute as it is.
  defp decode_url_param(name) when is_binary(name) do
    if Regex.match?(~r/\A[A-Za-z][A-Za-z0-9_-]{0,31}\z/, name), do: name
  end

  defp decode_url_param(_), do: nil

  defp decode_placement("end"), do: :end
  defp decode_placement(_), do: :center

  @max_widths ~w(sm md lg xl 2xl 3xl 4xl 5xl 6xl 7xl full)

  defp decode_max_width(w, _placement) when w in @max_widths, do: w
  defp decode_max_width(_, :end), do: "2xl"
  defp decode_max_width(_, :center), do: "6xl"

  # Validate the host-supplied stack-depth cap. Anything outside the
  # `1..@absolute_max_stack_depth` band is treated as a misconfiguration
  # and silently clamped (with a warning) — the cap exists to prevent
  # runaway recursion on bugged LVs that emit `:opened` from every mount,
  # so we'd rather render with a sane default than honor a zero/negative
  # value that disables stacking entirely or an absurd value that lets
  # the process pile up memory.
  defp decode_max_stack_depth(nil), do: @default_max_stack_depth

  defp decode_max_stack_depth(n) when is_integer(n) and n >= 1 and n <= @absolute_max_stack_depth,
    do: n

  defp decode_max_stack_depth(other) do
    Logger.warning(
      "[PopupHostLive] invalid session[\"max_stack_depth\"]=#{inspect(other)} — " <>
        "must be 1..#{@absolute_max_stack_depth}; clamping to default " <>
        "#{@default_max_stack_depth}"
    )

    @default_max_stack_depth
  end

  defp decode_root_view(nil, _topic, _locale, _current_user_uuid), do: nil

  defp decode_root_view(%{"lv" => lv_str} = config, topic, locale, current_user_uuid) do
    with {:ok, lv} <- WebHelpers.decode_embeddable_lv(lv_str),
         {:ok, session} <- WebHelpers.decode_session(Map.get(config, "session")) do
      child_session =
        session
        |> Map.put("mode", "emit")
        |> Map.put("pubsub_topic", topic)
        # No wrapper forced on the root view: it sits in the host's own
        # page, which already frames it, and each view's own default is
        # the tight one. The `py-6 gap-6` this used to put here was the
        # gap the boss saw above a project on the order page (2026-10-30).
        |> maybe_put_locale_key(locale)
        |> maybe_put_current_user_uuid(current_user_uuid)

      %{
        lv: lv,
        session: child_session,
        # Suffix the topic so two `PopupHostLive` instances on the same
        # page (e.g. two order panels both rendering `OverviewLive` as
        # root_view) don't collide on `live_render` child IDs. Phoenix
        # LV requires unique IDs per logical embed; duplicates break
        # client-side targeting and patching. The topic is host-supplied
        # and unique per host instance, so it's a stable disambiguator.
        id: "embed-root-" <> lv_slug(lv) <> "-" <> topic_suffix(topic)
      }
    else
      _ ->
        Logger.warning("[PopupHostLive] invalid root_view session config: #{inspect(config)}")

        nil
    end
  end

  defp decode_root_view(other, _topic, _locale, _current_user_uuid) do
    Logger.warning(
      ~s([PopupHostLive] root_view must be a map with "lv" and "session" keys, got #{inspect(other)})
    )

    nil
  end

  # Threads the host's `session["locale"]` into the child LV's session
  # so it survives the `live_render` process boundary. Without this,
  # every modal frame's child mount falls back to backend default
  # English regardless of what locale the host page is running.
  defp maybe_put_locale_key(session, locale)
       when is_binary(locale) and locale != "" do
    Map.put_new(session, "locale", locale)
  end

  defp maybe_put_locale_key(session, _), do: session

  # Threads the host's authenticated user uuid into the child LV's session
  # so embedded LVs can reconstruct the current user across the
  # `live_render` boundary (the `:phoenix_kit_ensure_admin` on_mount hook
  # doesn't run for them). `put_new` so a SERVER-built child session that
  # already carries an explicit uuid (`root_view`, `:saved`'s `next`)
  # wins; a client-supplied `:opened` session has had the key stripped
  # before it gets here. See `WebHelpers.assign_embed_user/2`.
  defp maybe_put_current_user_uuid(session, uuid)
       when is_binary(uuid) and uuid != "" do
    Map.put_new(session, "current_user_uuid", uuid)
  end

  defp maybe_put_current_user_uuid(session, _), do: session

  defp lv_slug(mod) when is_atom(mod) do
    mod
    |> Atom.to_string()
    |> String.split(".")
    |> List.last()
    |> Macro.underscore()
  end

  # Short, deterministic, DOM-safe suffix derived from the host topic.
  # `Base.url_encode64/2` on a SHA-256 hash gives us a value that's safe
  # to embed in an HTML id regardless of what characters the host put in
  # their topic name.
  defp topic_suffix(topic) when is_binary(topic) do
    :crypto.hash(:sha256, topic)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 12)
  end

  # `session["open"]` (`%{"lv" => module name, "session" => map}`): a frame
  # to open as soon as the host is up - a page reached through a link to
  # one record opens that record. Goes through the same `:opened` message
  # a click sends, so the whitelist and the sanitizing apply unchanged.
  defp open_first(%{"lv" => lv, "session" => %{} = child_session}) when is_binary(lv) do
    send(
      self(),
      {:projects, :opened,
       %{lv: String.to_existing_atom(lv), session: child_session, frame_ref: nil}}
    )
  rescue
    ArgumentError -> :ok
  end

  defp open_first(_), do: :ok

  # From a view in another host on this topic: the same person's other tab.
  @impl true
  def handle_info({:projects, _event, %{host_ref: ref}}, %{assigns: %{host_ref: own}} = socket)
      when is_binary(ref) and ref != own,
      do: {:noreply, socket}

  def handle_info({:projects, :opened, %{lv: lv, session: child_session} = payload}, socket)
      when is_atom(lv) and is_map(child_session) do
    emitter_ref = Map.get(payload, :frame_ref)

    cond do
      length(socket.assigns.modal_stack) >= socket.assigns.max_stack_depth ->
        Logger.warning(
          "[PopupHostLive] modal stack depth (#{socket.assigns.max_stack_depth}) exceeded — " <>
            "refusing to push #{inspect(lv)}"
        )

        {:noreply, socket}

      not WebHelpers.embeddable_lv?(lv) ->
        Logger.warning("[PopupHostLive] refused :opened for non-embeddable LV #{inspect(lv)}")

        {:noreply, socket}

      not own_viewer?(socket, payload) ->
        # Another viewer's click on a topic this host shares with them (a
        # per-record host topic): their drawer, not this page's.
        {:noreply, socket}

      not stale_safe_opener?(socket, emitter_ref) ->
        # The event's `frame_ref` doesn't match the current top of the
        # stack (nil = root view). A non-top emitter means the source
        # frame was popped before we processed this — i.e. stale event,
        # double-click race, or adversarial broadcast. Drop instead of
        # opening a child that the user wouldn't expect.
        Logger.debug(
          "[PopupHostLive] dropping stale :opened from frame_ref=#{inspect(emitter_ref)}; " <>
            "current top=#{inspect(current_top_ref(socket))}"
        )

        {:noreply, socket}

      true ->
        # The payload's session is whatever the button carried — never
        # let it name the user or re-route the frame (defense in depth:
        # the emitter strips the same keys).
        {:noreply, push_frame(socket, lv, WebHelpers.sanitize_session_overrides(child_session))}
    end
  end

  # Malformed `:opened` message (missing/bad shape). Drops + logs instead
  # of crashing — adversarial or stale broadcasts must not take down the
  # popup host.
  def handle_info({:projects, :opened, payload}, socket) do
    Logger.warning("[PopupHostLive] dropping malformed :opened payload: #{inspect(payload)}")

    {:noreply, socket}
  end

  # A form inside a frame reports whether it holds unsaved edits. While it
  # does, the frame's dialog ignores Esc and the backdrop (`closeable:
  # false`): a stray click must never eat a typed description — the
  # form's own Cancel (which confirms) is the way out. Clean again ⇒
  # closeable again. Stale refs (a popped frame) are ignored.
  def handle_info({:projects, :dirty, %{frame_ref: ref, dirty: dirty?}}, socket)
      when is_boolean(dirty?) do
    stack =
      Enum.map(socket.assigns.modal_stack, fn
        %{frame_ref: ^ref} = frame -> Map.put(frame, :closeable, not dirty?)
        frame -> frame
      end)

    {:noreply, assign(socket, modal_stack: stack)}
  end

  def handle_info({:projects, :closed, %{frame_ref: ref}}, socket) do
    {:noreply, pop_if_top_matches(socket, ref)}
  end

  # `:saved` and `:deleted` carry `close: bool` so the emitter controls
  # whether the modal frame should pop. Form-LV saves default to
  # `close: true` (form is terminal; modal closes). List-LV row-delete
  # via `notify_deleted/3` emits `close: false` — the list stays open
  # showing the post-delete state. (An LV whose own resource is gone
  # pops through `close_or_navigate/2` / `:closed` instead; `close:
  # true` deletes are reserved vocabulary.)
  #
  # `:saved` additionally carries `next: {lv, session} | nil` for the
  # create-then-edit / create-then-show flow: pop the current frame,
  # push a new frame for `next` so the user lands on the follow-up
  # screen automatically (mirrors navigate mode's `push_navigate(to:
  # edit_path)`).
  def handle_info(
        {:projects, :saved, %{frame_ref: ref, close: true, next: {next_lv, next_session}}},
        socket
      )
      when is_atom(next_lv) and is_map(next_session) do
    cond do
      # R5-BH: a stale/adversarial :saved with the wrong `frame_ref`
      # used to leave the stack intact (pop is a no-op) AND still push
      # `next`. Now the pop and the push are both gated on the
      # frame_ref matching the top — otherwise drop the whole event.
      current_top_ref(socket) != ref ->
        Logger.debug(
          "[PopupHostLive] dropping stale :saved.next from frame_ref=#{inspect(ref)}; " <>
            "current top=#{inspect(current_top_ref(socket))}"
        )

        {:noreply, socket}

      not WebHelpers.embeddable_lv?(next_lv) ->
        Logger.warning(
          "[PopupHostLive] :saved.next references non-embeddable LV #{inspect(next_lv)}; " <>
            "popping current frame, not pushing next"
        )

        {:noreply, pop_top(socket)}

      true ->
        socket = pop_top(socket)

        if length(socket.assigns.modal_stack) < socket.assigns.max_stack_depth do
          {:noreply, push_frame(socket, next_lv, next_session)}
        else
          Logger.warning(
            "[PopupHostLive] modal stack depth (#{socket.assigns.max_stack_depth}) exceeded after pop — " <>
              "refusing to push :saved.next #{inspect(next_lv)}"
          )

          {:noreply, socket}
        end
    end
  end

  def handle_info({:projects, :saved, %{frame_ref: ref, close: true}}, socket) do
    {:noreply, pop_if_top_matches(socket, ref)}
  end

  # `:swap` — the top frame becomes another view in the same drawer: a
  # task's view ⇄ its edit form, a view following a connection to the
  # next task. Pop and push in one step, under the same guards as
  # `:saved`'s `next`: only the top frame may swap itself, and only into
  # an embeddable LV, with the session sanitized like an `:opened`.
  def handle_info({:projects, :swap, %{frame_ref: ref, lv: lv, session: child_session}}, socket)
      when is_atom(lv) and is_map(child_session) do
    cond do
      current_top_ref(socket) != ref ->
        Logger.debug("[PopupHostLive] dropping stale :swap from frame_ref=#{inspect(ref)}")
        {:noreply, socket}

      not WebHelpers.embeddable_lv?(lv) ->
        Logger.warning("[PopupHostLive] refused :swap into non-embeddable LV #{inspect(lv)}")
        {:noreply, socket}

      true ->
        {:noreply,
         socket
         |> pop_top()
         |> push_frame(lv, WebHelpers.sanitize_session_overrides(child_session))}
    end
  end

  def handle_info({:projects, :saved, _payload}, socket) do
    {:noreply, socket}
  end

  # The record is gone, so its frame goes wherever it sits in the stack: a
  # covered frame left behind would show the deleted task again once the
  # frame above it closes (codex).
  def handle_info({:projects, :deleted, %{frame_ref: ref, close: true}}, socket) do
    stack = socket.assigns.modal_stack

    case List.last(stack) do
      %{frame_ref: ^ref} ->
        {:noreply, pop_top(socket)}

      _ ->
        {:noreply, assign(socket, modal_stack: Enum.reject(stack, &(&1.frame_ref == ref)))}
    end
  end

  def handle_info({:projects, :deleted, _payload}, socket) do
    {:noreply, socket}
  end

  # Content-broadcast events (`:project_updated` etc.) on the host topic
  # are ignored here — they're meant for the host's own subscribers, not
  # for modal-stack management. Catch-all keeps the LV alive across any
  # unexpected message, logging at :debug per the module convention so a
  # future unhandled message shape leaves a breadcrumb.
  def handle_info(msg, socket) do
    Logger.debug("[PopupHostLive] unexpected handle_info: #{inspect(msg)}")
    {:noreply, socket}
  end

  @impl true
  # A frame's ✕ while its form holds unsaved changes asks first, in this
  # host's own dialog (`PopupHost` puts it behind `ConfirmAction`); only
  # the close may be put behind it.
  def handle_event("request_confirm", params, socket),
    do: {:noreply, ConfirmAction.request(socket, params, ~w(close_top_modal))}

  def handle_event("confirm_action_cancel", _params, socket),
    do: {:noreply, ConfirmAction.clear(socket)}

  def handle_event("confirm_action_ok", _params, socket) do
    case ConfirmAction.take(socket) do
      {%{event: "close_top_modal", params: params}, socket} ->
        close_top(socket, params, :confirmed)

      {%{event: "pkp_url_discard"}, socket} ->
        {:noreply, close_task_frames(socket)}

      # Back to a task lower in the stack, past frames with unsaved changes.
      {%{event: "pkp_url_back_to", params: %{"task" => ref}}, socket} ->
        stack = socket.assigns.modal_stack

        case Enum.find_index(stack, &(&1[:task_ref] == ref)) do
          i when is_integer(i) -> {:noreply, assign(socket, modal_stack: Enum.take(stack, i + 1))}
          nil -> {:noreply, socket}
        end

      {_none, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event("close_top_modal", params, socket), do: close_top(socket, params, :direct)

  # The address bar's `?task=` (`PkpDrawerUrl`): "" — Back went over the
  # entry the frame pushed, so the task's frames close (and whatever was
  # opened over them); a ref — a reload or a link: that task's view opens,
  # unless it is already the one on top.
  # Off (no `"url_param"`): the address is not this host's to read.
  def handle_event("pkp_url_task", _params, %{assigns: %{url_param: nil}} = socket),
    do: {:noreply, socket}

  # Back over a frame whose form holds unsaved changes asks first, as its ✕
  # does (the boss, 2026-11-19: Back dropped held changes silently). The
  # address gets its entry back at once, so it still names the open task
  # while the question is up; "Discard" closes the frames like a clean Back.
  def handle_event("pkp_url_task", %{"task" => ""}, socket) do
    if task_frames_dirty?(socket.assigns.modal_stack) do
      socket =
        ConfirmAction.request(
          socket,
          %{
            "event" => "pkp_url_discard",
            "title" => gettext("Close without saving?"),
            "message" => gettext("What you changed since the last save is lost."),
            "confirm" => gettext("Discard")
          },
          ~w(pkp_url_discard)
        )

      {:noreply,
       push_event(socket, "pkp_url_restore", %{task: top_task_ref(socket.assigns.modal_stack)})}
    else
      {:noreply, close_task_frames(socket)}
    end
  end

  # The address may name the task another way than the frame does (its
  # uuid, a former project key): the TASK is compared, not the spelling, so
  # a link the page already opened is not opened a second time on top.
  def handle_event("pkp_url_task", %{"task" => ref}, socket) when is_binary(ref) do
    stack = socket.assigns.modal_stack

    with false <- top_task_ref(stack) == ref,
         %Assignment{} = a <- url_task(ref),
         task_ref = Assignment.row_ref(a) || a.uuid,
         false <- top_task_ref(stack) == task_ref do
      case Enum.find_index(stack, &(&1[:task_ref] in [ref, task_ref])) do
        # Already open lower down (Back from a task opened over it): show
        # that frame again instead of stacking a second copy of the task,
        # whose thread would repeat every DOM id. Frames holding unsaved
        # changes are never dropped this way.
        i when is_integer(i) ->
          above = Enum.drop(stack, i + 1)

          # Unsaved changes above it: ask first, as Back to no task does, and
          # give the address its entry back meanwhile, so it never names a
          # task the drawer is not showing (codex).
          if Enum.any?(above, &(&1[:closeable] == false)) do
            socket =
              ConfirmAction.request(
                socket,
                %{
                  "event" => "pkp_url_back_to",
                  "task" => task_ref,
                  "title" => gettext("Close without saving?"),
                  "message" => gettext("What you changed since the last save is lost."),
                  "confirm" => gettext("Discard")
                },
                ~w(pkp_url_back_to)
              )

            {:noreply, push_event(socket, "pkp_url_restore", %{task: top_task_ref(stack)})}
          else
            {:noreply, assign(socket, modal_stack: Enum.take(stack, i + 1))}
          end

        nil ->
          if length(stack) < socket.assigns.max_stack_depth,
            do: {:noreply, push_frame(socket, AssignmentViewLive, task_view(socket, a))},
            else: {:noreply, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  # After a reconnect the stack is rebuilt from the session only (a task in
  # the address); the browser hands back the frames that were open. Taken
  # only while nothing is open, each through the same checks an `:opened`
  # passes: an embeddable LV, a session stripped of the host's own keys,
  # the depth cap.
  def handle_event("pkp_restore_stack", %{"frames" => frames} = params, socket)
      when is_list(frames) do
    if restorable?(socket, frames, params["typed"] == true) and
         length(frames) <= socket.assigns.max_stack_depth do
      restored =
        Enum.reduce_while(frames, assign(socket, modal_stack: []), fn token, acc ->
          case verify_frame(acc, token) do
            {:ok, {lv, session}} -> {:cont, push_frame(acc, lv, session, token)}
            :error -> {:halt, socket}
          end
        end)

      {:noreply, restored}
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # A kept stack is handed back over nothing, or over the one task view the
  # address reopened on the rejoin when the kept stack starts on that same
  # task: opening a task puts it in the address, so after every reconnect
  # that view came back first and the frames that were open (an edit form
  # with what was typed) were never restored (found 2026-11-26 checking the
  # panel's restore fix in the browser). The view alone goes back only when the
  # browser says something was typed in it (a comment).
  defp restorable?(socket, frames, typed?) do
    case socket.assigns.modal_stack do
      [] ->
        true

      [%{lv: AssignmentViewLive, task_ref: ref}] when is_binary(ref) ->
        with [first | _] <- frames,
             {:ok, {lv, session}} <- verify_frame(socket, first) do
          frame_task_ref(lv, session) == ref and
            (lv != AssignmentViewLive or length(frames) > 1 or typed?)
        else
          _ -> false
        end

      _ ->
        false
    end
  end

  # Only reopen frames this host actually issued to this viewer.
  defp verify_frame(socket, token) when is_binary(token) do
    with {:ok, {owner, lv, session}} <-
           Phoenix.Token.verify(socket, "projects popup frame", token, max_age: 86_400),
         true <- owner == frame_owner(socket) and WebHelpers.embeddable_lv?(lv) do
      {:ok, {lv, session}}
    else
      _ -> :error
    end
  end

  defp verify_frame(_socket, _token), do: :error

  defp frame_owner(socket), do: {socket.assigns.host_topic, socket.assigns.host_current_user_uuid}

  # A frame holding unsaved edits closes only through its ✕'s confirmation
  # (`:confirmed`): Esc and the backdrop are ignored on it in the browser,
  # and a bare `close_top_modal` for it is refused here too (codex).
  defp close_top(socket, params, how) do
    # Backdrop click + ESC keypress both fire `close_top_modal`. Each
    # element passes `phx-value-frame-ref={frame.frame_ref}` so the
    # handler can route through `pop_if_top_matches/2` — guards against
    # a race where the user clicks a lower frame's backdrop or where ESC
    # somehow fires for a non-top frame. ESC binding only attaches to
    # the topmost dialog (see popup_host.ex), so the ESC path almost
    # always matches; the frame-ref check is the belt-and-suspenders.
    case normalize_frame_ref(Map.get(params, "frame-ref")) do
      ref when is_integer(ref) ->
        if how == :direct and dirty_top?(socket, ref),
          do: {:noreply, socket},
          else: {:noreply, pop_if_top_matches(socket, ref)}

      nil ->
        # The component always emits `phx-value-frame-ref` (see
        # popup_host.ex backdrop button + ESC binding). Missing or
        # malformed value here means the event is stale (frame already
        # popped) or adversarial. Treat as no-op rather than blindly
        # popping the current top — otherwise a delayed event could
        # close the wrong modal.
        Logger.debug(
          "[PopupHostLive] dropping close_top_modal without valid frame-ref " <>
            "(params=#{inspect(params)})"
        )

        {:noreply, socket}
    end
  end

  # A ref from the address bar, as any link names a task: `ACME-12` or a
  # uuid. Who may see it is the view's own check when it mounts.
  defp url_task(ref) when byte_size(ref) <= 80, do: Projects.get_assignment(ref)
  defp url_task(_ref), do: nil

  # The session the page's own rows open a view with — under a project
  # page that runs the view's next steps, its `step_intents`.
  # Only a task of THAT page's project: the page re-scopes a step to its own
  # project, so a task of another one (an address naming it) was offered
  # step buttons that did nothing while the drawer closed as if they ran.
  defp task_view(socket, %Assignment{} = a) do
    case socket.assigns.root_view do
      %{lv: ProjectShowLive, session: %{"id" => id}} = _root ->
        if root_project_uuid(id) == a.project_uuid,
          do: ProjectShowLive.view_session(%{project_uuid: a.project_uuid, uuid: a.uuid}),
          else: %{"project_id" => a.project_uuid, "id" => a.uuid}

      _ ->
        %{"project_id" => a.project_uuid, "id" => a.uuid}
    end
  end

  # The root page's `"id"` may be a key or a uuid.
  defp root_project_uuid(id) when is_binary(id) do
    case Projects.get_project(id) do
      %{uuid: uuid} -> uuid
      _ -> nil
    end
  end

  defp root_project_uuid(_), do: nil

  # Every frame from the lowest one showing a task up.
  defp close_task_frames(socket) do
    stack = socket.assigns.modal_stack

    case Enum.find_index(stack, &is_binary(&1[:task_ref])) do
      nil -> socket
      i -> assign(socket, modal_stack: Enum.take(stack, i))
    end
  end

  # Whether a frame Back would close (from the lowest task frame up) holds
  # unsaved changes (`closeable: false`, set by the form's dirty notice).
  defp task_frames_dirty?(stack) do
    case Enum.find_index(stack, &is_binary(&1[:task_ref])) do
      nil -> false
      i -> stack |> Enum.drop(i) |> Enum.any?(&(Map.get(&1, :closeable, true) == false))
    end
  end

  # The ref the address bar shows: the topmost frame showing a task.
  defp top_task_ref(stack) do
    stack |> Enum.reverse() |> Enum.find_value(& &1[:task_ref])
  end

  # A task's view, or its edit form: the task's `KEY-number` (its uuid
  # when it has none). Anything else — a new task, a project form — none.
  defp frame_task_ref(AssignmentFormLive, %{"live_action" => "edit", "id" => id}),
    do: task_ref_of(id)

  defp frame_task_ref(AssignmentViewLive, %{"id" => id}), do: task_ref_of(id)
  defp frame_task_ref(_lv, _session), do: nil

  defp task_ref_of(id) when is_binary(id) do
    case Projects.get_assignment(id) do
      %Assignment{} = a -> Assignment.row_ref(a) || a.uuid
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp task_ref_of(_id), do: nil

  # Tolerant decode — `phx-value-frame-ref` arrives as a string from the
  # DOM. Garbage values (adversarial or pre-stamp) degrade to nil so the
  # handler falls back to `pop_top/1` instead of crashing.
  defp normalize_frame_ref(ref) when is_integer(ref), do: ref

  defp normalize_frame_ref(ref) when is_binary(ref) do
    case Integer.parse(ref) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp normalize_frame_ref(_), do: nil

  # daisyUI `modal-box` already constrains horizontal real-estate (default
  # `w-11/12 max-w-6xl`); form LVs whose standalone default is
  # `mx-auto max-w-xl` would otherwise stack a second 576px cap on top,
  # leaving most of the modal empty. Stamp a full-width wrapper for
  # children unless the host explicitly passed one.
  # Compact (the boss, 2026-10-31): the box's own padding is the margin;
  # the wrapper adds none above the header.
  # `@container`: the task view lays its details beside the discussion on a
  # wide frame (`@2xl:` variants); without a container they never matched.
  @child_wrapper_class "@container flex flex-col w-full px-1 pb-1 gap-3"

  defp push_frame(socket, lv, child_session, token \\ nil) do
    frame_ref = System.unique_integer([:positive, :monotonic])

    stamped_session =
      child_session
      |> Map.put("mode", "emit")
      |> Map.put("pubsub_topic", socket.assigns.host_topic)
      |> Map.put("frame_ref", frame_ref)
      |> Map.put("host_ref", socket.assigns.host_ref)
      |> Map.put_new("wrapper_class", @child_wrapper_class)
      |> maybe_put_locale_key(socket.assigns[:host_locale])
      |> maybe_put_current_user_uuid(socket.assigns[:host_current_user_uuid])

    frame = %{
      frame_ref: frame_ref,
      lv: lv,
      session: stamped_session,
      # What opened it, before the host's own keys were stamped: what the
      # browser hands back to restore the frame after a reconnect.
      restore_token:
        token ||
          Phoenix.Token.sign(
            socket,
            "projects popup frame",
            {frame_owner(socket), lv, child_session}
          ),
      id: "embed-#{frame_ref}-#{lv_slug(lv)}",
      task_ref: frame_task_ref(lv, child_session)
    }

    assign(socket, modal_stack: socket.assigns.modal_stack ++ [frame])
  end

  defp dirty_top?(socket, frame_ref) do
    match?(%{frame_ref: ^frame_ref, closeable: false}, List.last(socket.assigns.modal_stack))
  end

  defp pop_if_top_matches(socket, frame_ref) do
    case List.last(socket.assigns.modal_stack) do
      %{frame_ref: ^frame_ref} -> pop_top(socket)
      _ -> socket
    end
  end

  # Returns true iff the emitter's frame_ref is the rightful current
  # opener: either `nil` (root view) when the stack is empty, or matches
  # the top frame's ref. Anything else is stale — drop the event.
  defp stale_safe_opener?(socket, emitter_ref) do
    case current_top_ref(socket) do
      ^emitter_ref -> true
      _ -> false
    end
  end

  # An `:opened` from this module's own emitters names its viewer
  # (`user_uuid`); one without (the host app's own, `session["open"]`) is
  # the host's. A host with no viewer (anonymous embed) cannot tell
  # viewers apart and takes them all, as before.
  defp own_viewer?(socket, payload) do
    case Map.fetch(payload, :user_uuid) do
      :error -> true
      {:ok, uuid} -> socket.assigns.host_current_user_uuid in [nil, uuid]
    end
  end

  defp current_top_ref(socket) do
    case List.last(socket.assigns.modal_stack) do
      %{frame_ref: ref} -> ref
      _ -> nil
    end
  end

  defp pop_top(socket) do
    new_stack = Enum.drop(socket.assigns.modal_stack, -1)
    assign(socket, modal_stack: new_stack)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.popup_host
      modal_stack={@modal_stack}
      on_close="close_top_modal"
      class={@wrapper_class}
      placement={@placement}
      max_width={@max_width}
      modal_box_class={@modal_box_class}
    >
      <%= if @root_view do %>
        {Phoenix.Component.live_render(@socket, @root_view.lv,
          id: @root_view.id,
          session: PhoenixKitProjects.Web.CSP.nested_session(@root_view.session)
        )}
      <% end %>

      <:frame :let={frame}>
        {Phoenix.Component.live_render(@socket, frame.lv,
          id: frame.id,
          session: PhoenixKitProjects.Web.CSP.nested_session(frame.session)
        )}
      </:frame>
    </.popup_host>
    <ConfirmAction.confirm_action_modal confirm={assigns[:confirm_action]} />
    <%!-- What is open, for the browser to hand back after a dropped
         connection (`PkpKeepStack`, Max 2026-11-25: the popup closed when
         his internet flickered, and what he had typed was gone). --%>
    <div
      id={"pkp-keep-stack-#{topic_suffix(@host_topic)}"}
      phx-hook="PkpKeepStack"
      data-frames={Jason.encode!(Enum.map(@modal_stack, & &1.restore_token))}
      hidden
    >
    </div>
    <%!-- The open task in the page's address (`PkpDrawerUrl`), only
         when the host named the parameter. --%>
    <div
      :if={@url_param}
      id={"pkp-drawer-url-#{topic_suffix(@host_topic)}"}
      phx-hook="PkpDrawerUrl"
      data-param={@url_param}
      data-task={top_task_ref(@modal_stack) || ""}
      hidden
    >
    </div>
    """
  end
end
