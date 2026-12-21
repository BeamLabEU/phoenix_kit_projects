defmodule PhoenixKitProjects.CheckCatalogTest do
  @moduledoc """
  The catalog of the checks an application declares: found among the same
  providers as the extensions, kept under a key of its own, not kept when a
  provider fails, and switched on per site only by a key it holds.
  """

  use PhoenixKitProjects.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitProjects.CheckCatalog
  alias PhoenixKitProjects.Extensions.Registry
  alias PhoenixKitProjects.Test.{FakeCheckProvider, FakeCheckProviderSecond}

  setup do
    FakeCheckProvider.install(&FakeCheckProvider.yes/1, enable: [])
    :ok
  end

  defp with_providers(list) do
    Application.put_env(:phoenix_kit_projects, :extension_providers, list)

    on_exit(fn ->
      Application.put_env(:phoenix_kit_projects, :extension_providers, [FakeCheckProvider])
    end)

    capture_log(fn -> Registry.refresh() end)
  end

  test "a provider is found by `phoenix_kit_project_checks/0` alone, with no extension callback" do
    refute function_exported?(FakeCheckProvider, :phoenix_kit_project_extensions, 0)

    assert %{title: "Paid at least %{percent} %", params: [%{key: "percent", type: :integer}]} =
             CheckCatalog.get("host.paid")

    assert {:ok, %{title: _, params: [_]}} = CheckCatalog.describe("host.paid")
  end

  test "a check whose params describe it badly, or with no `answer`, is dropped" do
    assert CheckCatalog.get("host.broken") == nil
    assert CheckCatalog.describe("host.broken") == :error
  end

  test "the first declaration of a key wins; a callback the module does not export drops the check" do
    log = with_providers([FakeCheckProvider, FakeCheckProviderSecond])

    assert CheckCatalog.get("host.paid").source == FakeCheckProvider
    assert CheckCatalog.get("host.second").title == "Second"
    assert CheckCatalog.get("host.nothing_exported") == nil
    assert log =~ "Duplicate check key"

    # The other way round, the other wins.
    with_providers([FakeCheckProviderSecond, FakeCheckProvider])
    assert CheckCatalog.get("host.paid").source == FakeCheckProviderSecond
  end

  test "`Registry.refresh/0` rebuilds the catalog of the checks too" do
    assert CheckCatalog.get("host.second") == nil

    Application.put_env(:phoenix_kit_projects, :extension_providers, [
      FakeCheckProvider,
      FakeCheckProviderSecond
    ])

    on_exit(fn ->
      Application.put_env(:phoenix_kit_projects, :extension_providers, [FakeCheckProvider])
    end)

    # Remembered: nothing changed for the catalog until the refresh.
    assert CheckCatalog.get("host.second") == nil
    Registry.refresh()
    assert %{key: "host.second"} = CheckCatalog.get("host.second")
  end

  test "a provider that raises: the catalog is degraded, not remembered, a missing key is unavailable" do
    FakeCheckProvider.set_degraded(true)

    capture_log(fn ->
      assert CheckCatalog.refresh().degraded?
      assert CheckCatalog.state("host.paid") == :unavailable
      assert CheckCatalog.state("host.other") == :unavailable
      assert CheckCatalog.describe("host.paid") == :error
    end)

    # Not remembered: the next call asks again, and heals.
    FakeCheckProvider.set_degraded(false)
    refute CheckCatalog.degraded?()
    assert CheckCatalog.state("host.paid") == :disabled
    assert CheckCatalog.state("host.other") == :undeclared
  end

  test "a site setting switches a check on, only one the catalog holds" do
    assert CheckCatalog.state("host.paid") == :disabled
    assert {:ok, _} = CheckCatalog.set_enabled("host.paid", true)
    assert CheckCatalog.state("host.paid") == :enabled
    assert CheckCatalog.enabled_keys() == ["host.paid"]
    assert {:error, :unknown_check} = CheckCatalog.set_enabled("host.unknown", true)
    assert {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
    assert CheckCatalog.enabled_keys() == []
    refute CheckCatalog.any_enabled?()
  end

  describe "a degraded catalog" do
    defp declared_calls(acc \\ 0) do
      receive do
        :provider_asked_what_it_declares -> declared_calls(acc + 1)
      after
        0 -> acc
      end
    end

    test "is kept for a few seconds, not rebuilt (and re-logged) on every call, then asked again" do
      Application.put_env(:phoenix_kit_projects, :check_catalog_degraded_ttl_ms, 60_000)
      FakeCheckProvider.set_degraded(true)
      declared_calls()

      capture_log(fn ->
        assert CheckCatalog.refresh().degraded?
        for _ <- 1..30, do: assert(CheckCatalog.state("host.paid") == :unavailable)
        assert CheckCatalog.degraded?()
      end)

      assert declared_calls() == 1

      # The provider is well again, but the memo has not run out.
      FakeCheckProvider.set_degraded(false)
      assert CheckCatalog.degraded?()

      # Out of time: asked again, healed, and now remembered for good.
      Application.put_env(:phoenix_kit_projects, :check_catalog_degraded_ttl_ms, 0)
      refute CheckCatalog.degraded?()
      declared_calls()
      for _ <- 1..5, do: CheckCatalog.state("host.paid")
      assert declared_calls() == 0
    end

    test "a check can be switched off whatever the catalog says, and on only if it holds it" do
      FakeCheckProvider.set_degraded(true)

      capture_log(fn ->
        assert CheckCatalog.refresh().degraded?
        assert {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
        assert {:ok, _} = CheckCatalog.set_enabled("host.long_gone", false)
        assert {:error, :unknown_check} = CheckCatalog.set_enabled("host.paid", true)
      end)
    end
  end
end
