defmodule PhoenixKitProjects.Integration.InvoiceReleaseTest do
  @moduledoc """
  Hours billed on an invoice Billing voided come back (D11, 2026-12-26).
  Before, a ref was insert-only: the hours of a voided draft stayed
  "invoiced" — locked and never billed again — for good.

  Billing is not a dependency: `Test.FakeBilling` answers for it.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.{Invoicing, Ledger}
  alias PhoenixKitProjects.Invoicing.BillingEvents
  alias PhoenixKitProjects.Test.FakeBilling

  setup do
    FakeBilling.use!()
    {:ok, project: fixture_project()}
  end

  defp bill!(project, entries) do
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

    invoice_uuid
  end

  defp invoice!(uuid, attrs),
    do:
      FakeBilling.put_invoice(
        Map.merge(%{uuid: uuid, metadata: %{"source_type" => "phoenix_kit_projects"}}, attrs)
      )

  defp released_logs(project) do
    import Ecto.Query

    from(a in PhoenixKit.Activity.Entry,
      where: a.action == "projects.invoice_released" and a.resource_uuid == ^project.uuid
    )
    |> RepoHelper.repo().all()
  end

  describe "release/3 (the owner's button)" do
    test "a void invoice gives its hours back, editable and billable again", %{project: project} do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      {:ok, b} = Ledger.log_time(project, 30, billable: true)
      inv = bill!(project, [a, b])
      invoice!(inv, %{status: "void", invoice_number: "INV-7"})

      assert Invoicing.uninvoiced_entries(project.uuid) == []
      assert [%{invoice_uuid: ^inv, entries: 2, minutes: 90.0}] = Invoicing.invoices(project.uuid)

      assert {:ok, %{entries: 2, minutes: 90.0}} =
               Invoicing.release(project, inv, actor_uuid: nil)

      refute Invoicing.invoiced?(a.uuid)
      assert {:ok, _} = Ledger.update_time(a, 45)
      assert length(Invoicing.uninvoiced_entries(project.uuid)) == 2
      assert Invoicing.invoices(project.uuid) == []

      assert [log] = released_logs(project)
      assert log.metadata["invoice_uuid"] == inv
      assert log.metadata["invoice_number"] == "INV-7"
      assert Enum.sort(log.metadata["entry_uuids"]) == Enum.sort([a.uuid, b.uuid])
      assert log.metadata["reason"] == "voided"
      assert log.metadata["via"] == "page"

      # a second click releases nothing and logs nothing
      assert {:error, :nothing_to_release} = Invoicing.release(project, inv)
      assert length(released_logs(project)) == 1
    end

    test "an open invoice, sent, paid or a draft, keeps its hours", %{project: project} do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      inv = bill!(project, [a])

      for status <- ~w(draft sent overdue paid) do
        invoice!(inv, %{status: status})
        assert {:error, :open} = Invoicing.release(project, inv)
      end

      assert Invoicing.invoiced?(a.uuid)
    end

    test "a draft in Billing's trash keeps its hours: it can still be restored",
         %{project: project} do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      inv = bill!(project, [a])
      invoice!(inv, %{status: "draft", trashed_at: DateTime.utc_now()})

      assert {:error, :trashed} = Invoicing.release(project, inv)
      assert Invoicing.invoiced?(a.uuid)
    end

    test "an invoice Billing has no record of gives its hours back", %{project: project} do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      inv = bill!(project, [a])

      assert {:ok, %{entries: 1}} = Invoicing.release(project, inv)
      assert [%{metadata: %{"reason" => "missing"}}] = released_logs(project)
    end

    test "a Billing that cannot be read releases nothing", %{project: project} do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      inv = bill!(project, [a])
      FakeBilling.fail!()

      assert {:error, :billing_unavailable} = Invoicing.release(project, inv)
      assert Invoicing.invoiced?(a.uuid)
    end

    test "another project's invoice releases nothing here", %{project: project} do
      other = fixture_project()
      {:ok, a} = Ledger.log_time(other, 60, billable: true)
      inv = bill!(other, [a])
      invoice!(inv, %{status: "void"})

      assert {:error, :nothing_to_release} = Invoicing.release(project, inv)
      assert Invoicing.invoiced?(a.uuid)
    end
  end

  describe "Billing's :voided event" do
    test "a never-sent effort draft voided in Billing gives its hours back", %{project: project} do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      inv = bill!(project, [a])
      invoice = invoice!(inv, %{status: "void"})

      assert :ok = BillingEvents.handle_invoice_event(:voided, invoice)
      refute Invoicing.invoiced?(a.uuid)
      assert [%{metadata: %{"via" => "billing", "reason" => "voided"}}] = released_logs(project)

      # at-least-once: a second delivery is a no-op
      assert :ok = BillingEvents.handle_invoice_event(:voided, invoice)
      assert length(released_logs(project)) == 1
    end

    test "a voided invoice that was sent keeps its hours for a person to decide",
         %{project: project} do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      inv = bill!(project, [a])
      invoice = invoice!(inv, %{status: "void", sent_at: DateTime.utc_now()})

      assert :ok = BillingEvents.handle_invoice_event(:voided, invoice)
      assert Invoicing.invoiced?(a.uuid)

      # …and the button still can
      assert {:ok, _} = Invoicing.release(project, inv)
    end

    test "a refund, or someone else's invoice, changes nothing", %{project: project} do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      inv = bill!(project, [a])
      refunded = invoice!(inv, %{status: "void"})

      assert :ok = BillingEvents.handle_invoice_event(:refunded, refunded)
      assert :ok = BillingEvents.handle_invoice_event(:voided, %{refunded | metadata: %{}})
      assert Invoicing.invoiced?(a.uuid)
    end

    test "a release that fails is answered as an error, so Billing tries again", %{
      project: project
    } do
      {:ok, a} = Ledger.log_time(project, 60, billable: true)
      inv = bill!(project, [a])
      invoice = invoice!(inv, %{status: "void", sent_at: nil})

      RepoHelper.repo().query!("""
      CREATE FUNCTION pg_temp.refuse_release() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN RAISE EXCEPTION 'refused'; END $$
      """)

      RepoHelper.repo().query!("""
      CREATE TRIGGER refuse_release BEFORE DELETE ON phoenix_kit_project_invoiced_entries
      FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_release()
      """)

      assert {:error, :release_failed} = BillingEvents.handle_invoice_event(:voided, invoice)
      assert Invoicing.invoiced?(a.uuid)
    end

    test "the module registers the handler for Billing to find" do
      assert BillingEvents in PhoenixKitProjects.billing_invoice_event_handlers()
    end
  end
end
