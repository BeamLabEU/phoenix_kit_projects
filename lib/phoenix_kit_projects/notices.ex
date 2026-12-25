defmodule PhoenixKitProjects.Notices do
  @moduledoc """
  What a person is told about work in a project, and in whose words.

  Core's notification bell renders a module's notice exactly as its activity
  row carries it — `notification_text`, `notification_icon`,
  `notification_link` in the metadata (`PhoenixKit.Notifications.Render`) —
  and has no way to translate it per reader. So the line is written HERE,
  once per recipient, in that person's language (`RecipientLocale`): one
  recipient per activity row, which is the bridge's model anyway
  (`target_uuid`). Rows written only to carry a notice are marked
  `"notice" => true`; `History` folds them into the event they announce.

  Two ways in:

    * `decorate/2` — `PhoenixKitProjects.Activity.log/2` passes every entry
      through it: an entry that already names a recipient (`target_uuid`)
      and has no text of its own gets one. That covers the module's existing
      notices (a task assigned, started, completed, reopened; a membership)
      without touching their call sites.
    * `notify/3` — a notice for several people (a comment, "your turn",
      "on hold"): one decorated row each, the actor left out.

  Nothing here raises into a caller: a notice that cannot be written is
  dropped, never the change it announces.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Query, only: [from: 2]

  require Logger

  alias PhoenixKit.Mentions.Token
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Utils.RecipientLocale
  alias PhoenixKitProjects.{Activity, AssigneeSet, Authz, L10n, Paths, Projects}
  alias PhoenixKitProjects.Extensions.Registry
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  @task_actions ~w(projects.assignment_created projects.assignment_updated
                   projects.assignment_started projects.assignment_completed
                   projects.assignment_reopened projects.assignment_ready
                   projects.assignment_on_hold projects.assignment_reassigned
                   projects.assignment_removed projects.comment_added)

  @project_actions ~w(projects.member_added projects.member_role_changed
                      projects.member_removed projects.comment_added)

  @excerpt_length 120

  @doc """
  Adds the notification text, icon and link to an `Activity.log/2` option
  list when the entry names a recipient other than its actor and carries no
  text yet. Anything it cannot work out leaves the options as they were.
  """
  @spec decorate(String.t(), keyword(), Assignment.t() | Project.t() | nil) :: keyword()
  def decorate(action, opts, subject \\ nil)

  def decorate(action, opts, subject) when is_binary(action) and is_list(opts) do
    target = Keyword.get(opts, :target_uuid)
    meta = Keyword.get(opts, :metadata) || %{}

    cond do
      not is_binary(target) -> opts
      target == Keyword.get(opts, :actor_uuid) -> opts
      Map.has_key?(meta, "notification_text") -> opts
      true -> with_display(action, opts, target, meta, subject)
    end
  rescue
    error ->
      Logger.warning("[Projects] notice text failed: #{inspect(error.__struct__)}")
      opts
  catch
    :exit, _ -> opts
  end

  def decorate(_action, opts, _subject), do: opts

  @doc """
  Writes one notice per recipient for `action` about `subject` — an
  `%Assignment{}` (task preloaded) or a `%Project{}`.

  Options: `:actor_uuid` (left out of the recipients, named in the line),
  `:recipients` (user uuids; duplicates and the actor dropped), `:metadata`
  (merged into each row — `"reason"`, `"after"`, `"excerpt"` feed the line),
  `:quote` (words the actor wrote, shown in full under the line — see
  `with_quote/4`).
  """
  @spec notify(String.t(), Assignment.t() | Project.t(), keyword()) :: :ok
  def notify(action, subject, opts) do
    actor = Keyword.get(opts, :actor_uuid)

    meta =
      with_quote(action, Keyword.get(opts, :metadata) || %{}, actor, Keyword.get(opts, :quote))

    {resource_type, resource_uuid, project_uuid} =
      case subject do
        %Assignment{} = a -> {"assignment", a.uuid, a.project_uuid}
        %Project{} = p -> {"project", p.uuid, p.uuid}
      end

    project = project_of(subject)

    # A template's tasks are nobody's work yet.
    recipients =
      if match?(%Project{is_template: true}, project),
        do: [],
        else: Keyword.get(opts, :recipients, [])

    recipients
    |> Enum.reject(&(is_nil(&1) or &1 == actor))
    |> Enum.uniq()
    |> Enum.filter(&may_view?(&1, project))
    |> Enum.each(fn recipient ->
      Activity.log(action,
        notice_subject: subject,
        actor_uuid: actor,
        resource_type: resource_type,
        resource_uuid: resource_uuid,
        target_uuid: recipient,
        metadata:
          Map.merge(meta, %{
            "notice" => true,
            "project_uuid" => project_uuid,
            # The primary names, like every audit row (the line itself is
            # in the reader's language).
            "task" => primary_label(subject),
            "project" => primary_project_name(subject)
          })
      )
    end)
  end

  @doc "Whether a notice about a task of the project would reach the user: they may open it."
  @spec reaches?(binary(), binary()) :: boolean()
  def reaches?(user_uuid, project_uuid) do
    case Projects.get_project(project_uuid) do
      %Project{} = project -> may_view?(user_uuid, project)
      _ -> false
    end
  end

  # The words someone wrote with the act — the "Can be started" / Done
  # dialog's comment (`"note"`), the reopen reason (`"reason"`), a comment
  # that mentions the reader (`:quote`) — go in core's quote block, shown
  # whole under the line, with the writer's face (the boss, 2026-11-18:
  # "add comment into notification"). The line stays a one-line summary
  # then. Core draws the block (`Notifications.Render.quote/1`, inside the
  # floor since 3.7.0).
  @quoted_meta %{
    "projects.assignment_ready" => "note",
    "projects.assignment_completed" => "note",
    "projects.assignment_reopened" => "reason"
  }

  @quote_max 4_000

  @doc false
  @spec with_quote(String.t(), map(), binary() | nil, String.t() | nil) :: map()
  def with_quote(action, meta, actor_uuid, explicit) do
    meta = cap_quoted_meta(meta, Map.get(@quoted_meta, action))

    text =
      case explicit do
        text when is_binary(text) -> text
        _ -> Map.get(meta, Map.get(@quoted_meta, action))
      end

    if is_binary(text) and String.trim(text) != "" do
      block =
        %{"text" => text |> String.trim() |> String.slice(0, @quote_max) |> cap_bytes()}
        |> then(&if(is_binary(actor_uuid), do: Map.put(&1, "author_uuid", actor_uuid), else: &1))

      Map.put(meta, "quote", block)
    else
      meta
    end
  end

  # The copy kept beside the quote (`note`, `reason`) gets the same byte
  # cap: it was only cut to 2,000 characters upstream (the boss's review of
  # #63).
  defp cap_quoted_meta(meta, key) when is_binary(key) do
    case Map.get(meta, key) do
      text when is_binary(text) -> Map.put(meta, key, cap_bytes(text))
      _ -> meta
    end
  end

  defp cap_quoted_meta(meta, _key), do: meta

  # The grapheme cap alone lets one "character" carry any number of
  # combining marks (codex, 2026-11-19): the quote is held to 16 KB too,
  # cut at a valid UTF-8 boundary.
  @quote_max_bytes 16_384
  defp cap_bytes(text) when byte_size(text) <= @quote_max_bytes, do: text

  defp cap_bytes(text) do
    text
    |> binary_part(0, @quote_max_bytes)
    |> String.chunk(:valid)
    |> Enum.take_while(&String.valid?/1)
    |> Enum.join()
  end

  @doc """
  Takes a deleted comment's words out of the notices that quoted it: the
  excerpt is dropped and each row's line becomes "<actor> commented on
  “<task>” — the comment was deleted", in that row's reader's language.
  """
  @spec scrub_comment(binary()) :: :ok
  def scrub_comment(comment_uuid) when is_binary(comment_uuid) do
    repo = PhoenixKit.RepoHelper.repo()

    from(e in PhoenixKit.Activity.Entry,
      where:
        e.module == "projects" and e.action == "projects.comment_added" and
          fragment("?->>'comment' = ?", e.metadata, ^comment_uuid)
    )
    |> repo.all()
    |> Enum.each(fn entry ->
      meta = entry.metadata || %{}
      recipient = entry.target_uuid && Auth.get_user(entry.target_uuid)

      text =
        RecipientLocale.in_locale(RecipientLocale.for_rendering(recipient), fn ->
          gettext("%{actor} commented on “%{task}” — the comment was deleted",
            actor: actor_name(entry.actor_uuid),
            task: meta["task"] || meta["project"] || ""
          )
        end)

      new_meta =
        meta
        |> Map.delete("excerpt")
        |> Map.delete("quote")
        |> Map.put("notification_text", text)
        |> Map.put("comment_deleted", true)

      repo.update_all(
        from(x in PhoenixKit.Activity.Entry, where: x.uuid == ^entry.uuid),
        set: [metadata: new_meta]
      )
    end)
  end

  @doc """
  Whether `user_uuid` may open `project` now — the gate every notice passes,
  so a person removed from a project, a team member with no grant on it, or
  a deactivated account never receives a line of its words.
  """
  @spec may_view?(binary(), Project.t() | nil) :: boolean()
  def may_view?(_user_uuid, nil), do: false

  def may_view?(user_uuid, %Project{} = project) do
    case Auth.get_user(user_uuid) do
      %User{is_active: false} -> false
      %User{} = user -> Authz.can?(Scope.for_user(user), project, :view)
      _ -> false
    end
  rescue
    _ -> false
  end

  defp tellable?(_user_uuid, %Project{is_template: true}), do: false
  defp tellable?(user_uuid, project), do: may_view?(user_uuid, project)

  defp project_of(%Project{} = p), do: p
  defp project_of(%Assignment{project: %Project{} = p}), do: p
  defp project_of(%Assignment{project_uuid: uuid}), do: Projects.get_project(uuid)

  # ── The line ────────────────────────────────────────────────────────

  defp subject_of(action, opts) do
    resource = Keyword.get(opts, :resource_uuid)

    cond do
      is_nil(resource) ->
        nil

      action in @task_actions and opts[:resource_type] == "assignment" ->
        Projects.get_assignment(resource)

      action in @project_actions and opts[:resource_type] == "project" ->
        Projects.get_project(resource)

      true ->
        nil
    end
  end

  # `known` is the subject when the caller has it already — a deleted
  # task's notice is written after the task is gone.
  defp with_display(action, opts, target, meta, known) do
    subject = known || subject_of(action, opts)

    cond do
      is_nil(subject) ->
        opts

      # A task's notice goes only to someone who may open the project (a task
      # can be handed to a person who is not a member), and never for a
      # template's task: the row then names no recipient, so core's bridge
      # sends nothing either. A membership line is about the reader's own
      # access — a removed member is told although they are out.
      action in @task_actions and not tellable?(target, project_of(subject)) ->
        Keyword.delete(opts, :target_uuid)

      true ->
        recipient = Auth.get_user(target)

        # `for_rendering/1` never answers nil: no preference means the
        # site's language, never whatever the sender is reading in.
        lang = RecipientLocale.for_rendering(recipient)

        display =
          RecipientLocale.in_locale(lang, fn ->
            # Inside: the "Someone" fallback is the reader's word too.
            actor = actor_name(Keyword.get(opts, :actor_uuid))

            %{
              # The names in the READER's language too: `in_locale/2` sets
              # the Gettext locales only, and the content language would
              # otherwise be the sender's (the dialect of their page).
              "notification_text" => line(action, subject, actor, meta, lang, target),
              "notification_icon" => icon(action),
              "notification_link" =>
                host_link(
                  subject,
                  recipient,
                  reachable_link(recipient, action, subject, meta),
                  lang
                ),
              # Item 20 (2026-11-20): the email's subject and Telegram's
              # first line, and the button's label. A label, never a
              # sentence built from pieces.
              "notification_title" => title(action, subject, lang),
              "notification_action" => action_label(action, subject)
            }
          end)

        Keyword.put(opts, :metadata, Map.merge(meta, display))
    end
  end

  # What a task's people hear about whoever else changes it. An entry for
  # one of these that names no recipient (a team's or department's task, or
  # a path that does not name the assignee: the API, quick-add, the typed
  # list) tells the task's people here; one that names its person is told by
  # its own row.
  @assignee_actions ~w(projects.assignment_created projects.assignment_updated
                       projects.assignment_started projects.assignment_completed
                       projects.assignment_reopened)

  # What a notice row may carry over from the entry it follows.
  @carried ~w(reason via api_key api_key_name source_activity_uuid)

  @doc """
  Called by `Activity.log/2` after every entry: a task event that names no
  recipient tells the task's people (a person, or a team's or department's
  people), one notice row each through `notify/3`. Rows that tell nobody on
  purpose pass `tell: false`; notice rows and the tick rules' own rows
  (`auto`) never fan out.
  """
  @spec tell_assignees(String.t(), keyword()) :: :ok
  def tell_assignees(action, opts) when action in @assignee_actions do
    meta = Keyword.get(opts, :metadata) || %{}

    with "assignment" <- Keyword.get(opts, :resource_type),
         uuid when is_binary(uuid) <- Keyword.get(opts, :resource_uuid),
         nil <- Keyword.get(opts, :target_uuid),
         false <- meta["notice"] == true or meta["auto"] == true,
         %Assignment{} = a <- Projects.get_assignment(uuid),
         [_ | _] = people <- PhoenixKitProjects.People.assignee_user_uuids(a) do
      notify(action, a,
        actor_uuid: Keyword.get(opts, :actor_uuid),
        recipients: people,
        metadata: Map.take(meta, @carried)
      )
    end

    :ok
  rescue
    error ->
      Logger.warning("[Projects] assignee notice failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  def tell_assignees(_action, _opts), do: :ok

  @doc """
  A task handed from one assignee to another: one history row, the new
  people told it is theirs now, the old ones who has it instead. Nothing
  when the assignee did not change. Answers whether it did.
  """
  @spec reassigned(Assignment.t(), Assignment.t(), binary() | nil, map()) :: boolean()
  def reassigned(%Assignment{} = was, %Assignment{} = now, actor_uuid, extra \\ %{}) do
    was_keys = AssigneeSet.keys(was)
    now_keys = AssigneeSet.keys(now)

    if MapSet.new(was_keys) == MapSet.new(now_keys) do
      false
    else
      fresh = Projects.get_assignment(now.uuid) || now
      to = PhoenixKitProjects.People.assignee_name(%{fresh | assignee_keys: now_keys}) || ""
      from_name = PhoenixKitProjects.People.assignee_name(was) || ""

      result =
        Activity.log("projects.assignment_reassigned",
          actor_uuid: actor_uuid,
          resource_type: "assignment",
          resource_uuid: now.uuid,
          tell: false,
          metadata:
            Map.merge(extra, %{"task" => primary_label(fresh), "from" => from_name, "to" => to})
        )

      extra =
        case result do
          {:ok, entry} -> Map.put(extra, "source_activity_uuid", entry.uuid)
          _ -> extra
        end

      # Only who came onto it and who left it (V29: adding a second person
      # is not taking it from the first).
      now_users = PhoenixKitProjects.People.user_uuids_for(now_keys)
      was_users = PhoenixKitProjects.People.user_uuids_for(was_keys)
      new_people = now_users -- was_users
      old_people = was_users -- now_users

      notify("projects.assignment_reassigned", fresh,
        actor_uuid: actor_uuid,
        recipients: new_people,
        metadata: Map.merge(extra, %{"role" => "new", "from" => from_name, "to" => to})
      )

      notify("projects.assignment_reassigned", fresh,
        actor_uuid: actor_uuid,
        recipients: old_people,
        metadata: Map.merge(extra, %{"role" => "old", "from" => from_name, "to" => to})
      )

      true
    end
  rescue
    error ->
      Logger.warning("[Projects] reassign notice failed: #{inspect(error.__struct__)}")
      true
  end

  @doc """
  Runs `delete` (a task's deletion, which takes everything under it too)
  and, when it answers `{:ok, _}`, tells the people of every task it
  removed. The branch is read before the delete — afterwards it is gone.
  Answers what `delete` answered.
  """
  @spec removing(Assignment.t(), binary() | nil, map(), (-> result)) :: result when result: term()
  def removing(%Assignment{} = a, actor_uuid, extra \\ %{}, delete) when is_function(delete, 0) do
    # Their assignees are read now too: the delete takes the rows with it.
    branch =
      try do
        AssigneeSet.preload([a | PhoenixKitProjects.Outline.rows_below(a)])
      rescue
        _ -> [a]
      end

    result = delete.()
    if match?({:ok, _}, result), do: Enum.each(branch, &removed(&1, actor_uuid, extra))
    result
  end

  @doc "Tells a deleted task's people that it is gone (call with the task as it was)."
  @spec removed(Assignment.t(), binary() | nil, map()) :: :ok
  def removed(%Assignment{} = a, actor_uuid, extra \\ %{}) do
    notify("projects.assignment_removed", a,
      actor_uuid: actor_uuid,
      recipients: PhoenixKitProjects.People.assignee_user_uuids(a),
      metadata: extra
    )
  rescue
    error ->
      Logger.warning("[Projects] removal notice failed: #{inspect(error.__struct__)}")
      :ok
  end

  @doc false
  # The one line, in the current Gettext locale, the names in `lang` (the
  # current content language when nil). `reader` (a user uuid) is who it is
  # for: the whole project is named only to someone who may open it. Public
  # for the tests.
  @spec line(
          String.t(),
          Assignment.t() | Project.t(),
          String.t(),
          map(),
          String.t() | nil,
          binary() | nil
        ) ::
          String.t()
  def line(action, subject, actor, meta, lang \\ nil, reader \\ nil) do
    lang = lang || L10n.current_content_lang()

    ctx = %{
      actor: actor,
      task: subject_label(subject, lang),
      project: project_name(subject, lang),
      meta: localize_after(meta, lang),
      subject: subject
    }

    case subject do
      %Assignment{} ->
        placed(with_note(text(action, ctx), action, meta), subject, ctx, lang, reader)

      %Project{} ->
        text(action, ctx)
    end
  end

  # A task of a block is named under the whole project it is part of, to a
  # reader who may open that project.
  defp placed(line, %Assignment{project_uuid: uuid}, ctx, lang, reader) do
    with [top | _] <- Projects.parent_chain(uuid),
         true <- is_binary(reader) and may_view?(reader, top) do
      "#{project_name(top, lang)} · #{ctx.project}: #{line}"
    else
      _ -> line <> " · " <> ctx.project
    end
  end

  # A hand-off's note (the "next up" dialog) rides along in its notice: in
  # core's quote block when there is one (`with_quote/4`), else cut into
  # the line.
  defp with_note(line, _action, %{"quote" => %{}}), do: line

  defp with_note(line, action, %{"note" => note})
       when action in ["projects.assignment_ready", "projects.assignment_completed"] and
              is_binary(note) and note != "",
       do: gettext("%{line} — “%{note}”", line: line, note: excerpt(note))

  defp with_note(line, _action, _meta), do: line

  defp text("projects.assignment_created", c),
    do: gettext("%{actor} gave you a task: “%{task}”", actor: c.actor, task: c.task)

  defp text("projects.assignment_updated", c),
    do: gettext("%{actor} changed your task “%{task}”", actor: c.actor, task: c.task)

  defp text("projects.assignment_started", c),
    do: gettext("%{actor} started your task “%{task}”", actor: c.actor, task: c.task)

  defp text("projects.assignment_completed", c),
    do: gettext("%{actor} marked your task “%{task}” done", actor: c.actor, task: c.task)

  # The reason is shown whole in the quote block (`with_quote/4`).
  defp text("projects.assignment_reopened", %{meta: %{"quote" => %{}}} = c),
    do: gettext("%{actor} reopened your task “%{task}”", actor: c.actor, task: c.task)

  defp text("projects.assignment_reopened", %{meta: %{"reason" => reason}} = c)
       when is_binary(reason) and reason != "" do
    gettext("%{actor} reopened “%{task}”: “%{reason}”",
      actor: c.actor,
      task: c.task,
      reason: excerpt(reason)
    )
  end

  defp text("projects.assignment_reopened", c),
    do: gettext("%{actor} reopened your task “%{task}”", actor: c.actor, task: c.task)

  defp text("projects.assignment_ready", %{meta: %{"met" => met}} = c) when is_list(met) do
    # Titled here, in the reader's locale, as the page titles them.
    titles =
      Enum.map_join(met, ", ", fn m ->
        PhoenixKitProjects.Checks.shown_title(%{
          title: m["title"],
          mode: m["mode"],
          check_key: m["check_key"],
          params: m["params"]
        })
      end)

    gettext("“%{task}”: “%{condition}” is met", task: c.task, condition: titles)
  end

  # Without `"after"`: what was done lies in a project the reader may not open.
  defp text("projects.assignment_ready", %{meta: %{"resume" => true, "more" => n} = meta} = c)
       when is_integer(n) and n > 0 and not is_map_key(meta, "after") do
    ngettext(
      "Go on with “%{task}” and 1 more task",
      "Go on with “%{task}” and %{count} more tasks",
      n,
      task: c.task
    )
  end

  defp text("projects.assignment_ready", %{meta: %{"resume" => true} = meta} = c)
       when not is_map_key(meta, "after"),
       do: gettext("Go on with “%{task}”", task: c.task)

  defp text("projects.assignment_ready", %{meta: %{"resume" => true, "more" => n}} = c)
       when is_integer(n) and n > 0 do
    ngettext(
      "Go on with “%{task}” and 1 more task — “%{after}” is done again",
      "Go on with “%{task}” and %{count} more tasks — “%{after}” is done again",
      n,
      task: c.task,
      after: c.meta["after"] || ""
    )
  end

  defp text("projects.assignment_ready", %{meta: %{"resume" => true}} = c) do
    gettext("Go on with “%{task}” — “%{after}” is done again",
      task: c.task,
      after: c.meta["after"] || ""
    )
  end

  defp text("projects.assignment_ready", %{meta: %{"after" => after_task, "more" => n}} = c)
       when is_binary(after_task) and after_task != "" and is_integer(n) and n > 0 do
    # The status's own name, as on the button and the setting line (the
    # boss, 2026-11-18).
    ngettext(
      "“%{task}” and 1 more task can be started — “%{after}” is done",
      "“%{task}” and %{count} more tasks can be started — “%{after}” is done",
      n,
      task: c.task,
      after: after_task
    )
  end

  defp text("projects.assignment_ready", %{meta: %{"after" => after_task}} = c)
       when is_binary(after_task) and after_task != "" do
    gettext("“%{task}” can be started — “%{after}” is done", task: c.task, after: after_task)
  end

  defp text("projects.assignment_ready", %{meta: %{"more" => n}} = c)
       when is_integer(n) and n > 0 do
    ngettext(
      "“%{task}” and 1 more task can be started",
      "“%{task}” and %{count} more tasks can be started",
      n,
      task: c.task
    )
  end

  defp text("projects.assignment_ready", c),
    do: gettext("“%{task}” can be started", task: c.task)

  defp text("projects.assignment_on_hold", %{meta: %{"more" => n} = meta} = c)
       when is_integer(n) and n > 0 and not is_map_key(meta, "after") do
    ngettext(
      "On hold: “%{task}” and 1 more task — %{actor} reopened work before them",
      "On hold: “%{task}” and %{count} more tasks — %{actor} reopened work before them",
      n,
      task: c.task,
      actor: c.actor
    )
  end

  defp text("projects.assignment_on_hold", %{meta: meta} = c)
       when not is_map_key(meta, "after") do
    gettext("On hold: “%{task}” — %{actor} reopened work before it",
      task: c.task,
      actor: c.actor
    )
  end

  defp text("projects.assignment_on_hold", %{meta: %{"more" => n}} = c)
       when is_integer(n) and n > 0 do
    ngettext(
      "On hold: “%{task}” and 1 more task — %{actor} reopened “%{after}”",
      "On hold: “%{task}” and %{count} more tasks — %{actor} reopened “%{after}”",
      n,
      task: c.task,
      actor: c.actor,
      after: c.meta["after"] || ""
    )
  end

  defp text("projects.assignment_on_hold", c) do
    gettext("On hold: “%{task}” — %{actor} reopened “%{after}”",
      task: c.task,
      actor: c.actor,
      after: c.meta["after"] || ""
    )
  end

  defp text("projects.assignment_reassigned", %{meta: %{"role" => "new"}} = c),
    do: gettext("%{actor} gave you a task: “%{task}”", actor: c.actor, task: c.task)

  defp text("projects.assignment_reassigned", %{meta: %{"to" => to}} = c)
       when is_binary(to) and to != "" do
    gettext("%{actor} handed “%{task}” to %{to}", actor: c.actor, task: c.task, to: to)
  end

  defp text("projects.assignment_reassigned", c),
    do: gettext("%{actor} took “%{task}” off you", actor: c.actor, task: c.task)

  defp text("projects.assignment_removed", c),
    do: gettext("%{actor} removed your task “%{task}”", actor: c.actor, task: c.task)

  # With the words in the quote block, the line names the act only: the
  # block is what a reader who lost access does not get (zai). A core
  # without the block keeps the excerpt in the line (the clauses below).
  defp text("projects.comment_added", %{meta: %{"quote" => %{}}} = c) do
    case {c.subject, c.meta["note"]} do
      {%Assignment{}, "redirect"} ->
        gettext("%{actor} changed the direction of “%{task}”", actor: c.actor, task: c.task)

      {%Assignment{}, note} when is_binary(note) ->
        gettext("%{actor} added a note to “%{task}”", actor: c.actor, task: c.task)

      {%Assignment{}, _} ->
        gettext("%{actor} commented on “%{task}”", actor: c.actor, task: c.task)

      _ ->
        gettext("%{actor} commented on %{project}", actor: c.actor, project: c.project)
    end
  end

  defp text(
         "projects.comment_added",
         %{subject: %Assignment{}, meta: %{"note" => "redirect"}} = c
       ) do
    gettext("%{actor} changed the direction of “%{task}”: “%{text}”",
      actor: c.actor,
      task: c.task,
      text: c.meta["excerpt"] || ""
    )
  end

  defp text("projects.comment_added", %{subject: %Assignment{}, meta: %{"note" => _}} = c) do
    gettext("%{actor} added a note to “%{task}”: “%{text}”",
      actor: c.actor,
      task: c.task,
      text: c.meta["excerpt"] || ""
    )
  end

  defp text("projects.comment_added", %{subject: %Assignment{}} = c) do
    gettext("%{actor} on “%{task}”: “%{text}”",
      actor: c.actor,
      task: c.task,
      text: c.meta["excerpt"] || ""
    )
  end

  defp text("projects.comment_added", c) do
    gettext("%{actor} on %{project}: “%{text}”",
      actor: c.actor,
      project: c.project,
      text: c.meta["excerpt"] || ""
    )
  end

  # Added because a task was given to them (`Members.admit_assignees/3`).
  defp text("projects.member_added", %{meta: %{"via" => "assignment", "task" => task}} = c)
       when is_binary(task) and task != "",
       do:
         gettext("You were added to %{project} — you're assigned “%{task}”",
           project: c.project,
           task: task
         )

  defp text("projects.member_added", c),
    do: gettext("%{actor} added you to %{project}", actor: c.actor, project: c.project)

  defp text("projects.member_role_changed", c),
    do: gettext("%{actor} changed your role in %{project}", actor: c.actor, project: c.project)

  defp text("projects.member_removed", c),
    do: gettext("%{actor} removed you from %{project}", actor: c.actor, project: c.project)

  defp text(_action, c),
    do: gettext("%{actor} updated %{project}", actor: c.actor, project: c.project)

  defp icon("projects.assignment_ready"), do: "hero-arrow-right-circle"
  defp icon("projects.assignment_on_hold"), do: "hero-pause-circle"
  defp icon("projects.assignment_completed"), do: "hero-check-circle"
  defp icon("projects.assignment_reopened"), do: "hero-arrow-uturn-left"
  defp icon("projects.assignment_started"), do: "hero-play-circle"
  defp icon("projects.assignment_reassigned"), do: "hero-arrows-right-left"
  defp icon("projects.assignment_removed"), do: "hero-trash"
  defp icon("projects.comment_added"), do: "hero-chat-bubble-left-right"
  defp icon("projects.member_" <> _), do: "hero-user-group"
  defp icon(_), do: "hero-clipboard-document-list"

  @doc """
  Core's `visible` check for this module's notification type: whether the
  reader may still open the project the notice is about, asked when an email
  or Telegram message goes out (a queued comment must not reach someone who
  lost access since). A membership notice is about the reader's own access
  and is always visible: a removed member is told although they are out.
  """
  @spec still_visible?(term(), term()) :: boolean()
  def still_visible?(%{activity: %{action: "projects.member_" <> _}}, _user), do: true

  def still_visible?(
        %{activity: %{resource_type: type, resource_uuid: uuid} = activity},
        %{uuid: user_uuid}
      )
      when is_binary(uuid) and is_binary(user_uuid) do
    project =
      case type do
        "assignment" ->
          case Projects.get_assignment(uuid) do
            %Assignment{} = a -> project_of(a)
            # A removal's task is gone by the time its notice goes out
            # ("X removed your task" is written after the delete): the
            # project it was in is on the entry (`notify/3` writes it).
            _ -> removed_task_project(activity)
          end

        "project" ->
          Projects.get_project(uuid)

        _ ->
          nil
      end

    case project do
      %Project{} = p -> may_view?(user_uuid, p)
      _ -> false
    end
  end

  def still_visible?(_notification, _user), do: false

  defp removed_task_project(%{action: "projects.assignment_removed", metadata: %{} = meta}) do
    case meta["project_uuid"] do
      project_uuid when is_binary(project_uuid) -> Projects.get_project(project_uuid)
      _ -> nil
    end
  end

  defp removed_task_project(_activity), do: nil

  # The task's key and name ("ACME-12 · Fit the doors"), or the project's
  # name — what the email's subject and Telegram's first line show.
  defp title("projects.assignment_removed", %Assignment{} = a, lang),
    do: project_title(project_of(a), lang)

  defp title(_action, %Assignment{} = a, lang) do
    name = Assignment.label(a, lang)

    case Assignment.row_ref(a) do
      ref when is_binary(ref) and ref != "" -> "#{ref} · #{name}"
      _ -> name
    end
  rescue
    _ -> nil
  end

  defp title(_action, %Project{} = p, lang), do: project_title(p, lang)

  defp project_title(%Project{} = p, lang), do: project_name(p, lang)
  defp project_title(_p, _lang), do: nil

  defp action_label("projects.assignment_removed", _subject), do: gettext("Open project")
  defp action_label(_action, %Assignment{}), do: gettext("Open task")
  defp action_label(_action, %Project{}), do: gettext("Open project")

  # A comment's notice opens on the comment, where its thread is mounted:
  # the project's Comments tab for a project's discussion (the project page
  # itself may show none), the task's AI notes for a note (the task opens
  # on its discussion otherwise), the task's discussion for a comment. Its
  # anchor replaces the row's — one fragment only: the thread's
  # JumpToComment hook matches the whole hash, and `#task-X#pk-comment-Y`
  # matched nothing.
  defp link("projects.comment_added", subject, %{"comment" => comment} = meta)
       when is_binary(comment) do
    base =
      case {subject, meta} do
        {%Project{} = p, _} ->
          Paths.project_comments(p)

        {%Assignment{} = a, %{"note" => note}} when is_binary(note) ->
          a |> link() |> without_fragment() |> with_query("task_tab=notes")

        _ ->
          subject |> link() |> without_fragment()
      end

    base <> "#pk-comment-" <> comment
  end

  defp link(action, subject, _meta), do: link(action, subject)

  # The admin page is closed to someone without the `projects` permission:
  # their notice leads to the project on My Projects.
  defp reachable_link(recipient, action, subject, meta) do
    link = link(action, subject, meta)

    # By uuid: dialyzer reads a built scope's MapSet wrongly.
    if recipient && not Authz.module_reacher?(recipient.uuid),
      do: member_link(subject, link),
      else: link
  end

  # The task named to the page, and the admin link's anchor. A removed task
  # has neither.
  defp member_link(subject, admin_link) do
    page =
      case {subject, admin_link =~ "task="} do
        {%Assignment{project_uuid: project_uuid, uuid: uuid}, true} ->
          Paths.member_project(project_uuid) <> "&task=" <> uuid

        {%Assignment{project_uuid: project_uuid}, false} ->
          Paths.member_project(project_uuid)

        {%Project{uuid: uuid}, _} ->
          Paths.member_project(uuid)
      end

    case String.split(admin_link, "#", parts: 2) do
      [_, anchor] -> page <> "#" <> anchor
      _ -> page
    end
  end

  # The host's own page for this notice and its reader, else `fallback`
  # (`notice_path/3`'s contract), asked in the reader's language.
  @notice_path :phoenix_kit_project_notice_path

  defp host_link(subject, recipient, fallback, lang) do
    case Enum.filter(Registry.config_providers(), &function_exported?(&1, @notice_path, 3)) do
      [] ->
        fallback

      providers ->
        path =
          RecipientLocale.in_locale(lang, fn -> first_path(providers, subject, recipient) end)

        if local_path?(path), do: path, else: fallback
    end
  end

  # The first answer that is not nil, a provider that fails passed over.
  defp first_path(providers, subject, recipient) do
    {root, assignment} = notice_subject(subject)

    Enum.find_value(providers, fn provider ->
      try do
        apply(provider, @notice_path, [root, assignment, recipient])
      catch
        _, _ -> nil
      end
    end)
  catch
    _, _ -> nil
  end

  # The project at the top of the tree, and the task (nil for a project's).
  defp notice_subject(%Assignment{} = a), do: {root_of(a.project_uuid), a}
  defp notice_subject(%Project{} = p), do: {root_of(p.uuid) || p, nil}

  defp root_of(project_uuid) do
    case Projects.parent_chain(project_uuid) do
      [root | _] -> root
      [] -> Projects.get_project(project_uuid)
    end
  end

  defp local_path?("/" <> rest),
    do: not String.starts_with?(rest, "/") and not String.match?(rest, ~r/[\\\x00-\x1f]/)

  defp local_path?(_), do: false

  defp without_fragment(url), do: url |> String.split("#", parts: 2) |> hd()

  defp with_query(url, pair),
    do: if(String.contains?(url, "?"), do: url <> "&" <> pair, else: url <> "?" <> pair)

  defp link("projects.assignment_removed", %Assignment{} = a), do: Paths.project(a.project_uuid)
  defp link(_action, subject), do: link(subject)

  defp link(%Assignment{project: %Project{} = p} = a), do: Paths.task(p, a)
  defp link(%Assignment{} = a), do: Paths.task(a.project_uuid, a)
  defp link(%Project{} = p), do: Paths.project(p)

  # The task a hand-off names as done, in the reader's language (the row
  # keeps the primary name, like every audit row).
  defp localize_after(%{"after_uuid" => uuid} = meta, lang) when is_binary(uuid) do
    case Projects.get_assignment(uuid) do
      %Assignment{} = a ->
        case Assignment.label(a, lang) do
          label when is_binary(label) and label != "" -> Map.put(meta, "after", label)
          _ -> meta
        end

      _ ->
        meta
    end
  end

  defp localize_after(meta, _lang), do: meta

  @doc """
  A task's or project's name as a notice and the history say it, in `lang`
  (the current content language when nil).
  """
  @spec subject_label(Assignment.t() | Project.t(), String.t() | nil) :: String.t()
  def subject_label(subject, lang \\ nil)

  def subject_label(%Assignment{} = a, lang),
    do: Assignment.label(a, lang || L10n.current_content_lang()) || ""

  def subject_label(%Project{} = p, lang), do: project_name(p, lang)

  defp primary_label(%Assignment{} = a), do: Assignment.label(a) || ""
  defp primary_label(%Project{name: name}), do: name || ""

  defp primary_project_name(%Assignment{project: %Project{name: name}}), do: name || ""
  defp primary_project_name(%Project{name: name}), do: name || ""
  defp primary_project_name(_), do: ""

  defp project_name(%Assignment{project: %Project{} = p}, lang), do: project_name(p, lang)

  defp project_name(%Assignment{project_uuid: uuid}, lang) do
    case Projects.get_project(uuid) do
      %Project{} = p -> project_name(p, lang)
      _ -> ""
    end
  end

  defp project_name(%Project{} = p, lang),
    do: Project.localized_name(p, lang || L10n.current_content_lang())

  @doc "The actor's name for a line: their staff/account name, else \"Someone\"."
  @spec actor_name(binary() | nil) :: String.t()
  def actor_name(uuid) when is_binary(uuid) do
    case Auth.get_user(uuid) do
      %User{} = user -> User.display_name(user)
      _ -> gettext("Someone")
    end
  end

  def actor_name(_), do: gettext("Someone")

  @doc "A comment or reason cut to one readable line."
  @spec excerpt(String.t() | nil) :: String.t()
  def excerpt(nil), do: ""

  def excerpt(text) when is_binary(text) do
    plain =
      text
      |> Token.to_plain_text()
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if String.length(plain) > @excerpt_length,
      do: String.slice(plain, 0, @excerpt_length - 1) <> "…",
      else: plain
  end
end
