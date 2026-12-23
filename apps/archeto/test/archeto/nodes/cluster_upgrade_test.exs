defmodule Archeto.Nodes.ClusterUpgradeTest do
  @moduledoc """
  K9 (bd-6ez9yn, `docs/design/remote-workers.md` K§2.4): a cluster node is moved by image.
  The primary names the controller image for its own version (`hello_ok.upgrade{version,
  image}` and the operator's `upgrade`), and a node that cannot patch its own Deployment
  shows `outdated` with the exact `kubectl set image` command.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Actor
  alias Archeto.Nodes
  alias Archeto.Nodes.{Overview, Registry}
  alias Archeto.Settings

  @operator Actor.operator("cli")
  @registry "registry.example.test/arbiter"
  @release "v9.9.9"
  @image "#{@registry}/controller:#{@release}"
  @names_script Path.expand("../../../../../scripts/release-ghcr-names.sh", __DIR__)

  @moduletag :tmp_dir

  setup %{tmp_dir: home} do
    previous = Application.fetch_env(:archeto, :data_dir)
    previous_version = Application.fetch_env(:archeto, :node_primary_version)
    Application.put_env(:archeto, :data_dir, home)
    Application.put_env(:archeto, :node_primary_version, "1.2.3")
    {:ok, _} = Settings.set_nodes_registry(@registry)

    tree = Path.join([home, "releases", @release])
    File.mkdir_p!(Path.join(tree, "bin"))
    File.write!(Path.join(tree, "bin/archeto"), "#!/bin/sh\n")
    File.chmod!(Path.join(tree, "bin/archeto"), 0o755)
    File.ln_s!(tree, Path.join(home, "current"))

    on_exit(fn ->
      restore(:data_dir, previous)
      restore(:node_primary_version, previous_version)
      {:ok, _} = Settings.set_nodes_registry(nil)

      for {pid, _} <- Registry.list(),
          do: Archeto.ProcessTeardown.stop_child(Archeto.Nodes.SessionSupervisor, pid)
    end)

    :ok
  end

  defp restore(key, {:ok, v}), do: Application.put_env(:archeto, key, v)
  defp restore(key, :error), do: Application.delete_env(:archeto, key)

  defp release_repo!(repo) do
    previous = System.get_env("ARCHETO_RELEASE_REPO")
    System.put_env("ARCHETO_RELEASE_REPO", repo)

    on_exit(fn ->
      if previous,
        do: System.put_env("ARCHETO_RELEASE_REPO", previous),
        else: System.delete_env("ARCHETO_RELEASE_REPO")
    end)
  end

  defp enroll!(name, kind) do
    {:ok, %{token: token}} = Nodes.mint_join_token([name: name, kind: kind], @operator)
    {:ok, %{node: node}} = Nodes.redeem_join_token(token, %{kind: kind})
    node
  end

  defp hello(caps \\ %{}, overrides \\ %{}) do
    Map.merge(
      %{
        "agent_version" => "0.0.1",
        "proto" => 1,
        "kind" => "cluster",
        "caps" =>
          Map.merge(%{"backend" => "k8s", "image" => "registry", "upgrade" => "image"}, caps),
        "capacity" => %{"ceiling" => 4},
        "runs" => []
      },
      overrides
    )
  end

  defp attach!(node, params) do
    {:ok, %{hello_ok: ok}} = Registry.attach(node, self(), params, tick_ms: :infinity)
    ok
  end

  describe "hello_ok" do
    test "an outdated cluster node is told an image, not a tarball" do
      ok = attach!(enroll!("k3s", "cluster"), hello())

      assert ok["health"] == "outdated"
      assert ok["upgrade"] == %{"version" => @release, "image" => @image}
      refute Map.has_key?(ok["upgrade"], "sha256")
    end

    test "with no nodes.registry there is no image to name: no upgrade is offered" do
      {:ok, _} = Settings.set_nodes_registry(nil)
      ok = attach!(enroll!("k3s", "cluster"), hello())
      assert ok["health"] == "outdated"
      refute Map.has_key?(ok, "upgrade")
    end

    test "a machine node still gets the tarball spec" do
      ok = attach!(enroll!("box", "machine"), hello(%{}, %{"kind" => "machine"}))
      assert %{"version" => @release, "sha256" => sha} = ok["upgrade"]
      assert is_binary(sha)
      refute Map.has_key?(ok["upgrade"], "image")
    end

    test "a current cluster node is told nothing" do
      ok = attach!(enroll!("k3s", "cluster"), hello(%{}, %{"agent_version" => "1.2.3"}))
      assert ok["health"] == "ready"
      refute Map.has_key?(ok, "upgrade")
    end
  end

  describe "a node that cannot self-upgrade (bd-4kvxun)" do
    alias Archeto.Alerts
    alias Archeto.Tasks.Workspace

    @helm %{
      "self_upgrade" => false,
      "namespace" => "ci-workers",
      "install" => %{"method" => "helm", "release" => "wardmast-node"}
    }

    test "Nodes.upgrade queues nothing and says it needs the operator" do
      node = enroll!("k3s", "cluster")
      attach!(node, hello(@helm))

      assert {:error, :needs_operator} = Nodes.upgrade(node, @operator)
      assert Nodes.get_node(node.id).upgrade_pending_to == nil
      refute_receive {:node_session, {:upgrade, _}}, 20
    end

    test "the row says whether it can self-upgrade" do
      helm = enroll!("helm", "cluster")
      attach!(helm, hello(@helm))
      assert row(helm).self_upgrade? == false

      auto = enroll!("auto", "cluster")
      attach!(auto, hello(%{"self_upgrade" => true}))
      assert row(auto).self_upgrade? == true
    end

    test "a refusal by the controller replaces pending with refused and alerts once" do
      Ash.create!(Workspace, %{name: "refusal-#{System.unique_integer([:positive])}"})
      node = enroll!("auto", "cluster")
      attach!(node, hello(%{"self_upgrade" => true}))
      assert {:ok, _} = Nodes.upgrade(node, @operator)
      assert Nodes.get_node(node.id).upgrade_pending_to == @release

      hb = %{"seq" => 1, "upgrade" => %{"state" => "disabled", "version" => @release}}
      {:ok, _} = Archeto.Nodes.Session.heartbeat(node.id, hb)
      {:ok, _} = Archeto.Nodes.Session.heartbeat(node.id, %{hb | "seq" => 2})

      refreshed = Nodes.get_node(node.id)
      assert refreshed.upgrade_pending_to == nil
      assert refreshed.upgrade_refused_reason =~ "needs operator"

      row = row(node)
      assert row.upgrade_pending_to == nil
      assert row.upgrade_refused =~ "needs operator"

      assert [_] = Enum.filter(Alerts.active(kind: :node_upgrade_refused), &(&1.key == node.id))
    end

    test "a refused upgrade settles and its alert clears once the node reports the release" do
      Ash.create!(Workspace, %{name: "settle-#{System.unique_integer([:positive])}"})
      node = enroll!("auto", "cluster")
      attach!(node, hello(%{"self_upgrade" => true}))
      assert {:ok, _} = Nodes.upgrade(node, @operator)
      Nodes.upgrade_refused(node.id)
      assert Nodes.get_node(node.id).upgrade_refused_reason
      assert [_] = Enum.filter(Alerts.active(kind: :node_upgrade_refused), &(&1.key == node.id))

      :ok = Nodes.settle_pending_upgrade(node.id, @release)

      assert Nodes.get_node(node.id).upgrade_refused_reason == nil
      assert [] = Enum.filter(Alerts.active(kind: :node_upgrade_refused), &(&1.key == node.id))
    end
  end

  describe "Nodes.upgrade/2" do
    test "pushes the image to a connected cluster node and audits it" do
      node = enroll!("k3s", "cluster")
      attach!(node, hello())

      assert {:ok, %{version: @release, image: @image}} = Nodes.upgrade(node, @operator)

      assert_receive {:node_session,
                      {:upgrade, %{"version" => @release, "image" => @image} = payload}}

      refute Map.has_key?(payload, "sha256")

      assert [event] = Nodes.events(kind: :upgraded)
      assert event.detail["image"] == @image
    end

    test "a cluster node needs nodes.registry to be upgraded" do
      node = enroll!("k3s", "cluster")
      attach!(node, hello())
      {:ok, _} = Settings.set_nodes_registry(nil)
      assert {:error, :unavailable} = Nodes.upgrade(node, @operator)
    end

    test "a machine node is unchanged: version and sha256" do
      node = enroll!("box", "machine")
      attach!(node, hello(%{}, %{"kind" => "machine"}))
      assert {:ok, %{version: @release, sha256: sha}} = Nodes.upgrade(node, @operator)
      assert is_binary(sha)
    end
  end

  describe "the outdated row" do
    defp row(node), do: Overview.get(node.id)

    test "without self-upgrade it carries the exact kubectl set image command" do
      node = enroll!("k3s", "cluster")
      attach!(node, hello(%{"self_upgrade" => false, "namespace" => "ci-workers"}))

      row = row(node)
      assert row.kind == :cluster
      assert row.health == :outdated
      assert row.image == @image

      assert row.upgrade_command ==
               "kubectl -n ci-workers set image deployment/wardmast-controller controller=#{@image}"
    end

    test "the namespace defaults to wardmast-workers" do
      node = enroll!("k3s", "cluster")
      attach!(node, hello())

      assert row(node).upgrade_command ==
               "kubectl -n wardmast-workers set image deployment/wardmast-controller controller=#{@image}"
    end

    test "a node that patches itself shows no command: it is on its way" do
      node = enroll!("k3s", "cluster")
      attach!(node, hello(%{"self_upgrade" => true}))
      row = row(node)
      assert row.health == :outdated
      assert row.self_upgrade? == true
      assert row.upgrade_command == nil
    end

    test "a helm install is shown helm upgrade, never kubectl set image" do
      node = enroll!("k3s", "cluster")

      attach!(
        node,
        hello(%{
          "self_upgrade" => false,
          "namespace" => "ci-workers",
          "install" => %{
            "method" => "helm",
            "release" => "wardmast-node",
            "chart" => "oci://ghcr.io/acme/charts/archeto-node"
          }
        })
      )

      row = row(node)
      assert row.health == :outdated
      assert row.install_method == "helm"

      assert row.upgrade_command ==
               "helm upgrade wardmast-node oci://ghcr.io/acme/charts/archeto-node " <>
                 "--version 9.9.9 -n ci-workers --reset-then-reuse-values --set image.tag=v9.9.9 --wait"
    end

    for {label, chart} <- [
          {"the legacy chart", "oci://ghcr.io/wardmast/charts/wardmast-node"},
          {"no chart", nil}
        ] do
      test "a helm install reporting #{label} moves to the repo owner's chart and controller" do
        release_repo!("Acme-Org/arbiter")
        node = enroll!("k3s", "cluster")

        attach!(
          node,
          hello(%{
            "namespace" => "ci-workers",
            "install" => %{"method" => "helm", "release" => "mesaana", "chart" => unquote(chart)}
          })
        )

        {out, 0} = System.cmd("bash", [@names_script, "Acme-Org"])
        names = Map.new(Regex.scan(~r/^(\w+)=(.*)$/m, out), fn [_, k, v] -> {k, v} end)

        assert row(node).upgrade_command ==
                 "helm upgrade mesaana oci://#{names["CHART_REPO"]} --version 9.9.9 -n ci-workers " <>
                   "--reset-then-reuse-values --set image.repository=#{names["CONTROLLER"]} " <>
                   "--set chartRef=oci://#{names["CHART_REPO"]} --set image.tag=v9.9.9 --wait"
      end
    end

    test "a legacy nodes.chart_ref is not repeated in the command" do
      release_repo!("archeto/archeto")
      {:ok, _} = Settings.set_nodes_chart_ref("oci://ghcr.io/wardmast/charts/wardmast-node")
      on_exit(fn -> {:ok, _} = Settings.set_nodes_chart_ref(nil) end)

      node = enroll!("k3s", "cluster")
      attach!(node, hello(%{"install" => %{"method" => "helm"}}))

      command = row(node).upgrade_command
      assert command =~ " oci://ghcr.io/archeto/charts/archeto-node --version"
      refute command =~ "wardmast/"
    end

    test "nodes.chart_ref wins over the chart the node reports" do
      {:ok, _} = Settings.set_nodes_chart_ref("oci://registry.example.test/charts/archeto-node")
      on_exit(fn -> {:ok, _} = Settings.set_nodes_chart_ref(nil) end)

      node = enroll!("k3s", "cluster")

      attach!(
        node,
        hello(%{
          "install" => %{"method" => "helm", "release" => "r1", "chart" => "oci://other/x"}
        })
      )

      assert row(node).upgrade_command =~
               "helm upgrade r1 oci://registry.example.test/charts/archeto-node --version 9.9.9"
    end

    test "a helm install is never told it is on its way, whatever self_upgrade says" do
      node = enroll!("k3s", "cluster")
      attach!(node, hello(%{"self_upgrade" => true, "install" => %{"method" => "helm"}}))
      assert row(node).upgrade_command =~ "helm upgrade "
      refute row(node).upgrade_command =~ "kubectl"
    end

    test "a node that reports no install is a manifest install" do
      node = enroll!("k3s", "cluster")
      attach!(node, hello())
      assert row(node).install_method == "manifest"
    end

    test "a current node, a machine and a node with no registry show no command" do
      current = enroll!("k3s", "cluster")
      attach!(current, hello(%{}, %{"agent_version" => "1.2.3"}))
      assert row(current).upgrade_command == nil

      machine = enroll!("box", "machine")
      attach!(machine, hello(%{}, %{"kind" => "machine"}))
      assert row(machine).upgrade_command == nil

      {:ok, _} = Settings.set_nodes_registry(nil)
      stale = enroll!("k3s-2", "cluster")
      attach!(stale, hello())
      assert row(stale).upgrade_command == nil
    end

    test "a cluster node that never connected has no command" do
      node = enroll!("never", "cluster")
      assert row(node).upgrade_command == nil
      assert row(node).kind == :cluster
    end
  end
end
