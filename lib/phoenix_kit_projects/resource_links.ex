defmodule PhoenixKitProjects.ResourceLinks do
  @moduledoc """
  Makes projects and their tasks linkable and mentionable from anywhere.

  Three jobs, all against the same two types (`project`, `project_task`):

    * `resolve_comment_resources/1` — the long-standing contract that lets
      the Activity feed and Comments deep-link a record;
    * `search_resources/2` — what the `#` typeahead offers;
    * `visible_resource_uuids/2` — which of these a given viewer may see.

  ## Permissions are this module's problem, not core's

  Core federates the question and never second-guesses the answer, which
  means a bug here is a leak. Both directions go through `Authz`, the same
  resolver the project pages use, rather than a private query:

    * search narrows to `list_projects_for/2`, so the typeahead cannot
      offer a project the searcher can't open — a picker that lists private
      titles has already leaked them, whatever the renderer does later;
    * visibility answers for the READER, who is usually not the author.

  Tasks inherit their project's answer. A task is not independently
  visible, so asking about the task means asking about its project.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKitProjects.{AssigneeAccess, Authz, L10n, Projects, Refs}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  @base "/admin/projects"
  @search_limit 6

  defp repo, do: RepoHelper.repo()

  @doc """
  `phoenix_kit_comments`' moderation scope for `project`, `project_notes`
  and `project_task_notes` — see `PhoenixKitProjects.CommentModeration`.
  """
  @spec moderatable_resources(String.t(), term()) :: :all | [String.t()]
  def moderatable_resources(type, scope),
    do: PhoenixKitProjects.CommentModeration.moderatable_resources(type, scope)

  @doc """
  The types this module owns, for the `resource_links/0` callback.
  """
  @spec types() :: %{String.t() => module()}
  def types do
    # `project_task_notes` is the comments anchor of a task's notes thread
    # (`TaskNotes`); it resolves exactly as the task does.
    # `project_notes` is the anchor of a project's own notes; it resolves
    # as the project does.
    # `assignment` is the type task COMMENTS are written under; it has its
    # own handler (links and comment notices, no `#` search — this module is
    # the search handler, and a second searchable type would list every task
    # twice).
    %{
      "project" => __MODULE__,
      "assignment" => PhoenixKitProjects.CommentNotices,
      "project_task" => __MODULE__,
      "project_task_notes" => __MODULE__,
      "project_notes" => __MODULE__
    }
  end

  @doc "A new comment on a project tells its people (`CommentNotices`)."
  @spec on_comment_created(String.t(), String.t(), struct()) :: any()
  def on_comment_created(type, uuid, comment),
    do: PhoenixKitProjects.CommentNotices.on_comment_created(type, uuid, comment)

  @doc "A project comment approved after moderation tells its people (`CommentNotices`)."
  @spec on_comment_published(String.t(), String.t(), struct()) :: any()
  def on_comment_published(type, uuid, comment),
    do: PhoenixKitProjects.CommentNotices.on_comment_published(type, uuid, comment)

  @doc "A deleted project comment's words leave its notices (`CommentNotices`)."
  @spec on_comment_deleted(String.t(), String.t(), struct()) :: any()
  def on_comment_deleted(type, uuid, comment),
    do: PhoenixKitProjects.CommentNotices.on_comment_deleted(type, uuid, comment)

  # ── Resolve ─────────────────────────────────────────────────────────

  @doc """
  Titles and RAW deep-links for the given uuids.

  Raw because `ResourceLinks` applies the url prefix once at render — a
  pre-prefixed path double-prefixes under a non-root install.

  Answers for BOTH types in one call: the caller groups by type, so a list
  of task uuids and a list of project uuids arrive separately, and a uuid
  that matches neither simply isn't in the result.
  """
  @spec resolve_comment_resources([String.t()]) :: map()
  def resolve_comment_resources(uuids) when is_list(uuids) do
    lang = L10n.current_content_lang()

    projects =
      Project
      |> where([p], p.uuid in ^uuids)
      |> repo().all()
      |> Map.new(fn project ->
        title = Project.localized_name(project, lang)

        {project.uuid,
         %{title: title, full_title: title, path: "#{@base}/#{project.key || project.uuid}"}}
      end)

    tasks =
      Assignment
      |> where([a], a.uuid in ^uuids)
      |> preload([:task, :project])
      |> repo().all()
      |> Map.new(fn assignment ->
        title = Assignment.label(assignment)
        ref = task_ref(assignment)

        {assignment.uuid,
         %{
           title: title,
           full_title: if(ref, do: "#{ref} · #{title}", else: title),
           # A task has no page of its own: it lives on its project's
           # Tasks tab. The link names the task, so the page scrolls to
           # the row and opens it (`ProjectShowLive.focus_task/2`).
           path: raw_task_path(assignment, ref)
         }}
      end)

    Map.merge(projects, tasks)
  rescue
    e ->
      Logger.warning("[Projects.ResourceLinks] resolve failed: #{Exception.message(e)}")
      %{}
  end

  def resolve_comment_resources(_), do: %{}

  defp task_ref(%{project: %{key: key}, number: number}), do: Refs.task_ref(key, number)
  defp task_ref(_), do: nil

  # RAW like every path here (see `resolve_comment_resources/1`), so it is
  # spelled out rather than taken from `Paths.task/2`, which prefixes.
  defp raw_task_path(%{project: project} = assignment, ref) do
    segment = (is_map(project) && project.key) || assignment.project_uuid
    "#{@base}/#{segment}/tasks?task=#{ref || assignment.uuid}#task-#{assignment.uuid}"
  end

  # ── Search (the `#` typeahead) ──────────────────────────────────────

  @doc """
  Projects and tasks matching `query`, scoped to the SEARCHER — and, when
  the field says where it is (`opts[:context]`, `%{"project" => uuid}`),
  to that project and the sub-projects under it: a `#` typed inside a
  project links its own work, not another main project's (Max,
  2026-10-05). The context narrows; the scope still decides access.

  Never offers something the searcher cannot open: the typeahead is the
  first place a leak would appear, and it is the easiest one to miss
  because the result looks correct to whoever is testing it.
  """
  @spec search_resources(String.t(), keyword()) :: [map()]
  def search_resources(query, opts) do
    scope = viewer(Keyword.get(opts, :scope) || Keyword.get(opts, :user_uuid))
    lang = L10n.current_content_lang()

    accessible =
      scope
      |> accessible_project_uuids()
      |> narrow_to_context(Keyword.get(opts, :context))

    if accessible == :none, do: [], else: do_search(query, accessible, lang)
  rescue
    e ->
      Logger.warning("[Projects.ResourceLinks] search failed: #{Exception.message(e)}")
      []
  end

  defp do_search(query, accessible, lang) do
    projects = search_projects(query, accessible, lang)
    tasks = search_tasks(query, accessible)

    projects ++ tasks
  end

  defp search_projects(query, accessible, lang) do
    Project
    |> where([p], p.is_template == false and is_nil(p.archived_at))
    |> scope_to(accessible, :uuid)
    |> match_name_or_key(query)
    |> limit(@search_limit)
    |> repo().all()
    |> Enum.map(fn project ->
      %{
        type: "project",
        uuid: project.uuid,
        title: Project.localized_name(project, lang),
        subtitle:
          if(project.key, do: "#{project.key} · #{gettext("Project")}", else: gettext("Project"))
      }
    end)
  end

  defp search_tasks(query, accessible) do
    # Tasks are matched through their library task's name; an assignment
    # has no name of its own.
    Assignment
    |> join(:inner, [a], t in assoc(a, :task))
    # Bindings are explicit past a join: `[a, _t]` says the scope applies to
    # the assignment, not the task. The task's column is `title`, not
    # `name` — an assignment has no name of its own.
    |> where([a, _t], a.project_uuid in ^accessible_list(accessible))
    # What every list shows: accepted rows only (never a pending or
    # rejected portal request, nor a row the typed list holds), and no
    # template's task (a template is a pattern, not work to point at).
    |> where([a, _t], a.review_status == "accepted")
    |> where(
      [a, _t],
      a.project_uuid in subquery(
        from(p in Project, where: p.is_template == false, select: p.uuid)
      )
    )
    |> match_title_or_ref(query)
    |> limit(@search_limit)
    |> preload([:task, :project])
    |> repo().all()
    |> Enum.map(fn assignment ->
      %{
        type: "project_task",
        uuid: assignment.uuid,
        title: Assignment.label(assignment),
        # The project, not the word "Task": the same library task is
        # assigned into many projects, so two rows reading "Backend
        # implementation · Task" are indistinguishable at the moment of
        # choosing between them.
        subtitle: task_subtitle(assignment)
      }
    end)
  end

  # A typed ref (`ACME-42`) finds exactly that task, next to whatever the
  # same text matches in a title.
  defp match_title_or_ref(queryable, query) do
    pattern = "%#{escape_like(query)}%"

    case Refs.parse(query) do
      {:task, key, number} ->
        from([a, t] in queryable,
          join: p in assoc(a, :project),
          where: ilike(t.title, ^pattern) or (p.key == ^key and a.number == ^number)
        )

      _ ->
        where(queryable, [_a, t], ilike(t.title, ^pattern))
    end
  end

  defp task_subtitle(%{project: %{} = project} = assignment) do
    place =
      gettext("Task in %{project}",
        project: Project.localized_name(project, L10n.current_content_lang())
      )

    case task_ref(assignment) do
      nil -> place
      ref -> "#{ref} · #{place}"
    end
  end

  defp task_subtitle(_), do: gettext("Task")

  defp match_name_or_key(queryable, ""), do: queryable

  defp match_name_or_key(queryable, query) do
    pattern = "%#{escape_like(query)}%"
    key = Refs.normalize_key(query)
    where(queryable, [p], ilike(p.name, ^pattern) or p.key == ^key)
  end

  # `%` and `_` are LIKE wildcards: unescaped, a single `%` matches every
  # row on the site — which is precisely the enumeration this scoping
  # exists to prevent.
  defp escape_like(value) do
    value
    |> Kernel.to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  # ── Visibility (the READER's question) ──────────────────────────────

  @doc """
  Of `uuids`, the ones this viewer may see.

  Called at render for someone who is usually not the author. Fails closed:
  an unresolvable viewer sees nothing rather than everything.
  """
  @spec visible_resource_uuids([String.t()], keyword()) :: [String.t()]
  def visible_resource_uuids(uuids, opts) do
    scope = viewer(Keyword.get(opts, :scope) || Keyword.get(opts, :user_uuid))

    case seated_project_uuids(scope) do
      :none ->
        []

      :all ->
        uuids

      seated ->
        # A uuid here is either a project or a task; a task is visible
        # exactly when its project is.
        task_projects =
          Assignment
          |> where([a], a.uuid in ^uuids)
          |> select([a], {a.uuid, a.project_uuid})
          |> repo().all()
          |> Map.new()

        project_of = &Map.get(task_projects, &1, &1)

        # `seated` is already everything the viewer's seats open — their
        # projects and what is nested under them, never a template nor
        # anything under one (`Projects.viewable_subtrees_uuids/1`, the
        # pages' rule) — so a project or a task's project is visible exactly
        # when it is in it. The old climb to a parent let a record under a
        # template through, which the page refuses (zai, 2026-11-25).
        {open, rest} = Enum.split_with(uuids, &(project_of.(&1) in seated))

        # Only what no seat opens is asked of the viewer's own tasks: a
        # thread asks this once for every comment with a mention in it.
        case rest do
          [] ->
            open

          _ ->
            by_task = scope |> Authz.subject_user_uuid_of() |> through_tasks()
            Enum.filter(uuids, &(&1 in open or project_of.(&1) in by_task))
        end
    end
  rescue
    e ->
      Logger.warning("[Projects.ResourceLinks] visibility failed: #{Exception.message(e)}")
      []
  end

  # `:all` for a site admin, `:none` for someone with no identity, else the
  # concrete set. Returning `:all` rather than every uuid keeps the admin
  # path from loading the whole table to answer "yes".
  # The project the field belongs to and everything nested under it,
  # intersected with what the searcher may see.
  defp narrow_to_context(accessible, %{"project" => uuid}) when is_binary(uuid) do
    subtree = Projects.subtree_uuids(uuid)

    case accessible do
      :none -> :none
      :all -> subtree
      # `accessible` already holds everything the viewer may open under
      # their projects, and never a template nor what is under one, so the
      # subtree is cut to it (codex, 2026-11-26: handing a member the whole
      # subtree reached past a template inside it).
      uuids -> Enum.filter(subtree, &(&1 in uuids))
    end
    |> case do
      [] -> :none
      narrowed -> narrowed
    end
  end

  defp narrow_to_context(accessible, _context), do: accessible

  # Core asks for a bare user uuid when it delivers (a mention added on an
  # edit): read as is, a deactivated account still "saw" every project its
  # membership row named, and a holder of `projects.admin_all` with no seat
  # saw none — the uuid carries no permissions. The account is loaded: an
  # inactive one sees nothing, an active one is judged by its real scope.
  defp viewer(uuid) when is_binary(uuid) do
    case Auth.get_user(uuid) do
      %{is_active: true} = user -> Scope.for_user(user)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp viewer(scope), do: scope

  defp accessible_project_uuids(scope) do
    with uuids when is_list(uuids) <- seated_project_uuids(scope) do
      by_task = scope |> Authz.subject_user_uuid_of() |> through_tasks()
      if uuids ++ by_task == [], do: :none, else: Enum.uniq(uuids ++ by_task)
    end
  end

  # `accessible_project_uuids/1` through a seat alone, maybe none (`[]`).
  defp seated_project_uuids(nil), do: :none

  defp seated_project_uuids(scope) do
    if Authz.admin_all?(scope) do
      :all
    else
      # The pages' rule (`Members.accessible_project_uuids/1` and everything
      # nested under those — a sub-project is read by whoever reads a
      # project above it): `list_projects_for/1` listed top-level projects
      # only, so a member of just a sub-project found nothing with `#` and
      # saw their own project's chips locked.
      case Authz.subject_user_uuid_of(scope) do
        # The scope answers the "everyone" condition: it carries the role
        # the viewer switched to (codex, 2026-11-26).
        user_uuid when is_binary(user_uuid) -> Projects.visible_project_uuids(user_uuid, scope)
        _ -> :none
      end
    end
  end

  # What `assignee_access` opens to someone on a task: no seat, yet every page
  # of the tree opens for them, an archived one too.
  defp through_tasks(user_uuid) do
    user_uuid
    |> AssigneeAccess.projects_for(archived: true)
    |> Enum.map(& &1.uuid)
    |> Projects.viewable_subtrees_uuids()
  end

  defp scope_to(queryable, :all, _field), do: queryable

  defp scope_to(queryable, uuids, field) when is_list(uuids) do
    where(queryable, [r], field(r, ^field) in ^uuids)
  end

  # `:all` (a site admin) has no uuid list to compare against. Rather than
  # branch the task query twice, hand it every project uuid — bounded, and
  # only on the admin path.
  defp accessible_list(:all) do
    Project |> select([p], p.uuid) |> repo().all()
  end

  defp accessible_list(uuids) when is_list(uuids), do: uuids
end
