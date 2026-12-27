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

  ## Hours back from a voided invoice (D11, 2026-12-26)

  A ref is the only thing that says an entry is billed, so an invoice
  Billing voided kept its hours "invoiced" — locked, never billed again —
  for good. `release/3` deletes one invoice's refs for a project, and only
  when Billing says the invoice is **void** or positively has no such
  invoice; a draft, sent, overdue or paid invoice is voided in Billing
  first, and a draft in Billing's trash is restored and voided there
  (trash is reversible, so hours released from a trashed draft could be
  billed twice once someone restores it). A failed or unavailable read
  refuses. Who: `:edit_settings`, the right that generated the draft; the
  project page's ⋮ Invoices dialog. Automatically: Billing's durable
  `:voided` event (`billing_invoice_event_handlers/0`,
  `Invoicing.BillingEvents`) releases an invoice that was NEVER SENT — a
  customer never saw it, so the void cannot be a write-off. A void of a
  sent invoice, or a refund, is left to a person: the next "Invoice effort"
  bills every uninvoiced hour, and whether written-off hours are billed
  again is theirs to say. Each release writes `projects.invoice_released`
  (the entry uuids, minutes, reason, `via`) in the same transaction.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.L10n
  alias PhoenixKitProjects.PubSub
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Schemas.Project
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

  @doc """
  The invoices this project's refs point at, newest first: `invoice_uuid`,
  `entries`, `minutes` and `billed_at` (when the refs were written). One
  read; says nothing about the invoice's state in Billing
  (`invoice_state/1`).
  """
  @spec invoices(binary()) :: [map()]
  def invoices(project_uuid) when is_binary(project_uuid) do
    from(r in @refs_table,
      join: e in WorkEntry,
      on: e.uuid == r.entry_uuid,
      where: r.project_uuid == type(^project_uuid, Ecto.UUID),
      group_by: r.invoice_uuid,
      order_by: [desc: max(r.inserted_at)],
      select: %{
        invoice_uuid: type(r.invoice_uuid, Ecto.UUID),
        entries: count(r.entry_uuid),
        minutes: sum(e.amount),
        billed_at: max(r.inserted_at)
      }
    )
    |> with_prefix()
    |> RepoHelper.repo().all()
    |> Enum.map(fn row -> %{row | minutes: decimal_minutes(row.minutes)} end)
  rescue
    _ -> []
  end

  @doc "Does any ref name this project? The ⋮ Invoices item's probe: one read."
  @spec any_invoiced?(binary()) :: boolean()
  def any_invoiced?(project_uuid) when is_binary(project_uuid) do
    from(r in @refs_table, where: r.project_uuid == type(^project_uuid, Ecto.UUID), select: 1)
    |> with_prefix()
    |> RepoHelper.repo().exists?()
  rescue
    _ -> false
  end

  @doc """
  What Billing says about an invoice: `{:ok, %{status:, trashed?:, sent?:,
  number:}}`, `{:ok, :missing}` when Billing answers that it has no such
  invoice, or `{:error, :billing_unavailable}` when it cannot be asked or
  the read fails — never read as "missing".
  """
  @spec invoice_state(binary()) :: {:ok, map() | :missing} | {:error, :billing_unavailable}
  def invoice_state(invoice_uuid) when is_binary(invoice_uuid) do
    billing = billing_module()

    if billing_available?() and function_exported?(billing, :get_invoice, 2) do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      case apply(billing, :get_invoice, [invoice_uuid, [preload: []]]) do
        nil -> {:ok, :missing}
        %{status: status} = invoice when is_binary(status) -> {:ok, describe(invoice)}
        _ -> {:error, :billing_unavailable}
      end
    else
      {:error, :billing_unavailable}
    end
  rescue
    _ -> {:error, :billing_unavailable}
  catch
    :exit, _ -> {:error, :billing_unavailable}
  end

  defp describe(invoice) do
    %{
      status: invoice.status,
      trashed?: match?(%DateTime{}, Map.get(invoice, :trashed_at)),
      sent?: match?(%DateTime{}, Map.get(invoice, :sent_at)),
      number: Map.get(invoice, :invoice_number)
    }
  end

  @doc """
  Whether a state from `invoice_state/1` lets the hours go: `:void` and
  `:missing` do; a draft in the trash answers `{:no, :trashed}` (restore and
  void it in Billing), anything open `{:no, :open}`.
  """
  @spec releasable(map() | :missing) :: {:ok, :void | :missing} | {:no, :trashed | :open}
  def releasable(:missing), do: {:ok, :missing}
  def releasable(%{trashed?: true}), do: {:no, :trashed}
  def releasable(%{status: "void"}), do: {:ok, :void}
  def releasable(%{}), do: {:no, :open}

  @doc """
  Gives back the hours one invoice billed in this project: deletes its refs
  for `project`, so the entries are billable and editable again, and logs
  `projects.invoice_released` — in one transaction, under the invoicing lock
  of every project involved, after asking Billing again (`releasable/1`).
  The caller checks the actor's right (`:edit_settings`).

  `{:ok, %{entries:, minutes:}}`, or `{:error, reason}`: `:billing_unavailable`,
  `:trashed`, `:open`, `:nothing_to_release` (already released, or no ref of
  this project names it), `:release_failed`.
  """
  @spec release(map(), binary(), keyword()) ::
          {:ok, %{entries: non_neg_integer(), minutes: number()}} | {:error, atom()}
  def release(%{uuid: project_uuid} = project, invoice_uuid, opts \\ [])
      when is_binary(invoice_uuid) do
    with {:ok, state} <- invoice_state(invoice_uuid),
         {:ok, reason} <- releasable_or_error(state) do
      run_release(project_uuid, invoice_uuid, %{
        "reason" => if(reason == :void, do: "voided", else: "missing"),
        "via" => "page",
        "invoice_number" => if(is_map(state), do: state.number),
        "actor_uuid" => Keyword.get(opts, :actor_uuid),
        "name" => Map.get(project, :name),
        "recheck" => true
      })
    end
  end

  defp releasable_or_error(state) do
    case releasable(state) do
      {:ok, reason} -> {:ok, reason}
      {:no, why} -> {:error, why}
    end
  end

  @doc """
  The automatic half (`Invoicing.BillingEvents`): an invoice Billing voided
  that this module generated and that was never sent gives back its hours in
  every project that billed on it. Anything else is left alone. Idempotent:
  a second delivery finds no refs and logs nothing.
  """
  @spec release_voided(map()) :: :ok | {:error, term()}
  def release_voided(%{uuid: invoice_uuid, status: "void"} = invoice)
      when is_binary(invoice_uuid) do
    if ours?(invoice) and not match?(%DateTime{}, Map.get(invoice, :sent_at)) do
      meta = %{
        "reason" => "voided",
        "via" => "billing",
        "invoice_number" => Map.get(invoice, :invoice_number),
        "actor_uuid" => nil,
        "recheck" => false
      }

      # Every project is tried; a failure is answered, so Billing retries.
      invoice_uuid
      |> projects_billed_on()
      |> Enum.map(&run_release(&1, invoice_uuid, meta))
      |> Enum.find(:ok, &match?({:error, reason} when reason != :nothing_to_release, &1))
    else
      :ok
    end
  end

  def release_voided(_invoice), do: :ok

  defp ours?(invoice) do
    case Map.get(invoice, :metadata) do
      %{"source_type" => "phoenix_kit_projects"} -> true
      _ -> false
    end
  end

  defp projects_billed_on(invoice_uuid) do
    from(r in @refs_table,
      where: r.invoice_uuid == type(^invoice_uuid, Ecto.UUID),
      distinct: true,
      select: type(r.project_uuid, Ecto.UUID)
    )
    |> with_prefix()
    |> RepoHelper.repo().all()
  end

  defp run_release(project_uuid, invoice_uuid, meta) do
    repo = RepoHelper.repo()

    result =
      repo.transaction(fn ->
        # The project, and any project an entry has moved to since it was
        # billed (a conversion): released, it is billable THERE.
        project_uuid
        |> involved_projects(invoice_uuid)
        |> Enum.each(&lock_project/1)

        # Asked again under the lock: Billing may have restored or
        # un-voided nothing, but the refs may be gone already.
        recheck!(repo, invoice_uuid, meta)

        {_, rows} =
          from(r in @refs_table,
            where:
              r.invoice_uuid == type(^invoice_uuid, Ecto.UUID) and
                r.project_uuid == type(^project_uuid, Ecto.UUID),
            select: type(r.entry_uuid, Ecto.UUID)
          )
          |> with_prefix()
          |> repo.delete_all()

        if rows == [], do: repo.rollback(:nothing_to_release)

        minutes = minutes_of(rows)
        log_release(project_uuid, invoice_uuid, rows, minutes, meta)
        %{entries: length(rows), minutes: minutes}
      end)

    case result do
      {:ok, summary} ->
        PubSub.broadcast_project(:project_invoice_released, %{uuid: project_uuid})
        {:ok, summary}

      {:error, reason}
      when reason in [:nothing_to_release, :trashed, :open, :billing_unavailable] ->
        {:error, reason}

      {:error, _} ->
        {:error, :release_failed}
    end
  rescue
    e ->
      Logger.error("[Projects.Invoicing] release failed: #{Exception.message(e)}")
      {:error, :release_failed}
  end

  defp recheck!(repo, invoice_uuid, %{"recheck" => true}) do
    case invoice_state(invoice_uuid) do
      {:ok, state} ->
        case releasable(state) do
          {:ok, _} -> :ok
          {:no, why} -> repo.rollback(why)
        end

      {:error, why} ->
        repo.rollback(why)
    end
  end

  defp recheck!(_repo, _invoice_uuid, _meta), do: :ok

  defp involved_projects(project_uuid, invoice_uuid) do
    moved =
      from(r in @refs_table,
        join: e in WorkEntry,
        on: e.uuid == r.entry_uuid,
        where:
          r.invoice_uuid == type(^invoice_uuid, Ecto.UUID) and
            r.project_uuid == type(^project_uuid, Ecto.UUID),
        distinct: true,
        select: e.project_uuid
      )
      |> with_prefix()
      |> RepoHelper.repo().all()

    [project_uuid | moved] |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()
  end

  defp minutes_of(entry_uuids) do
    from(e in WorkEntry, where: e.uuid in ^entry_uuids, select: sum(e.amount))
    |> RepoHelper.repo().one()
    |> decimal_minutes()
  end

  defp decimal_minutes(nil), do: 0
  defp decimal_minutes(%Decimal{} = d), do: Decimal.to_float(d)
  defp decimal_minutes(n) when is_number(n), do: n

  defp log_release(project_uuid, invoice_uuid, entry_uuids, minutes, meta) do
    Activity.log("projects.invoice_released",
      actor_uuid: meta["actor_uuid"],
      resource_type: "project",
      resource_uuid: project_uuid,
      tell: false,
      metadata:
        %{
          "invoice_uuid" => invoice_uuid,
          "invoice_number" => meta["invoice_number"],
          "entry_uuids" => entry_uuids,
          "entries" => length(entry_uuids),
          "minutes" => minutes,
          "reason" => meta["reason"],
          "via" => meta["via"]
        }
        |> then(&if(meta["name"], do: Map.put(&1, "name", meta["name"]), else: &1))
    )
  end

  # ── Internals ───────────────────────────────────────────────────

  @doc false
  # Billing's public module; a test points it at a stand-in (Billing is not
  # a dependency of this package).
  def billing_module,
    do: Application.get_env(:phoenix_kit_projects, :billing_module, PhoenixKitBilling)

  defp billing_available? do
    billing = billing_module()

    Code.ensure_loaded?(billing) and
      function_exported?(billing, :enabled?, 0) and
      function_exported?(billing, :create_invoice, 2) and
      billing_enabled?()
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp billing_enabled?, do: apply(billing_module(), :enabled?, [])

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
    case apply(billing_module(), :get_billing_profile, [profile_uuid]) do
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
    case apply(billing_module(), :create_invoice, [profile.user_uuid, attrs]) do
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
    if function_exported?(billing_module(), :get_default_currency, 0) do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      case apply(billing_module(), :get_default_currency, []) do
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
    own_name = Project.localized_name(project, L10n.current_content_lang())

    entries
    |> Enum.group_by(& &1.assignment_uuid)
    |> Enum.map(fn {assignment_uuid, group} ->
      minutes = group |> Enum.map(&Decimal.to_float(&1.amount)) |> Enum.sum()
      hours = Float.round(minutes / 60, 2)
      cents = round(minutes / 60 * rate_cents)

      %{
        "name" => Map.get(labels, assignment_uuid, own_name),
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
      lang = L10n.current_content_lang()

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
