defmodule PhoenixKitProjects.Invoicing.BillingEvents do
  @moduledoc """
  Billing's durable invoice events (`PhoenixKitBilling.InvoiceEvents`,
  billing ≥ 0.17.0), registered through
  `PhoenixKitProjects.billing_invoice_event_handlers/0`. Duck-typed: Billing
  is not a dependency, and an older Billing never calls it.

  Only `:voided` does anything: `Invoicing.release_voided/1` gives back the
  hours of a never-sent effort draft. `:paid` and `:refunded` change nothing
  here — a refund that leaves an invoice void is a person's call
  (`Invoicing.release/3`). At-least-once delivery is safe: a second run finds
  no refs and logs nothing.
  """

  alias PhoenixKitProjects.Invoicing

  @spec handle_invoice_event(atom(), map()) :: :ok | {:error, term()}
  def handle_invoice_event(:voided, invoice), do: Invoicing.release_voided(invoice)
  def handle_invoice_event(_event, _invoice), do: :ok
end
