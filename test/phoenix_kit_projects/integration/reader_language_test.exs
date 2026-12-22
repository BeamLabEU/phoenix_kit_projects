defmodule PhoenixKitProjects.Integration.ReaderLanguageTest do
  @moduledoc """
  Words that reach a reader in their own language: the names a refusal waits
  for (tasks and sub-projects, from their translations) and the title of a
  condition the system answers (made from its check, not the stored words).
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKit.Modules.Languages
  alias PhoenixKitProjects.{Checks, Gate, Projects}
  alias PhoenixKitProjects.Test.{FakeCheckProvider, Repo}
  alias PhoenixKitProjects.Web.Components.{CheckList, HistoryFeed}
  alias PhoenixKitProjects.Web.GateHints

  import PhoenixKitProjects.AssigneeFixtures, only: [task!: 2, task!: 5, subproject!: 2]
  import PhoenixKitProjects.LiveCase, only: [fake_scope: 1]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  defp french, do: Languages.put_request_locale("fr-FR")

  defp translate!(record, fields),
    do: Repo.update!(Ecto.Changeset.change(record, translations: %{"fr-FR" => fields}))

  describe "the names a refusal waits for" do
    setup do
      project = fixture_project(%{"start_mode" => "immediate"})
      {:ok, project} = PhoenixKitProjects.Features.set_flags(project, %{"strict_order" => true})

      first = task!(project, "Order the stone")
      translate!(first.task, %{"title" => "Commander la pierre"})

      {child, link} = subproject!(project, "Workshop")
      translate!(child, %{"name" => "Atelier"})

      second = task!(project, "Cut")
      {:ok, _} = Projects.add_dependency(second.uuid, first.uuid)
      {:ok, _} = Projects.add_dependency(second.uuid, link.uuid)

      reasons = Gate.transition_refusals(project.uuid, second, "in_progress")
      %{project: project, second: second, reasons: reasons}
    end

    test "are said in the reader's language, sub-projects too", ctx do
      french()
      text = Projects.refusal_text(ctx.reasons, fake_scope([]))
      assert text =~ "Commander la pierre"
      assert text =~ "Atelier"
      refute text =~ "Order the stone"

      rows = Projects.list_assignments(ctx.project.uuid)
      hints = GateHints.build(ctx.project, rows, fake_scope([]))
      assert hints.rows[ctx.second.uuid]["in_progress"].text =~ "Commander la pierre"
    end

    test "stay as stored for a caller that says so (the API)", ctx do
      french()
      text = Projects.refusal_text(ctx.reasons, :unrestricted, localize: false)
      assert text =~ "Order the stone"
      refute text =~ "Commander"
    end

    test "are not told of a project the reader cannot open", ctx do
      french()
      text = Projects.refusal_text(ctx.reasons, nil)
      refute text =~ "Commander"
      refute text =~ "Order the stone"
    end
  end

  describe "a condition the system answers" do
    setup do
      FakeCheckProvider.install(FakeCheckProvider.no("awaiting"))
      project = fixture_project(%{"start_mode" => "immediate"})

      row =
        task!(project, "Deliver", [], %{},
          checks: [
            %{
              "phase" => "finish",
              "title" => "stored words",
              "mode" => "system",
              "check_key" => "host.paid",
              "params" => %{"percent" => 70}
            },
            %{"phase" => "finish", "title" => "Typed by hand"}
          ],
          system_rights?: true
        )

      [system, manual] = Checks.list(row.uuid)
      # What the creator's language left in the row.
      system = Repo.update!(Ecto.Changeset.change(system, title: "Оплачено 70"))
      Process.put(:fake_locale, "et")
      %{project: project, row: row, system: system, manual: manual}
    end

    test "is titled from its check and params for the reader", ctx do
      assert Checks.shown_title(ctx.system) == "Makstud vähemalt 70 %"
      assert Checks.shown_title(ctx.manual) == "Typed by hand"
    end

    test "keeps the stored title when the check is undeclared or raises", ctx do
      assert Checks.shown_title(%{ctx.system | check_key: "host.gone"}) == "Оплачено 70"
      FakeCheckProvider.set_translate(:raise)
      assert Checks.shown_title(ctx.system) == "Оплачено 70"
    end

    test "in the list, the refusal and the hint", ctx do
      html =
        render_component(&CheckList.check_blocks/1,
          id: "checks",
          row_uuid: ctx.row.uuid,
          checks: Checks.list(ctx.row.uuid),
          names: %{},
          can_tick?: true
        )

      assert html =~ "Makstud vähemalt 70 %"
      assert html =~ "Typed by hand"
      refute html =~ "Оплачено 70"

      reasons = Gate.transition_refusals(ctx.project.uuid, ctx.row, "done")
      assert Projects.refusal_text(reasons, fake_scope([])) =~ "Makstud vähemalt 70 %"

      rows = Projects.list_assignments(ctx.project.uuid)
      hints = GateHints.build(ctx.project, rows, fake_scope([]))
      assert hints.rows[ctx.row.uuid]["done"].text =~ "Makstud vähemalt 70 %"

      assert Projects.refusal_text(reasons, :unrestricted, localize: false) =~ "Оплачено 70"
    end

    test "in the history, for the lines written from now on" do
      entry = %{
        action: "projects.check_ticked",
        meta: %{
          "via" => "system",
          "title" => "Оплачено 70",
          "check_key" => "host.paid",
          "params" => %{"percent" => 70}
        }
      }

      assert HistoryFeed.check_title(entry.meta) == "Makstud vähemalt 70 %"
      assert HistoryFeed.check_title(%{"title" => "Old line"}) == "Old line"
    end
  end
end
