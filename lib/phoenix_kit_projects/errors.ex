defmodule PhoenixKitProjects.Errors do
  @moduledoc """
  Atom → translated-string dispatcher for Projects context errors.

  Context functions return `{:error, atom}` (or `{:error, %Ecto.Changeset{}}`
  for changeset errors); LiveViews call `Errors.message/1` at the
  presentation boundary to translate the atom into a flash-ready
  user-facing string.

  Keeping the dispatcher here means:

  1. Translation files only need to know about the literal strings
     in this module — the gettext extractor sees the literals at the
     `gettext(...)` call site of each branch.
  2. Context functions stay storage-agnostic (no `gettext` calls in
     `lib/phoenix_kit_projects/projects.ex`); LiveViews are the one
     place that turns intent into copy.
  3. Future changes to wording happen in one place; new error
     conditions get a new atom + a new branch here.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  @typedoc """
  Atoms that the Projects context returns inside `{:error, atom}` tuples.
  Adding a new atom requires adding a `message/1` branch below — the
  generic-fallback then never fires for known shapes.
  """
  @type error_atom ::
          :not_found
          | :template_not_found
          | :task_not_found
          | :parent_not_found
          | :parent_archived
          | :not_root_template
          | :template_archived
          | :self
          | :too_deep
          | :subprojects_off
          | :missing_child_project
          | :stale

  @doc """
  Translates a Projects error atom into a user-facing message.

  Defaults to a generic fallback for unknown atoms so callers always
  get a renderable string (no raised pattern-match) — but a fallback
  that fires in production is a sign that a context fn returned an
  atom this module doesn't know about, and should be added here.
  """
  @spec message(error_atom() | atom()) :: String.t()
  def message(:not_found), do: gettext("Record not found.")

  def message(:template_not_found),
    do: gettext("Template not found — it may have been deleted.")

  def message(:task_not_found),
    do: gettext("Task not found — it may have been deleted.")

  # What `Projects.insert_template_copy/3` refuses with.
  def message(:parent_not_found), do: gettext("That project no longer exists.")

  def message(:parent_archived),
    do: gettext("This project is archived: nothing can be added to it.")

  def message(:not_root_template), do: gettext("This is not a template of the library.")
  def message(:template_archived), do: gettext("This template is archived.")

  def message(:self),
    do: gettext("A template cannot be inserted into itself or into what it is part of.")

  def message(:too_deep),
    do: gettext("Sub-projects are nested too deeply: a block of this template does not fit here.")

  def message(:subprojects_off), do: gettext("This feature is turned off for this project.")

  def message(:missing_child_project),
    do: gettext("The template changed while it was being copied. Try again.")

  # A task that is not where, or not what, the caller's copy says.
  def message(:stale),
    do: gettext("The task has changed since this page was opened. Reload it and try again.")

  def message(_other), do: gettext("Something went wrong. Please try again.")
end
