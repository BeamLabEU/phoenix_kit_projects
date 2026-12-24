defmodule PhoenixKitProjects.Web.Components.StepWaits do
  @moduledoc """
  What holds a step back, as the page says it: the caption under the step
  (`Web.GateHints`). It is the reason to read, not an alarm, so it stands in
  the page's text colour behind a lock; the yellow of a warning was too pale
  to read on a light page.
  """

  use Phoenix.Component

  import PhoenixKitWeb.Components.Core.Icon

  attr(:id, :string, required: true)
  attr(:text, :string, required: true)
  attr(:class, :any, default: nil)

  def step_waits(assigns) do
    ~H"""
    <span
      id={@id}
      class={["flex max-w-full items-start gap-1 text-xs text-base-content whitespace-normal", @class]}
      data-step-waits
    >
      <.icon name="hero-lock-closed" class="w-3.5 h-3.5 shrink-0 mt-px" />
      <span class="min-w-0 text-left [overflow-wrap:anywhere]">{@text}</span>
    </span>
    """
  end
end
