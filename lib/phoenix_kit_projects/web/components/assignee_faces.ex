defmodule PhoenixKitProjects.Web.Components.AssigneeFaces do
  @moduledoc """
  Who has a task, as faces (the boss, 2026-10-29): a person's profile
  picture, or a small overlapping stack for a team or a department with
  "+N" for the rest: core's `user_avatar_group` (pictures uploaded, OAuth,
  Gravatar, then coloured initials); a staff person without an account
  shows their initials. Fed by `PhoenixKitProjects.Assignees.faces/2`.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias PhoenixKitWeb.Components.Core.UserInfo

  attr(:faces, :map, default: nil, doc: "`%{faces: [...], extra: n}` or nil")
  attr(:size, :string, default: "xs", values: ~w(xs sm))
  attr(:class, :any, default: nil)

  def assignee_faces(%{faces: nil} = assigns), do: ~H""
  def assignee_faces(%{faces: %{faces: []}} = assigns), do: ~H""

  # Core's avatar group: pictures (uploaded, OAuth, Gravatar, then coloured
  # initials), user-less initials, the overlap, "+N" and the names in the
  # title. `max` is the faces given: `Assignees.faces/2` already capped them.
  def assignee_faces(assigns) do
    ~H"""
    <UserInfo.user_avatar_group
      people={@faces.faces}
      extra={@faces.extra}
      max={length(@faces.faces)}
      size={@size}
      gravatar
      class={@class}
    />
    """
  end

  @doc """
  An assignee shown: the faces (or, without them, the kind's icon) and the
  name — the way the assignee picker's chip shows the one chosen. No
  "Person:" / "Team:" before it (the boss, 2026-10-30): the face or the
  icon already says which kind it is. Nothing when nobody is assigned.

  `a` is an assignment or a project — every one of its assignees (V29,
  V30), names joined; `faces` is its entry from `Assignees.faces/2`.
  """
  attr(:a, :map, required: true)
  attr(:faces, :map, default: nil)
  attr(:size, :string, default: "xs", values: ~w(xs sm))
  attr(:class, :any, default: nil)

  # One person with an account is core's person chip (Max, 2026-11-25: a
  # tag in a description and an assignee read the same; a click opens their
  # card). Several people (a team, a department, a set) keep the stack and
  # carry `data-people`, so a click opens the side drawer with each of them.
  def assignee_shown(assigns) do
    kind = kind(assigns.a)

    assigns =
      assigns
      |> assign(:kind, kind)
      |> assign(:single, single_user(kind, assigns.faces))
      |> assign(:people, people_uuids(assigns.faces))

    ~H"""
    <span :if={@kind && @single} class={["inline-flex min-w-0", @class]}>
      <.single_chip face={@single} />
    </span>
    <span
      :if={@kind && !@single}
      class={["inline-flex items-center gap-1.5 min-w-0", @people != "" && "cursor-pointer", @class]}
      data-people={@people != "" && @people}
    >
      <.assignee_faces faces={@faces} size={@size} />
      <.icon :if={no_faces?(@faces)} name={kind_icon(@kind)} class="w-3.5 h-3.5 shrink-0 opacity-70" />
      <span class="truncate">{PhoenixKitProjects.Web.Helpers.assignee_label(@a)}</span>
    </span>
    """
  end

  # Core's chip (3.10.0, inside the floor): one look for a person in text and lists.
  defp single_chip(assigns) do
    ~H"""
    <UserInfo.person_chip
      person={@face.user}
      name={@face.name}
      uuid={@face.user.uuid}
      title={@face.name}
    />
    """
  end

  defp single_user(:person, %{faces: [%{user: %{uuid: _} = _user} = face], extra: 0}), do: face
  defp single_user(_kind, _faces), do: nil

  defp people_uuids(%{user_uuids: uuids}), do: Enum.join(uuids, ",")

  defp people_uuids(_), do: ""

  # From the keys, never from a translated label: the kind picks the icon
  # in every language. Several assignees show the people icon.
  defp kind(a) do
    case PhoenixKitProjects.People.assignee_keys(a) do
      [] -> nil
      [{kind, _}] -> String.to_existing_atom(kind)
      _several -> :team
    end
  end

  defp kind_icon(:team), do: "hero-users"
  defp kind_icon(:department), do: "hero-building-office"
  defp kind_icon(_), do: "hero-user"

  defp no_faces?(%{faces: [_ | _]}), do: false
  defp no_faces?(_), do: true

  @doc false
  def initials(name) do
    name
    |> to_string()
    |> String.split(~r/[\s@._-]+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join(&String.first/1)
    |> String.upcase()
    |> case do
      "" -> "?"
      i -> i
    end
  end
end
