defmodule PhoenixKitProjects.Web.Components.RowMenu do
  @moduledoc """
  Core's `<.table_row_menu>` with items a finger can hit: below 640 px each is
  at least 44 px high. Same attributes, slots and items; use it for every ⋮
  menu of this module.

  Core draws an item about 36 px high and gives its list no class of its own,
  and an open menu is moved to `<body>`, out of reach of a class around it. So
  the items stand in a group inside the list, and the group carries the class.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitWeb.Components.Core.TableRowMenu, only: [table_row_menu: 1]

  attr(:id, :string, required: true)
  attr(:label, :string, default: nil, doc: "The button's name; \"Actions\" without it.")
  attr(:trigger_class, :string, default: nil)
  attr(:trigger_size, :string, default: "xs")
  slot(:inner_block, required: true)
  slot(:trigger)

  def row_menu(assigns) do
    ~H"""
    <.table_row_menu id={@id} label={@label || gettext("Actions")} trigger_class={@trigger_class} trigger_size={@trigger_size}>
      <:trigger :if={@trigger != []}>{render_slot(@trigger)}</:trigger>
      <.row_menu_group class="max-sm:[&_[role=menuitem]]:min-h-11">{render_slot(@inner_block)}</.row_menu_group>
    </.table_row_menu>
    """
  end

  @doc """
  What a menu item does, `off?` or not: its events, or nothing to press for one
  that is greyed out. Such an item is not `disabled`: the arrow keys reach it, and
  a screen reader says that it is off and why.
  """
  @spec item_action(boolean(), keyword() | map()) :: keyword() | map()
  def item_action(true, _events), do: ["aria-disabled": "true"]
  def item_action(false, events), do: events

  attr(:class, :string, default: nil)
  attr(:item_class, :string, default: nil, doc: "On the entry around the group.")
  slot(:inner_block, required: true)

  @doc """
  Items of a menu under one class: `item_class="sm:hidden"` for those only a
  phone needs.
  """
  def row_menu_group(assigns) do
    ~H"""
    <li role="none" class={@item_class}>
      <ul role="group" class={@class}>
        {render_slot(@inner_block)}
      </ul>
    </li>
    """
  end
end
