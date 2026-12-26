# A stand-in for the billing package, which is not a dependency here (the
# bridge is a guarded `apply/3`). It is off unless the calling test process
# says otherwise, so every other test still reads billing as absent-or-off.
# It holds the two rules of the real `create_invoice/2` that the bridge has
# to meet: a currency is required, and nothing fills one in.
defmodule PhoenixKitBilling do
  @moduledoc false

  def enabled?, do: Process.get(:stub_billing_on, false)

  def get_billing_profile(uuid), do: %{uuid: uuid, user_uuid: Process.get(:stub_billing_user)}

  def get_default_currency, do: Process.get(:stub_billing_currency)

  def create_invoice(user_uuid, attrs) do
    case attrs[:currency] do
      <<_::binary-size(3)>> ->
        Process.put(:stub_billing_invoice, {user_uuid, attrs})
        {:ok, %{uuid: Ecto.UUID.generate()}}

      _ ->
        {:error,
         %Ecto.Changeset{valid?: false, errors: [currency: {"can't be blank", []}], data: %{}}}
    end
  end
end

defmodule PhoenixKitProjects.Integration.GeneralReviewTest do
  @moduledoc """
  One test (or a few) per fix of the general review of 2026-12-25: each
  fails with the fix taken out.
  """

  use PhoenixKitProjects.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Users.Auth

  alias PhoenixKitProjects.{
    Attachments,
    Extensions,
    Invoicing,
    Labels,
    Ledger,
    Members,
    Outline,
    Portal,
    ProjectEvents,
    Projects,
    TaskConversion,
    Whiteboards
  }

  alias PhoenixKitProjects.Schemas.{Assignment, Dependency}

  defmodule BillingProvider do
    @moduledoc false
    def phoenix_kit_project_extensions do
      [
        %{
          key: "billing_customer",
          name: "Customer billing",
          description: "The billing package's descriptor, without its tab",
          icon: "hero-banknotes",
          default_enabled: false,
          config_schema: [
            %{key: "billing_profile_uuid", type: :string, label: "Billing profile UUID"},
            %{key: "rate_cents_per_hour", type: :number, label: "Rate (cents per hour)"}
          ]
        }
      ]
    end
  end

  defp user! do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "general-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    user
  end

  defp task!(project, title, opts \\ []) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => "todo"}
      )

    case Keyword.get(opts, :under) do
      nil -> Projects.get_assignment(a.uuid)
      parent -> elem(Outline.move(Projects.get_assignment(a.uuid), parent.uuid, :last), 1)
    end
  end

  defp mark_invoiced(project_uuid, entry) do
    RepoHelper.repo().insert_all("phoenix_kit_project_invoiced_entries", [
      %{
        entry_uuid: Ecto.UUID.dump!(entry.uuid),
        project_uuid: Ecto.UUID.dump!(project_uuid),
        invoice_uuid: Ecto.UUID.dump!(Ecto.UUID.generate()),
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      }
    ])
  end

  describe "the draft invoice" do
    setup do
      Application.put_env(:phoenix_kit_projects, :extension_providers, [BillingProvider])
      Extensions.Registry.refresh()

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_projects, :extension_providers)
        Extensions.Registry.refresh()
      end)

      project = fixture_project()
      Process.put(:stub_billing_on, true)
      Process.put(:stub_billing_user, user!().uuid)

      {:ok, _} =
        Extensions.enable(project, "billing_customer",
          config: %{
            "billing_profile_uuid" => Ecto.UUID.generate(),
            "rate_cents_per_hour" => 6000
          }
        )

      {:ok, _} = Ledger.log_time(project, 90, billable: true)
      {:ok, project: project}
    end

    test "carries billing's base currency, which billing requires", %{project: project} do
      Process.put(:stub_billing_currency, %{code: "EUR"})

      assert {:ok, %{line_count: 1, total_cents: 9000}} = Invoicing.generate_draft(project)

      assert {_user_uuid, %{currency: "EUR", status: "draft"}} =
               Process.get(:stub_billing_invoice)

      assert Invoicing.uninvoiced_entries(project.uuid) == []
    end

    test "billing's refusal is logged by field and bills nothing", %{project: project} do
      Process.put(:stub_billing_currency, nil)

      log =
        capture_log(fn ->
          assert {:error, :billing_write_failed} = Invoicing.generate_draft(project)
        end)

      assert log =~ "billing refused the draft: invalid currency"
      assert [_] = Invoicing.uninvoiced_entries(project.uuid)
    end
  end

  describe "a conversion moving rows to another project" do
    setup do
      project = fixture_project(%{"start_mode" => "immediate"})
      {:ok, _} = Projects.start_project(project)
      {:ok, project: Projects.get_project!(project.uuid)}
    end

    test "billed time is not offered again where it moved to", %{project: project} do
      fit = task!(project, "Fit")
      cut = task!(project, "Cut", under: fit)
      {:ok, entry} = Ledger.log_time(project.uuid, 60, assignment_uuid: cut.uuid, billable: true)
      mark_invoiced(project.uuid, entry)

      assert {:ok, %{project: child}} = TaskConversion.to_subproject(fit)

      assert Ledger.get_entry(entry.uuid).project_uuid == child.uuid
      assert Invoicing.uninvoiced_entries(child.uuid) == []
    end

    test "the rows take their labels along as the destination's own", %{project: project} do
      fit = task!(project, "Fit")
      cut = task!(project, "Cut", under: fit)
      glue = task!(project, "Glue", under: fit)
      {:ok, client} = Labels.create(project, %{name: "client", color: "badge-info"})
      {:ok, urgent} = Labels.create(project, %{name: "urgent"})
      :ok = Labels.set_assignment_labels(cut, [client.uuid, urgent.uuid])
      :ok = Labels.set_assignment_labels(glue, [client.uuid])

      assert {:ok, %{project: child}} = TaskConversion.to_subproject(fit)

      # The destination has labels of the same names, colour kept …
      assert [%{name: "client", color: "badge-info"} = here, %{name: "urgent"}] =
               child.uuid |> Labels.list_for_project() |> Enum.sort_by(& &1.name)

      refute here.uuid == client.uuid

      # … the rows wear those, and none of the project they left.
      worn = Labels.labels_for_assignments([cut.uuid, glue.uuid])
      assert worn[cut.uuid] |> Enum.map(& &1.name) |> Enum.sort() == ["client", "urgent"]
      assert Enum.map(worn[glue.uuid], & &1.uuid) == [here.uuid]

      assert worn |> Map.values() |> List.flatten() |> Enum.all?(&(&1.project_uuid == child.uuid))

      # The parent's registry is as it was, and a label save on a moved row
      # keeps what it wears (it used to drop every label without a word).
      assert length(Labels.list_for_project(project.uuid)) == 2
      :ok = Labels.set_assignment_labels(Projects.get_assignment(glue.uuid), [here.uuid])
      assert [%{name: "client"}] = Labels.labels_for_assignments([glue.uuid])[glue.uuid]

      # Back again: the labels are the parent's own once more, not doubles.
      assert {:ok, _} = TaskConversion.to_task(Projects.get_assignment(fit.uuid))
      assert length(Labels.list_for_project(project.uuid)) == 2

      assert [%{uuid: back}] = Labels.labels_for_assignments([glue.uuid])[glue.uuid]
      assert back == client.uuid
    end
  end

  test "a project made from a template keeps each row's translations and priority" do
    template = fixture_template()

    {:ok, row} =
      Projects.create_assignment(%{
        "project_uuid" => template.uuid,
        "task_uuid" => fixture_task().uuid,
        "status" => "todo",
        "priority" => "urgent",
        "translations" => %{"et" => %{"description" => "Kirjeldus"}}
      })

    assert row.priority == "urgent"

    assert {:ok, project} =
             Projects.create_project_from_template(template.uuid, %{
               "name" => "From template #{System.unique_integer([:positive])}",
               "key" => unique_key(),
               "start_mode" => "immediate"
             })

    assert [clone] =
             RepoHelper.repo().all(from(a in Assignment, where: a.project_uuid == ^project.uuid))

    assert clone.priority == "urgent"
    assert clone.translations == %{"et" => %{"description" => "Kirjeldus"}}
  end

  describe "default dependencies" do
    setup do
      project = fixture_project()
      build = fixture_task()
      deploy = fixture_task()
      {:ok, _} = Projects.add_task_dependency(deploy.uuid, build.uuid)

      add = fn task ->
        {:ok, a} =
          Projects.create_assignment(%{
            "project_uuid" => project.uuid,
            "task_uuid" => task.uuid,
            "status" => "todo"
          })

        a
      end

      {:ok, project: project, build: build, deploy: deploy, add: add}
    end

    defp edges(project) do
      from(d in Dependency,
        join: a in Assignment,
        on: a.uuid == d.assignment_uuid,
        where: a.project_uuid == ^project.uuid,
        select: {d.assignment_uuid, d.depends_on_uuid}
      )
      |> RepoHelper.repo().all()
    end

    test "apply whichever of the two tasks is added second", ctx do
      # The dependent first, then its prerequisite: the order that drew
      # no edge.
      deploy = ctx.add.(ctx.deploy)
      assert :ok = Projects.apply_template_dependencies(deploy)

      build = ctx.add.(ctx.build)
      assert {:ok, [_]} = Projects.apply_template_dependencies(build)
      assert edges(ctx.project) == [{deploy.uuid, build.uuid}]

      # Again: the edge is there, nothing to add.
      assert {:ok, []} = Projects.apply_template_dependencies(build)
    end

    # A task already under way, or finished, does not come to wait on one
    # added after it: the edge would stand "done" behind an unstarted
    # prerequisite.
    test "a dependent already started or done is left alone", ctx do
      for status <- ~w(in_progress done) do
        deploy = ctx.add.(ctx.deploy)

        {1, _} =
          RepoHelper.repo().update_all(from(a in Assignment, where: a.uuid == ^deploy.uuid),
            set: [status: status]
          )

        build = ctx.add.(ctx.build)
        assert Projects.apply_template_dependencies(build) in [:ok, {:ok, []}]
        refute Enum.any?(edges(ctx.project), &(elem(&1, 0) == deploy.uuid))
      end
    end

    test "a dependent's edge that would close a loop is left out", ctx do
      deploy = ctx.add.(ctx.deploy)
      build = ctx.add.(ctx.build)
      # Drawn by hand the other way round.
      {:ok, _} = Projects.add_dependency(build.uuid, deploy.uuid)

      assert {:ok, []} = Projects.apply_template_dependencies(build)
      assert edges(ctx.project) == [{build.uuid, deploy.uuid}]
    end
  end

  describe "the last owner" do
    setup do
      project = fixture_project()
      owner = user!()
      {:ok, _} = Members.add_member(project, owner.uuid, role: "owner")
      {:ok, project: project, owner: owner}
    end

    test "is asked of the stored row, not of the struct in hand", ctx do
      # Read while there were two owners' worth of room: a manager …
      other = user!()
      {:ok, _} = Members.add_member(ctx.project, other.uuid, role: "manager")
      stale = Members.get_member(ctx.project.uuid, other.uuid)

      # … who has since become the only owner.
      {:ok, _} = Members.change_role(ctx.project, other.uuid, "owner")
      {:ok, _} = Members.change_role(ctx.project, ctx.owner.uuid, "member")

      assert {:error, :last_owner} =
               Members.change_role(ctx.project.uuid, stale, "viewer")

      assert Members.get_member(ctx.project.uuid, other.uuid).role == "owner"
    end

    test "cannot be demoted or removed; a second owner can", ctx do
      assert {:error, :last_owner} = Members.change_role(ctx.project, ctx.owner.uuid, "member")
      assert {:error, :last_owner} = Members.remove_member(ctx.project, ctx.owner.uuid)

      other = user!()
      {:ok, _} = Members.add_member(ctx.project, other.uuid, role: "owner")
      assert {:ok, %{role: "member"}} = Members.change_role(ctx.project, other.uuid, "member")
      assert {:ok, _} = Members.remove_member(ctx.project, other.uuid)
    end
  end

  describe "a second delete of the same row (two tabs)" do
    setup do
      {:ok, project: fixture_project()}
    end

    test "an event: gone is what was asked", %{project: project} do
      {:ok, event} =
        ProjectEvents.create(project, %{
          title: "Twice",
          starts_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })

      assert :ok = ProjectEvents.delete(event)
      assert :ok = ProjectEvents.delete(event)
    end

    test "a whiteboard", %{project: project} do
      {:ok, board} = Whiteboards.create(project, "Twice", actor_uuid: user!().uuid)

      assert :ok = Whiteboards.delete(board)
      assert :ok = Whiteboards.delete(board)
    end

    test "a label", %{project: project} do
      {:ok, label} = Labels.create(project, %{name: "twice"})

      assert :ok = Labels.delete(label)
      assert :ok = Labels.delete(label)
    end

    test "a ledger entry answers an error", %{project: project} do
      {:ok, entry} = Ledger.log_time(project, 30)

      assert {:ok, _} = Ledger.delete_entry(entry)
      assert {:error, %Ecto.Changeset{}} = Ledger.delete_entry(entry)
    end
  end

  describe "the portal's screenshots" do
    setup do
      Extensions.Registry.refresh()
      project = fixture_project()
      {:ok, _} = Extensions.enable(project, "portal")
      {:ok, project: project, portal: Portal.get_portal(project.uuid)}
    end

    defp temp_file! do
      path = Path.join(System.tmp_dir!(), "pk-portal-test-#{System.unique_integer([:positive])}")
      File.write!(path, "not an image")
      path
    end

    test "text the database would refuse is refused before they are stored", %{portal: portal} do
      test = self()

      meta = fn ->
        %{
          honeypot: "",
          peer_ip: {203, 0, 113, Enum.random(1..254)},
          mounted_ms: System.monotonic_time(:millisecond) - 10,
          attachments: fn ->
            send(test, :attachments_taken)
            []
          end
        }
      end

      assert {:error, :invalid} = Portal.submit(portal.slug, %{"title" => "a" <> <<0>>}, meta.())

      assert {:error, :invalid} =
               Portal.submit(portal.slug, %{"title" => "fine", "description" => <<255>>}, meta.())

      refute_received :attachments_taken

      assert {:ok, :submitted} = Portal.submit(portal.slug, %{"title" => "fine"}, meta.())
      assert_received :attachments_taken
    end

    test "a refusal removes the copies handed over", %{project: project} do
      # No owner to hold the files: refused, and the copies go.
      path = temp_file!()
      assert {:error, :invalid} = Portal.store_attachments([%{path: path, name: "a.png"}], nil)
      refute File.exists?(path)

      # Too many.
      paths = for _ <- 1..20, do: temp_file!()
      files = Enum.map(paths, &%{path: &1, name: "a.png"})
      assert {:error, :invalid} = Portal.store_attachments(files, project.uuid)
      refute Enum.any?(paths, &File.exists?/1)
    end
  end

  describe "the portal's sign-in wording" do
    setup do
      Extensions.Registry.refresh()
      project = fixture_project()
      {:ok, _} = Extensions.enable(project, "portal")
      {:ok, project: project, portal: Portal.get_portal(project.uuid)}
    end

    defp view!(portal, viewer) do
      {:ok, view} = Portal.public_view(portal.slug, viewer)
      view
    end

    test "is for a viewer signing in would admit, and nobody else", %{project: project} do
      signed_in = %{uuid: user!().uuid}

      # Commenting is off by default: signing in opens nothing.
      portal = Portal.get_portal(project.uuid)
      assert portal.comment_access == "nobody"
      refute view!(portal, nil).comment_needs_sign_in
      refute view!(portal, signed_in).comment_needs_sign_in

      {:ok, portal} =
        Portal.set_participation(project.uuid, %{
          "comment_access" => "members",
          "submit_access" => "members"
        })

      assert %{comment_needs_sign_in: true, submit_needs_sign_in: true} = view!(portal, nil)

      assert %{comment_needs_sign_in: false, submit_needs_sign_in: false, may_comment: true} =
               view!(portal, signed_in)

      {:ok, portal} = Portal.set_participation(project.uuid, %{"submit_access" => "nobody"})
      refute view!(portal, nil).submit_needs_sign_in
    end
  end

  test "attach_files/3 says how many files are in the folder now" do
    project = fixture_project()
    user = user!()

    assert {:ok, 0} = Attachments.attach_files(project.uuid, [], user.uuid)

    # A file that does not exist is not counted as added.
    assert {:ok, 0} = Attachments.attach_files(project.uuid, [Ecto.UUID.generate()], user.uuid)

    assert {:error, _} = Attachments.attach_files(Ecto.UUID.generate(), [], user.uuid)
  end
end
