defmodule PhoenixKitProjects.Invoicing do
  @moduledoc """
  The ledger→invoice bridge (Phase E, Option B of the panel-settled
  design): generate a DRAFT invoice in `phoenix_kit_billing` from this
  project's uninvoiced billable time.

  ## Boundary (non-negotiable, per the consult)

    * Billing never knows about projects: the write goes through
      `PhoenixKitBilling.create_invoice/2` (guarded `apply/3` — billing
      is not a dependency), with opaque `source_*` metadata for audit.
    * Projects owns "what's billed": the V8
      `phoenix_kit_project_invoiced_entries` ref table (entry_uuid PK =
      one invoice per entry, the idempotency rule). The append-only
      ledger is never mutated — billed-ness DERIVES from the refs.

  ## The honest v1

  Draft only — a human reviews and issues in Billing. Bills HUMAN
  billable time only (`kind == "time"`, `billable == true`,
  `actor_kind in user/staff_person`); AI cost needs a margin policy →
  v2. Minutes price via the `rate_cents_per_hour` config on the
  `billing_customer` extension (one money-settings home), snapshotted
  onto the line items at generation. Lines group by task.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.PubSub
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Schemas.WorkEntry

  @refs_table "phoenix_kit_project_invoiced_entries"
  @prefix Application.compile_env(:phoenix_kit, :prefix)
  @human_actors ~w(user staff_person)

  @doc """
  Whether draft generation is POSSIBLE for a project: billing installed
  and enabled, the `billing_customer` extension enabled with a resolvable
  profile and a positive rate. Returns `{:ok, %{profile:, rate_cents:}}`
  or a tagged error the UI can phrase.
  """
  @spec setup(map()) :: {:ok, map()} | {:error, atom()}
  def setup(project) do
    config = billing_config(project)

    cond do
      not billing_available?() ->
        {:error, :billing_unavailable}

      config == nil ->
        {:error, :extension_disabled}

      true ->
        rate = parse_rate(config["rate_cents_per_hour"])
        profile_uuid = config["billing_profile_uuid"]

        cond do
          rate == nil -> {:error, :no_rate}
          not is_binary(profile_uuid) or profile_uuid == "" -> {:error, :no_profile}
          true -> resolve_profile(profile_uuid, rate)
        end
    end
  end

  @doc """
  Which of `entry_uuids` are already on an invoice — one read for a page of
  entries. An invoiced entry is a line somebody was billed for: the Hours
  page shows it as such and does not amend it. A list, not a `MapSet`: it
  crosses into templates, and a page of entries is short.
  """
  @spec invoiced_entry_uuids([binary()]) :: [binary()]
  def invoiced_entry_uuids([]), do: []

  def invoiced_entry_uuids(entry_uuids) when is_list(entry_uuids) do
    dumped = Enum.map(entry_uuids, &Ecto.UUID.dump!/1)

    from(r in @refs_table,
      where: r.entry_uuid in ^dumped,
      select: type(r.entry_uuid, Ecto.UUID)
    )
    |> with_prefix()
    |> RepoHelper.repo().all()
  rescue
    _ -> []
  end

  @doc """
  Is this entry on an invoice? For a WRITE guard, so it fails CLOSED: a read
  that fails answers `true` — `invoiced_entry_uuids/1`'s `[]` on error would
  read as "not invoiced" and let the figure behind an invoice change.
  """
  @spec invoiced?(binary()) :: boolean()
  def invoiced?(entry_uuid) when is_binary(entry_uuid) do
    from(r in @refs_table, where: r.entry_uuid == ^Ecto.UUID.dump!(entry_uuid), select: 1)
    |> with_prefix()
    |> RepoHelper.repo().exists?()
  rescue
    _ -> true
  end

  @doc """
  Uninvoiced billable HUMAN time entries for a project, oldest first.

  An entry is invoiced when a ref names it, whichever project the ref was
  written under: a conversion moves a row's logged time to another project
  and the ref stays where it was, so asking by project offered the billed
  time again in the project it moved to.
  """
  @spec uninvoiced_entries(binary()) :: [WorkEntry.t()]
  def uninvoiced_entries(project_uuid) do
    invoiced =
      from(r in @refs_table, where: r.entry_uuid == parent_as(:entry).uuid, select: 1)
      |> with_prefix()

    from(e in WorkEntry,
      as: :entry,
      where:
        e.project_uuid == ^project_uuid and e.kind == "time" and e.billable == true and
          e.actor_kind in @human_actors and not exists(invoiced),
      order_by: [asc: e.inserted_at]
    )
    |> RepoHelper.repo().all()
  rescue
    _ -> []
  end

  @doc """
  Takes the project's invoicing lock for the rest of the transaction — the
  one `generate_draft/2` prices and records under. A write that asks
  `invoiced?/1` first takes it too (`Ledger.update_time/3`,
  `Ledger.delete_entry/2`), so an entry cannot change between a draft
  reading its figure and recording it as billed.
  """
  @spec lock_project(binary()) :: :ok
  def lock_project(project_uuid) when is_binary(project_uuid) do
    RepoHelper.repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "pkp_invoice:" <> project_uuid
    ])

    :ok
  end

  @doc """
  Generates the draft invoice: prices the uninvoiced entries, creates the
  billing draft, then records the refs — in ONE transaction, under a lock
  per project (`pg_advisory_xact_lock`): two clicks (two tabs, two people)
  never bill the same entries twice — the second waits, then finds nothing
  left to bill — and a refs failure rolls the draft back with it rather
  than leaving one the entries do not point at. The billing module writes
  through the same repo, so its draft joins this transaction.
  """
  @spec generate_draft(map(), keyword()) ::
          {:ok, %{invoice_uuid: binary(), line_count: non_neg_integer(), total_cents: integer()}}
          | {:error, atom()}
  def generate_draft(project, opts \\ []) do
    with {:ok, %{profile: profile, rate_cents: rate_cents}} <- setup(project),
         {:ok, {invoice, lines, total}} <- draft_in_tx(project, profile, rate_cents) do
      Activity.log("projects.invoice_generated",
        actor_uuid: Keyword.get(opts, :actor_uuid),
        resource_type: "project",
        resource_uuid: project.uuid,
        metadata: %{
          "invoice_uuid" => invoice_uuid(invoice),
          "lines" => length(lines),
          "total_cents" => total
        }
      )

      PubSub.broadcast_project(:project_invoice_generated, %{uuid: project.uuid})

      {:ok, %{invoice_uuid: invoice_uuid(invoice), line_count: length(lines), total_cents: total}}
    end
  end

  defp draft_in_tx(project, profile, rate_cents) do
    repo = RepoHelper.repo()

    repo.transaction(fn ->
      lock_project(project.uuid)

      with entries when entries != [] <- uninvoiced_entries(project.uuid),
           lines = build_line_items(project, rate_cents, entries),
           total = lines_total(lines),
           {:ok, invoice} <-
             create_billing_draft(
               profile,
               Enum.map(lines, &Map.delete(&1, "cents")),
               total,
               project
             ),
           :ok <- insert_refs(project.uuid, entries, invoice_uuid(invoice)) do
        {invoice, lines, total}
      else
        [] ->
          repo.rollback(:nothing_to_bill)

        :error ->
          Logger.error("[Projects.Invoicing] refs insert failed — the draft is rolled back")
          repo.rollback(:billing_write_failed)

        {:error, reason} ->
          repo.rollback(reason)
      end
    end)
  rescue
    e ->
      Logger.error("[Projects.Invoicing] draft failed: #{Exception.message(e)}")
      {:error, :billing_write_failed}
  end

  # ── Internals ───────────────────────────────────────────────────

  defp billing_available? do
    Code.ensure_loaded?(PhoenixKitBilling) and
      function_exported?(PhoenixKitBilling, :enabled?, 0) and
      function_exported?(PhoenixKitBilling, :create_invoice, 2) and
      billing_enabled?()
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp billing_enabled?, do: apply(PhoenixKitBilling, :enabled?, [])

  defp billing_config(project) do
    project.uuid
    |> PhoenixKitProjects.Extensions.enabled_for_project()
    |> Enum.find_value(fn {ext, row} ->
      if ext.key == "billing_customer", do: (row && row.config) || %{}
    end)
  rescue
    _ -> nil
  end

  defp parse_rate(rate) when is_integer(rate) and rate > 0, do: rate

  defp parse_rate(rate) when is_binary(rate) do
    case Integer.parse(rate) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp parse_rate(_), do: nil

  defp resolve_profile(profile_uuid, rate_cents) do
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    case apply(PhoenixKitBilling, :get_billing_profile, [profile_uuid]) do
      %{user_uuid: user_uuid} = profile when is_binary(user_uuid) ->
        {:ok, %{profile: profile, rate_cents: rate_cents}}

      _ ->
        {:error, :profile_not_found}
    end
  rescue
    _ -> {:error, :profile_not_found}
  end

  defp create_billing_draft(profile, line_items, total_cents, project) do
    total = Decimal.div(Decimal.new(total_cents), 100)

    # Billing requires a currency and fills none in: the draft is in the
    # shop's base currency, the one the hourly rate is entered in.
    attrs = %{
      status: "draft",
      currency: base_currency_code(),
      line_items: line_items,
      total: total,
      metadata: %{
        "source_type" => "phoenix_kit_projects",
        "source_uuid" => project.uuid,
        "source_kind" => "effort_draft"
      }
    }

    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    case apply(PhoenixKitBilling, :create_invoice, [profile.user_uuid, attrs]) do
      {:ok, invoice} ->
        {:ok, invoice}

      other ->
        Logger.error("[Projects.Invoicing] billing refused the draft: #{refusal(other)}")
        {:error, :billing_write_failed}
    end
  rescue
    e ->
      Logger.error("[Projects.Invoicing] billing draft raised: #{Exception.message(e)}")
      {:error, :billing_write_failed}
  catch
    :exit, _ -> {:error, :billing_write_failed}
  end

  # nil when billing has no base currency (or is too old to say): the
  # changeset then refuses the draft, and the log names the field.
  defp base_currency_code do
    if function_exported?(PhoenixKitBilling, :get_default_currency, 0) do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      case apply(PhoenixKitBilling, :get_default_currency, []) do
        %{code: code} when is_binary(code) -> code
        _ -> nil
      end
    end
  end

  # The fields a refusal names, never their values (a draft holds a
  # customer's figures).
  defp refusal({:error, %Ecto.Changeset{errors: errors}}),
    do: "invalid " <> (errors |> Keyword.keys() |> Enum.uniq() |> Enum.join(", "))

  defp refusal({:error, reason}) when is_atom(reason), do: inspect(reason)
  defp refusal(_), do: "unexpected answer"

  # One line per task (assignment), quantity in hours (2dp), the rate
  # snapshotted as the unit price. Project-level entries (no assignment)
  # group under the project's own name. Each line keeps its own cents
  # (`"cents"`, read by `lines_total/1`), so the draft's total is the sum of
  # its lines — three 20-minute lines at 100/h are 33.33 each and 99.99 in
  # all, never a total of 100.00 under them. The text is in the language of
  # whoever generates the draft.
  defp build_line_items(project, rate_cents, entries) do
    labels = assignment_labels(project.uuid, entries)

    entries
    |> Enum.group_by(& &1.assignment_uuid)
    |> Enum.map(fn {assignment_uuid, group} ->
      minutes = group |> Enum.map(&Decimal.to_float(&1.amount)) |> Enum.sum()
      hours = Float.round(minutes / 60, 2)
      cents = round(minutes / 60 * rate_cents)

      %{
        "name" => Map.get(labels, assignment_uuid, project.name),
        "description" =>
          ngettext(
            "Logged effort (1 entry)",
            "Logged effort (%{count} entries)",
            length(group)
          ),
        "quantity" => hours,
        "unit_price" => format_cents(rate_cents),
        "total" => format_cents(cents),
        "cents" => cents
      }
    end)
    |> Enum.sort_by(& &1["name"])
  end

  defp lines_total(lines), do: lines |> Enum.map(& &1["cents"]) |> Enum.sum()

  defp assignment_labels(project_uuid, entries) do
    uuids = entries |> Enum.map(& &1.assignment_uuid) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if uuids == [] do
      %{}
    else
      lang = PhoenixKitProjects.L10n.current_content_lang()

      from(a in Assignment, where: a.uuid in ^uuids and a.project_uuid == ^project_uuid)
      |> preload([:task, :child_project])
      |> RepoHelper.repo().all()
      |> Map.new(fn a -> {a.uuid, Assignment.label(a, lang) || gettext("Task")} end)
    end
  rescue
    _ -> %{}
  end

  defp format_cents(cents) do
    :erlang.float_to_binary(cents / 100, decimals: 2)
  end

  defp insert_refs(project_uuid, entries, invoice_uuid) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    rows =
      Enum.map(entries, fn entry ->
        %{
          entry_uuid: Ecto.UUID.dump!(entry.uuid),
          project_uuid: Ecto.UUID.dump!(project_uuid),
          invoice_uuid: Ecto.UUID.dump!(invoice_uuid),
          inserted_at: now
        }
      end)

    {count, _} = RepoHelper.repo().insert_all(@refs_table, rows, prefix: @prefix)
    if count == length(rows), do: :ok, else: :error
  rescue
    e ->
      Logger.error("[Projects.Invoicing] refs insert failed: #{Exception.message(e)}")
      :error
  end

  defp invoice_uuid(%{uuid: uuid}), do: uuid

  defp with_prefix(query) do
    if is_binary(@prefix), do: Ecto.Query.put_query_prefix(query, @prefix), else: query
  end
end
