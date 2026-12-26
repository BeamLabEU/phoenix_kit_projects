defmodule PhoenixKitProjects.Integration.StrictOrderFlagTest do
  @moduledoc """
  The `strict_order` flag (block 2): in the catalog off by default and
  needing `dependencies`, written explicitly `false` by the presets that
  would otherwise leave it to a default, not turned on by "Full", and
  effective on a project when it is on there or in a project above it.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKitProjects.{Features, Order, Projects}

  describe "the catalog entry" do
    test "off by default, needs dependencies, is not a site default" do
      entry = Features.catalog()["strict_order"]

      assert %{default: false, requires: ["dependencies"]} = entry
      refute Map.get(entry, :site_default, false)
    end

    test "is a task gate, and an opt-in one: off on a fresh project, not among Full's flags" do
      gates = Features.gates(fixture_project())
      assert Map.fetch!(gates, :strict_order) == false

      full = Enum.find(Features.presets(), &(&1.key == "full"))
      refute Map.has_key?(full.flags, "strict_order")
      # its neighbours in the opt-in list are as absent, the others are all there
      refute Map.has_key?(full.flags, "billable")
      assert Map.fetch!(full.flags, "dependencies") == true
    end
  end

  describe "on?/2" do
    test "off on a fresh project, on after it is set, off again when dependencies is off" do
      p = fixture_project()
      refute Features.on?(p, "strict_order")

      {:ok, p} = Features.set_flags(p, %{"strict_order" => true})
      assert Features.on?(p, "strict_order")

      {:ok, p} = Features.set_flags(p, %{"dependencies" => false})
      refute Features.on?(p, "strict_order")

      {:ok, p} = Features.set_flags(p, %{"dependencies" => true})
      assert Features.on?(p, "strict_order")
    end
  end

  describe "presets" do
    test "simple and embedded write it explicitly off" do
      for key <- ["simple", "embedded"] do
        preset = Enum.find(Features.presets(), &(&1.key == key))
        assert Map.fetch!(preset.flags, "strict_order") == false
      end
    end

    test "full does not turn it on" do
      p = fixture_project()
      {:ok, p} = Features.apply_preset(p, "full")
      refute Features.on?(p, "strict_order")
    end

    test "a project that had it on keeps it through the standard preset" do
      p = fixture_project()
      {:ok, p} = Features.set_flags(p, %{"strict_order" => true})
      {:ok, p} = Features.apply_preset(p, "standard")
      assert Features.on?(p, "strict_order")
    end

    test "the simple preset turns it off on a project that had it on" do
      p = fixture_project()
      {:ok, p} = Features.set_flags(p, %{"strict_order" => true})
      {:ok, p} = Features.apply_preset(p, "simple")
      refute Features.on?(p, "strict_order")
    end
  end

  describe "Order.enabled_map/1" do
    test "a project's own flag" do
      on = fixture_project()
      off = fixture_project()
      {:ok, _} = Features.set_flags(on, %{"strict_order" => true})

      assert %{} = map = Order.enabled_map([on.uuid, off.uuid])
      assert map[on.uuid] == true
      assert map[off.uuid] == false
    end

    test "a sub-project follows the flag of a project above it" do
      root = fixture_project()
      {:ok, %{child_project: child}} = Projects.create_subproject(root.uuid, %{"name" => "Kid"})

      {:ok, %{child_project: grandchild}} =
        Projects.create_subproject(child.uuid, %{"name" => "Grandkid"})

      map = Order.enabled_map([root.uuid, child.uuid, grandchild.uuid])
      assert Enum.all?(Map.values(map), &(&1 == false))

      {:ok, _} = Features.set_flags(root, %{"strict_order" => true})
      map = Order.enabled_map([root.uuid, child.uuid, grandchild.uuid])
      assert map == %{root.uuid => true, child.uuid => true, grandchild.uuid => true}
    end

    test "the flag only on a child does not reach the parent" do
      root = fixture_project()
      {:ok, %{child_project: child}} = Projects.create_subproject(root.uuid, %{"name" => "Kid"})
      {:ok, _} = Features.set_flags(child, %{"strict_order" => true})

      assert Order.enabled_map([root.uuid, child.uuid]) == %{
               root.uuid => false,
               child.uuid => true
             }
    end

    test "no projects, no answer" do
      assert Order.enabled_map([]) == %{}
    end
  end
end
