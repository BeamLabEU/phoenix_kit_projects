defmodule PhoenixKitProjects.Web.ProjectInvoicesLiveTest do
  @moduledoc """
  The project page's ⋮ Invoices dialog (D11, 2026-12-26): the drafts
  "Invoice effort" made, what Billing says of each, and "Release hours" for
  one Billing voided. There was no way back before: hours on a voided draft
  stayed invoiced for good.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Features, Invoicing, Ledger, Members}
  alias PhoenixKitProjects.Test.FakeBilling

  setup do
    FakeBilling.use!()
    project = fixture_project()
    {:ok, project} = Features.set_flags(project, %{"ledger" => true})
    {:ok, project: project}
  end

  defp bill!(project, entries, attrs) do
    invoice_uuid = Ecto.UUID.generate()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    RepoHelper.repo().insert_all(
      "phoenix_kit_project_invoiced_entries",
      Enum.map(entries, fn e ->
        %{
          entry_uuid: Ecto.UUID.dump!(e.uuid),
          project_uuid: Ecto.UUID.dump!(project.uuid),
          invoice_uuid: Ecto.UUID.dump!(invoice_uuid),
          inserted_at: now
        }
      end)
    )

    FakeBilling.put_invoice(Map.merge(%{uuid: invoice_uuid}, attrs))
    invoice_uuid
  end

  test "a voided invoice's hours are given back from the dialog", %{conn: conn, project: project} do
    {:ok, entry} = Ledger.log_time(project, 90, billable: true)
    inv = bill!(project, [entry], %{status: "void", invoice_number: "INV-42"})

    {:ok, view, html} =
      live(put_test_scope(conn, fake_scope()), "/en/admin/projects/#{project.uuid}")

    # in the ⋮ menu although the billing extension is off: a ref names the project
    assert html =~ ~s(phx-click="open_invoices")

    html = render_click(view, "open_invoices", %{})
    assert html =~ "INV-42"
    assert html =~ "Release hours"

    render_click(view, "ask_release_invoice", %{"invoice" => inv})
    html = render_click(view, "release_invoice_hours", %{"invoice" => inv})

    assert html =~ "billable again"
    refute Invoicing.invoiced?(entry.uuid)
  end

  test "a draft in Billing's trash offers no release, only the way to do it",
       %{conn: conn, project: project} do
    {:ok, entry} = Ledger.log_time(project, 60, billable: true)
    inv = bill!(project, [entry], %{status: "draft", trashed_at: DateTime.utc_now()})

    {:ok, view, _html} =
      live(put_test_scope(conn, fake_scope()), "/en/admin/projects/#{project.uuid}")

    html = render_click(view, "open_invoices", %{})
    assert html =~ "Restore it in Billing, then void it"
    refute html =~ "ask_release_invoice"

    # a crafted click is refused by the context too
    render_click(view, "release_invoice_hours", %{"invoice" => inv})
    assert Invoicing.invoiced?(entry.uuid)
  end

  test "someone without :edit_settings cannot release", %{conn: conn, project: project} do
    {:ok, entry} = Ledger.log_time(project, 60, billable: true)
    inv = bill!(project, [entry], %{status: "void"})

    {:ok, user} =
      Auth.register_user(%{
        email: "member-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    {:ok, _} = Members.add_member(project, user.uuid, role: "member")
    scope = fake_scope(user_uuid: user.uuid, roles: [], permissions: ["projects"])

    {:ok, view, html} = live(put_test_scope(conn, scope), "/en/admin/projects/#{project.uuid}")
    refute html =~ "open_invoices"

    render_click(view, "release_invoice_hours", %{"invoice" => inv})
    assert Invoicing.invoiced?(entry.uuid)
  end
end
