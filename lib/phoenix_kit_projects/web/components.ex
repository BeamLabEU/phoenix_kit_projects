defmodule PhoenixKitProjects.Web.Components do
  @moduledoc """
  Aggregator for the projects module's reusable UI components.

  `use PhoenixKitProjects.Web.Components` brings every component
  function into the caller's scope so templates can write
  `<.page_header>` / `<.empty_state>` / etc. without per-LV imports.

  Components live in `web/components/*.ex`; this module just imports
  them. Component contracts are intentionally tight (typed attrs,
  named slots) so a future move into core's
  `PhoenixKitWeb.Components.*` namespace is mechanical when a sibling
  module needs to reuse one.
  """

  defmacro __using__(_opts) do
    quote do
      import PhoenixKitProjects.Web.Components.PageHeader
      import PhoenixKitProjects.Web.Components.StatTile
      import PhoenixKitProjects.Web.Components.VizPalette
      import PhoenixKitProjects.Web.Components.TierPill
      import PhoenixKitProjects.Web.Components.RunningCard
      import PhoenixKitProjects.Web.Components.DerivedStatusBadge
      import PhoenixKitProjects.Web.Components.AssignmentStatusBadge
      import PhoenixKitProjects.Web.Components.AssigneeFilterPanel
      import PhoenixKitProjects.Web.Components.DayPopupModal
      import PhoenixKitProjects.Web.Components.WorkflowStatusFields
      import PhoenixKitProjects.Web.Components.SmartLink
      import PhoenixKitProjects.Web.Components.RowMenu
      import PhoenixKitProjects.Web.Components.SmartMenuLink
      import PhoenixKitProjects.Web.Components.PopupHost
      import PhoenixKitProjects.Web.Components.QuickAddComposer
      import PhoenixKitProjects.Web.Components.ApiTokenModal
      import PhoenixKitProjects.Web.Components.RefChip
      # What holds a step back, under its status.
      import PhoenixKitProjects.Web.Components.StepWaits
      # A task's conditions: the row's counter, the two ticked lists, the form's section.
      import PhoenixKitProjects.Web.Components.CheckList,
        only: [check_counter: 1, check_blocks: 1, checks_editor: 1, checks_forms: 1]

      # Who has a task, as profile pictures (a stack for a team).
      import PhoenixKitProjects.Web.Components.AssigneeFaces
      # A destructive action that asks through core's confirm modal.
      import PhoenixKitProjects.Web.Components.ConfirmAction, only: [confirm_action_modal: 1]
      # The "Move…" dialog (a project to another place in the tree).
      import PhoenixKitProjects.Web.Components.MoveProject, only: [move_project_modal: 1]
      # Renders @ and # mentions inside any free text, resolved for the
      # viewer looking at it.
      import PhoenixKitWeb.Components.Core.MentionText
      # Shared core AI-translate UI (button / modal / progress / hint) —
      # replaces the module-local AITranslateBar, now backed by core's
      # generic translation pipeline.
      import PhoenixKitAI.Components.AITranslate
    end
  end
end
