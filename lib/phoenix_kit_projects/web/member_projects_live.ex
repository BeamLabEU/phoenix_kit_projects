defmodule PhoenixKitProjects.Web.MemberProjectsLive do
  @moduledoc """
  The member-facing projects surface — **My Projects** on the user
  dashboard (`/dashboard/projects`), the non-admin doorway into the hub.

  Registered via `user_dashboard_tabs/0` with a `live_view`, so core's
  authenticated route table generates the route (no admin permission
  involved — the page runs in the `:phoenix_kit_authenticated`
  live_session like My Orders / My Tickets).

  ## What this page gates, and what it does not

  This page decides which project opens: it lists the viewer's own
  (`Members.listed_projects/1`: memberships, what their teams, departments
  or site roles grant, and the trees they have a task in), and `?open=`
  resolves against that list or a block inside one of its entries — a
  foreign uuid simply doesn't open.

  It is not the boundary for what happens inside. The embedded project page
  can open any page on the embeddable list, with a session its client can
  edit (only the identity and routing keys are the host's). So every
  embeddable page asks its own rights, at mount and at each event, of the
  viewer's scope (`Authz`): what a page lists or writes must be refused
  there, not here.

  ## My steps

  Without `?open=` the page starts with what the viewer has to do
  (`MySteps`), read from the same list of projects, so it never names one
  the page would not open. It follows the changes in those projects and the
  ones above them (`MySteps.around/1`), and what can put another project on
  the list, one reload for a burst. The rest of the module's changes are
  passed over: every open page hears them all.

  A Done the viewer pressed on a project a moment ago (`QuickDone`) reads as
  held here, with its Undo, and what became of it is said here: a refusal
  stays until it is closed, the step is pressed again or a project is opened.
  The page of the step's project says it itself while it is open.

  ## The bell

  Core's notifications bell stands in the top row, with the list and with an
  open project: core draws it in the admin header only, which a person without
  the admin area never sees.

  ## Opening a project

  `?open=<uuid>` (patch, deep-linkable) swaps the list for the full
  project page: `PopupHostLive` with `ProjectShowLive` as the root view,
  so everything the project page opens (task forms, gantt, calendar)
  stacks in modals via the emit contract — no admin routes touched.

  The project closes when the viewer may not view it any more: the page goes
  back to the list and says so there. Only `:view` is asked: an archived
  project stays open, as it is on its own page.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitWeb.LayoutHelpers, only: [dashboard_assigns: 1]

  import PhoenixKitProjects.Web.Components.AssignmentStatusBadge,
    only: [assignment_status_badge: 1]

  import PhoenixKitProjects.Web.Components.PageHeader, only: [page_header: 1]
  import PhoenixKitProjects.Web.Components.TaskTimes, only: [deadline_chip: 1]
  import PhoenixKitProjects.Web.HeldDone, only: [held_done: 1]

  alias PhoenixKit.Notifications
  alias PhoenixKit.Utils.Routes

  alias PhoenixKitProjects.{
    AssigneeAccess,
    Authz,
    L10n,
    Members,
    MySteps,
    Paths,
    Projects,
    QuickDone
  }

  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.{Assignment, Project}
  alias PhoenixKitProjects.Web.{Crumbs, HeldDone, PopupHostLive}
  alias PhoenixKitWeb.Users.Auth

  # One act is several messages: those that come in this time share a reload.
  @reload_pause_ms 400

  # What can put a project on the list (`Members.listed_projects/1`) wherever
  # it is: a new one, a seat, a grant, who may see it, the archive, the flag.
  # Being put on a task is asked of the task (`lists_more?/3`).
  @listing_events [
    :project_created,
    :project_updated,
    :project_unarchived,
    :project_members_changed,
    :project_grants_changed,
    :project_features_changed,
    :project_modules_changed
  ]

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:phoenix_kit_current_user]
    PhoenixKitProjects.L10n.put_viewer_zone(user)

    if user && connected?(socket) do
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_all())
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_done(user.uuid))
    end

    {:ok,
     assign(socket,
       page_title: gettext("My Projects"),
       current_user: user,
       # Read in `handle_params/3`, which always follows.
       memberships: [],
       my_steps: MySteps.empty(),
       around: nil,
       waiting_open: false,
       reload: nil,
       open: nil,
       held: MapSet.new(),
       held_watch: nil,
       said: nil,
       refused: []
     )}
  end

  # The module switched off closes this page with every other surface (the
  # API answers 503, the portal and the admin pages close): core builds the
  # route from `user_dashboard_tabs/0` at compile time and asks nothing at
  # mount, so the page asks itself — on mount, on every navigation and when
  # the list is read anew, like the membership read it sits in front of. No
  # projects means nothing lists and `?open=` resolves to nothing.
  defp accessible(%{uuid: uuid}) do
    if PhoenixKitProjects.enabled?(), do: Members.listed_projects(uuid), else: []
  end

  defp accessible(_user), do: []

  @impl true
  def handle_params(params, uri, socket) do
    # Re-query on EVERY navigation (final panel find): the mount-time list
    # goes stale, and a member revoked mid-session must not keep opening
    # the project from the cached assign. This is the authorization
    # boundary — it reads the DB, not memory.
    user = socket.assigns.current_user
    memberships = accessible(user)
    socket = assign(socket, :memberships, memberships)

    open =
      case params["open"] do
        uuid when is_binary(uuid) and uuid != "" -> open_entry(socket, memberships, uuid)
        _ -> nil
      end

    {:noreply,
     socket
     |> forget_said(open)
     |> assign(
       url_path: URI.parse(uri).path,
       open: open,
       # Everything is read anew here, what a burst still had to say too.
       reload: nil,
       above: above(socket, memberships, open),
       open_task: params["task"],
       page_title:
         case open do
           {p, _} -> Project.localized_name(p, L10n.current_content_lang()) || p.name
           _ -> gettext("My Projects")
         end
     )
     |> load_steps()}
  end

  @impl true
  def handle_event("toggle_waiting", _params, socket),
    do: {:noreply, update(socket, :waiting_open, &not/1)}

  # Only for a step held here: the answer names it, and the uuid is the
  # browser's. One written meanwhile has been told of already.
  def handle_event("undo_done", %{"uuid" => uuid}, socket) when is_binary(uuid) do
    if MapSet.member?(socket.assigns.held, uuid),
      do: {:noreply, socket |> assign(said: undo(socket, uuid)) |> load_held()},
      else: {:noreply, socket}
  end

  def handle_event("close_said", _params, socket), do: {:noreply, assign(socket, said: nil)}

  def handle_event("close_refused", %{"uuid" => uuid}, socket),
    do: {:noreply, drop_refused(socket, uuid)}

  @impl true
  # What became of a Done of this viewer's (`QuickDone`).
  def handle_info({:projects, :quick_done, %{uuid: uuid} = payload}, socket) do
    case payload do
      %{event: :written, outcome: outcome} ->
        socket = if said_inside?(socket, uuid), do: socket, else: tell(socket, uuid, outcome)
        {:noreply, reload(socket)}

      %{event: :held} ->
        {:noreply, socket |> drop_refused(uuid) |> load_held()}

      _ ->
        {:noreply, load_held(socket)}
    end
  end

  # What held them is gone, and the Dones with it: the steps go back.
  def handle_info({:DOWN, ref, :process, _, _}, %{assigns: %{held_watch: ref}} = socket)
      when is_reference(ref),
      do: {:noreply, socket |> assign(held_watch: nil) |> load_held()}

  # Announced beside `:assignment_updated`, which reloads.
  def handle_info({:projects, :assignment_status_changed, _payload}, socket),
    do: {:noreply, socket}

  def handle_info({:projects, _event, _payload}, %{assigns: %{reload: :stale}} = socket),
    do: {:noreply, socket}

  def handle_info({:projects, event, payload}, socket) do
    cond do
      not concerns?(socket, event, payload) -> {:noreply, socket}
      socket.assigns.reload -> {:noreply, assign(socket, reload: :stale)}
      true -> {:noreply, reload(socket)}
    end
  end

  def handle_info(:reload_settled, %{assigns: %{reload: :stale}} = socket),
    do: {:noreply, reload(socket)}

  def handle_info(:reload_settled, socket), do: {:noreply, assign(socket, reload: nil)}
  def handle_info(_msg, socket), do: {:noreply, socket}

  # The task library: a renamed task may be a listed step's.
  defp concerns?(socket, event, %{uuid: uuid}) when event in [:task_updated, :task_deleted] do
    %{steps: steps, waiting: waiting} = socket.assigns.my_steps
    Enum.any?(steps ++ waiting, &(&1.assignment.task_uuid == uuid))
  end

  defp concerns?(_socket, :task_created, _payload), do: false

  # A task's or a dependency's change names its project, a project's is its own.
  defp concerns?(socket, event, payload) do
    around = socket.assigns.around

    is_nil(around) or MapSet.member?(around, payload[:project_uuid] || payload[:uuid]) or
      (is_nil(socket.assigns.open) and lists_more?(socket, event, payload))
  end

  defp lists_more?(_socket, _event, %{is_template: true}), do: false
  defp lists_more?(_socket, event, _payload) when event in @listing_events, do: true

  # A block that was put into another project brings the tasks inside it.
  defp lists_more?(socket, event, %{uuid: uuid})
       when event in [:assignment_created, :assignment_updated] do
    AssigneeAccess.on_task?(socket.assigns.current_user.uuid, uuid) or
      (event == :assignment_created and
         match?(%{child_project_uuid: child} when child != nil, Projects.get_assignment(uuid)))
  end

  defp lists_more?(_socket, _event, _payload), do: false

  # An open project follows its own changes; the way back reads the list anew.
  # What is asked here is whether the viewer may still have it open.
  defp reload(%{assigns: %{open: {project, _role}}} = socket) do
    if Authz.can?(socket.assigns[:phoenix_kit_current_scope], project.uuid, :view) do
      Process.send_after(self(), :reload_settled, @reload_pause_ms)
      assign(socket, reload: :fresh)
    else
      close_open(socket, project)
    end
  end

  defp reload(socket) do
    Process.send_after(self(), :reload_settled, @reload_pause_ms)

    socket
    |> assign(
      memberships: accessible(socket.assigns.current_user),
      reload: :fresh
    )
    |> load_steps()
  end

  defp close_open(socket, project) do
    text =
      if Projects.get_project(project.uuid),
        do: gettext("You no longer have access to this project."),
        else: gettext("This project was deleted.")

    name = Project.localized_name(project, L10n.current_content_lang()) || project.name

    socket
    |> drop_refused(project.uuid)
    |> update(:refused, &(&1 ++ [{project.uuid, name, text}]))
    |> push_patch(to: Routes.path("/dashboard/projects"))
  end

  defp load_steps(%{assigns: %{current_user: %{uuid: uuid}}} = socket) do
    projects = for {project, _role} <- socket.assigns.memberships, do: project

    if socket.assigns.open do
      assign(socket, my_steps: MySteps.empty(), around: MySteps.around(projects))
    else
      steps = MySteps.list(uuid, projects)
      socket |> assign(my_steps: steps, around: steps.around) |> load_held()
    end
  end

  defp load_steps(socket), do: socket

  defp load_held(socket) do
    held = QuickDone.held_for(socket.assigns.current_user.uuid)
    assign(socket, held: held, held_watch: socket.assigns.held_watch || QuickDone.watch(held))
  end

  defp undo(socket, uuid) do
    me = socket.assigns.current_user.uuid

    with :too_late <- QuickDone.undo(uuid, me),
         text when is_binary(text) <- HeldDone.too_late_text(uuid, me) do
      {uuid, title(uuid), text}
    else
      _ -> nil
    end
  end

  # Opening a project is an act: what was said before it has been seen.
  defp forget_said(socket, nil), do: socket
  defp forget_said(socket, _open), do: assign(socket, said: nil, refused: [])

  # The project page inside says what becomes of its own steps.
  defp said_inside?(%{assigns: %{open: {project, _role}}}, uuid) do
    case Projects.get_assignment(uuid) do
      %{project_uuid: at} -> at in Projects.viewable_subtrees_uuids([project.uuid])
      _ -> false
    end
  end

  defp said_inside?(_socket, _uuid), do: false

  defp tell(socket, uuid, outcome) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    case HeldDone.said(uuid, outcome, scope, socket.assigns.current_user.uuid) do
      {:info, text} ->
        text = Enum.join([text | left_to_answer(outcome, scope)], " ")
        assign(socket, said: {uuid, title(uuid), text})

      {:error, text} ->
        socket
        |> update(:refused, &(&1 ++ [{uuid, title(uuid), text}]))
        |> update(:said, fn said -> if not match?({^uuid, _, _}, said), do: said end)

      nil ->
        socket
    end
  end

  # The project page asks this in its dialog; here is none. Said to who may
  # answer it there.
  defp left_to_answer({:done, %{finished: finished}}, scope) do
    waits? =
      Enum.any?(finished, fn %{project_uuid: project_uuid, row_uuids: rows} ->
        project = Projects.get_project(project_uuid)

        Authz.can?(scope, project, :view) and
          Enum.any?(rows, fn uuid ->
            row = Projects.get_assignment(uuid)

            match?(%Assignment{status: "waiting"}, row) and
              Authz.can?(scope, project, :update_status, row)
          end)
      end)

    if waits?,
      do: [gettext("What comes next waits for a person: open the project.")],
      else: []
  end

  defp left_to_answer(_outcome, _scope), do: []

  defp drop_refused(socket, uuid),
    do: update(socket, :refused, fn all -> Enum.reject(all, &(elem(&1, 0) == uuid)) end)

  defp title(uuid) do
    case Projects.get_assignment(uuid) do
      %Assignment{} = a -> Assignment.label(a, L10n.current_content_lang())
      _ -> nil
    end
  end

  # The gate: a listed project, or a sub-project of one that the viewer may
  # view (a block inside it).
  defp open_entry(socket, listed, uuid) do
    Enum.find(listed, fn {p, _role} -> p.uuid == uuid end) || nested_entry(socket, listed, uuid)
  end

  defp nested_entry(socket, listed, uuid) do
    with {:ok, _} <- Ecto.UUID.cast(uuid),
         %Project{is_template: false, archived_at: nil} = project <- Projects.get_project(uuid),
         above = MapSet.new(Projects.parent_chain(uuid), & &1.uuid),
         {_, role} <- Enum.find(listed, fn {p, _} -> MapSet.member?(above, p.uuid) end),
         true <- Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, :view) do
      {project, role}
    else
      _ -> nil
    end
  end

  # The projects the open block is part of that the viewer may view, the top
  # one first, each `{name, uuid to link to or nil}`: only the top of the tree
  # is a link, and only when the viewer may open it.
  defp above(_socket, _listed, nil), do: []

  defp above(socket, listed, {project, _role}) do
    lang = L10n.current_content_lang()

    top =
      case Projects.parent_chain(project.uuid) do
        [%{uuid: uuid} | _] -> open_entry(socket, listed, uuid) && uuid
        [] -> nil
      end

    project
    |> Crumbs.viewable_chain(socket.assigns[:phoenix_kit_current_scope])
    |> Enum.map(&{Project.localized_name(&1, lang) || &1.name, if(&1.uuid == top, do: top)})
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PhoenixKitWeb.Layouts.dashboard {dashboard_assigns(assigns)}>
      <div class="container mx-auto flex flex-col gap-4">
        <.said_line
          :for={{uuid, title, text} <- @refused}
          id={"my-step-refused-#{uuid}"}
          kind={:error}
          title={title}
          text={text}
          close="close_refused"
          uuid={uuid}
        />
        <.said_line
          :if={@said}
          id="my-steps-said"
          kind={:info}
          title={elem(@said, 1)}
          text={elem(@said, 2)}
          close="close_said"
        />
        <div class="flex items-start justify-between gap-3">
          <div class="min-w-0 flex-1">
            <%= if @open do %>
              <div class="flex flex-wrap items-center gap-x-1 min-w-0">
                <.button variant="ghost" size="sm" class="gap-1" patch={Routes.path("/dashboard/projects")}>
                  <.icon name="hero-arrow-left" class="w-4 h-4" /> {gettext("My Projects")}
                </.button>
                <nav :if={@above != []} id="member-project-above" class="text-sm text-base-content/70 min-w-0">
                  <span :for={{name, uuid} <- @above} class="[overflow-wrap:anywhere]">
                    <span aria-hidden="true" class="px-1">/</span>
                    <.link :if={uuid} patch={Routes.path("/dashboard/projects") <> "?open=#{uuid}"} class="link">
                      {name}
                    </.link>
                    <span :if={!uuid}>{name}</span>
                  </span>
                </nav>
              </div>
            <% else %>
              <.page_header
                title={gettext("My Projects")}
                description={gettext("Projects you are a member of or have a task in.")}
              />
            <% end %>
          </div>
          <%!-- One place for the list and an open project: a bell drawn anew
               would close what is open in it. --%>
          <.bell
            :if={@current_user && Notifications.shown?() && not admin_layout?(@socket)}
            socket={@socket}
            user_uuid={@current_user.uuid}
            scope={assigns[:phoenix_kit_current_scope]}
            locale={assigns[:current_locale_base]}
            dialect={assigns[:current_locale]}
          />
        </div>
        <%= if @open do %>
          <% {project, _role} = @open %>
          {live_render(@socket, PopupHostLive,
            id: "member-project-host-#{project.uuid}",
            session: PhoenixKitProjects.Web.CSP.nested_session(%{
              "pubsub_topic" => "pk_projects:member:#{@current_user.uuid}:#{project.uuid}",
              "current_user_uuid" => @current_user.uuid,
              "locale" => L10n.current_content_lang(),
              "root_view" => %{
                "lv" => "PhoenixKitProjects.Web.ProjectShowLive",
                "session" => %{"id" => project.uuid, "task" => @open_task}
              }
            })
          )}
        <% else %>
          <.empty_state
            :if={@memberships == []}
            variant="featured"
            icon="hero-briefcase"
            title={gettext("You have no projects yet.")}
          />

          <.my_steps :if={@memberships != []} my={@my_steps} held={@held} waiting_open={@waiting_open} />

          <section :if={@memberships != []} id="my-projects" class="flex flex-col gap-3">
            <h2 class="text-lg font-semibold">{gettext("Projects")}</h2>
            <div class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
              <.link
                :for={{project, role} <- @memberships}
                patch={Routes.path("/dashboard/projects") <> "?open=#{project.uuid}"}
                class="card border border-base-200 bg-base-100 transition-shadow hover:shadow-md"
              >
                <div class="card-body gap-2 py-4">
                  <div class="flex items-start justify-between gap-2">
                    <h2 class="card-title text-base">{Project.localized_name(project, L10n.current_content_lang()) || project.name}</h2>
                    <span class="badge badge-ghost badge-sm shrink-0">{role_label(role)}</span>
                  </div>
                  <% description = PhoenixKitProjects.Web.Components.RichText.one_line(Project.localized_description(project, L10n.current_content_lang())) %>
                  <p :if={description} class="truncate text-sm opacity-60">
                    {description}
                  </p>
                </div>
              </.link>
            </div>
          </section>
        <% end %>
      </div>
    </PhoenixKitWeb.Layouts.dashboard>
    """
  end

  attr(:socket, :any, required: true)
  attr(:user_uuid, :string, required: true)
  attr(:scope, :any, default: nil)
  attr(:locale, :string, default: nil)
  attr(:dialect, :string, default: nil)

  # Core draws its bell in the admin header only, and this page is where a
  # person without the admin area comes. As `LayoutWrapper` embeds it, except
  # that on a phone it stays: there is no account menu here to take its count.
  defp bell(assigns) do
    ~H"""
    {live_render(@socket, PhoenixKitWeb.Live.NotificationsBell,
      id: bell_id(@locale),
      container: {:div, class: "shrink-0"},
      sticky: true,
      session:
        PhoenixKitProjects.Web.CSP.nested_session(%{
          "user_uuid" => @user_uuid,
          "locale" => @locale,
          "dialect" => @dialect,
          "can_open_inbox" =>
            Auth.can_access_admin_view?(@scope, PhoenixKitWeb.Live.Notifications.Inbox),
          "hide_on_phones" => false
        })
    )}
    """
  end

  # What core puts around its admin pages has the bell in its header.
  defp admin_layout?(socket),
    do: socket.private[:live_layout] == {PhoenixKitWeb.Layouts, :admin}

  # Core's own rule (`LayoutWrapper`): another language mounts another bell.
  defp bell_id(locale) when is_binary(locale) and locale != "" do
    if locale == Routes.get_default_admin_locale(),
      do: "pk-notifications-bell",
      else: "pk-notifications-bell-" <> locale
  end

  defp bell_id(_locale), do: "pk-notifications-bell"

  attr(:id, :string, required: true)
  attr(:kind, :atom, required: true)
  attr(:title, :string, default: nil)
  attr(:text, :string, required: true)
  attr(:close, :string, required: true)
  attr(:uuid, :string, default: nil)

  # Said seconds after the press, on a page that lists many steps: with the
  # step's name, and there until it is closed.
  defp said_line(assigns) do
    ~H"""
    <div
      id={@id}
      class={["alert text-sm", if(@kind == :error, do: "alert-error", else: "alert-info")]}
      role={if @kind == :error, do: "alert", else: "status"}
    >
      <span class="min-w-0 flex-1 [overflow-wrap:anywhere]">
        <span :if={@title}><strong>{@title}</strong> — </span>{@text}
      </span>
      <button
        type="button"
        id={"#{@id}-close"}
        phx-click={@close}
        phx-value-uuid={@uuid}
        aria-label={gettext("Close")}
        class="btn btn-ghost btn-sm btn-square max-sm:min-h-11 max-sm:min-w-11 shrink-0"
      >
        <.icon name="hero-x-mark" class="w-4 h-4" />
      </button>
    </div>
    """
  end

  attr(:my, :map, required: true)
  attr(:held, :any, required: true)
  attr(:waiting_open, :boolean, required: true)

  defp my_steps(assigns) do
    ~H"""
    <section id="my-steps" class="flex flex-col gap-3">
      <h2 class="text-lg font-semibold">{gettext("My steps")}</h2>
      <p :if={@my.steps == [] and @my.waiting == []} class="text-sm opacity-60">
        {gettext("Nothing assigned to you right now.")}
      </p>
      <.step_list :if={@my.steps != []} steps={@my.steps} held={@held} />
      <p :if={@my.more > 0} id="my-steps-more" class="text-sm opacity-60">
        {gettext("and %{count} more", count: @my.more)}
      </p>
      <div :if={@my.waiting != []} id="my-steps-waiting" class="flex flex-col gap-2">
        <button
          type="button"
          id="my-steps-waiting-toggle"
          phx-click="toggle_waiting"
          aria-expanded={to_string(@waiting_open)}
          class="btn btn-ghost btn-sm gap-1 self-start max-sm:min-h-11"
        >
          <.icon
            name={if @waiting_open, do: "hero-chevron-down", else: "hero-chevron-right"}
            class="w-4 h-4"
          />
          {gettext("Waiting: %{count}", count: @my.waiting_count)}
        </button>
        <.step_list :if={@waiting_open} steps={@my.waiting} held={@held} />
        <p
          :if={@waiting_open and @my.waiting_count > length(@my.waiting)}
          class="text-sm opacity-60"
        >
          {gettext("and %{count} more", count: @my.waiting_count - length(@my.waiting))}
        </p>
      </div>
    </section>
    """
  end

  attr(:steps, :list, required: true)
  attr(:held, :any, required: true)

  defp step_list(assigns) do
    assigns = assign(assigns, :lang, L10n.current_content_lang())

    ~H"""
    <div class="rounded-box border border-base-200 bg-base-100 divide-y divide-base-200 overflow-hidden">
      <div
        :for={%{assignment: a} = step <- @steps}
        id={"my-step-#{a.uuid}"}
        class="flex flex-wrap items-center transition-colors hover:bg-base-200"
      >
        <% held? = MapSet.member?(@held, a.uuid) %>
        <.link
          patch={Paths.member_project(a.project_uuid) <> "&task=" <> a.uuid}
          class="flex min-h-11 min-w-0 flex-1 basis-56 flex-wrap items-center gap-x-3 gap-y-1 px-4 py-2"
        >
          <span class="min-w-0 flex-1 basis-56">
            <span class="block font-medium [overflow-wrap:anywhere]">
              {Assignment.label_under(a, @lang)}
            </span>
            <span class="block text-sm opacity-60 [overflow-wrap:anywhere]">{trail(step, @lang)}</span>
          </span>
          <span :if={not held?} class="flex flex-wrap items-center gap-2">
            <.deadline_chip a={a} />
            <.assignment_status_badge status={step.status} />
          </span>
        </.link>
        <span :if={held?} class="px-4 py-2">
          <.held_done a={a} id={"my-step-held-#{a.uuid}"} />
        </span>
      </div>
    </div>
    """
  end

  # The whole project, then the block, as the notices say it.
  defp trail(%{project: project, top: top}, lang) do
    [top, project]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(" · ", &(Project.localized_name(&1, lang) || &1.name))
  end

  defp role_label("owner"), do: gettext("owner")
  defp role_label("manager"), do: gettext("manager")
  defp role_label("member"), do: gettext("member")
  defp role_label("viewer"), do: gettext("viewer")
  defp role_label("assignee"), do: gettext("assignee")
  defp role_label(other), do: other
end
