defmodule PhoenixKitProjects.Test.FakeBilling do
  @moduledoc """
  A stand-in for `PhoenixKitBilling` (not a dependency of this package) for
  the invoice-release tests: `Invoicing.billing_module/0` reads it from
  `config :phoenix_kit_projects, :billing_module` while `use/0` is in force.
  Invoices are maps put with `put_invoice/1`; `fail!/0` makes every read
  raise, as a broken Billing would.
  """

  @key {__MODULE__, :invoices}

  def use! do
    :persistent_term.put(@key, %{})
    Application.put_env(:phoenix_kit_projects, :billing_module, __MODULE__)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:phoenix_kit_projects, :billing_module)
      :persistent_term.erase(@key)
    end)
  end

  def put_invoice(%{uuid: uuid} = invoice) do
    invoice =
      Map.merge(
        %{status: "draft", trashed_at: nil, sent_at: nil, invoice_number: nil, metadata: %{}},
        invoice
      )

    :persistent_term.put(@key, Map.put(invoices(), uuid, invoice))
    invoice
  end

  def fail!, do: :persistent_term.put(@key, :fail)

  defp invoices, do: :persistent_term.get(@key, %{})

  def enabled?, do: true
  def create_invoice(_user_uuid, _attrs), do: {:error, :not_in_tests}

  def get_invoice(uuid, _opts) do
    case invoices() do
      :fail -> raise "billing is down"
      map -> Map.get(map, uuid)
    end
  end
end
