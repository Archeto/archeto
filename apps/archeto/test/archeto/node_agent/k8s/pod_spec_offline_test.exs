defmodule Archeto.NodeAgent.K8s.PodSpecOfflineTest do
  @moduledoc """
  bd-766yji: the pod of a command-only run (`RunSpec`'s `offline`): the tree
  read-only but for the named paths, no certificate or secret in the command's
  container, and no snapshotter.
  """
  use ExUnit.Case, async: true

  import Archeto.Test.K8sPodFixtures

  @moduletag :linux

  @wt "/home/arbiter/worktrees/bd-1nfuq5"

  defp offline_spec(overrides \\ %{}) do
    run_spec(
      Map.merge(
        %{
          "mounts" => [
            %{"kind" => "worktree", "path" => @wt},
            %{"kind" => "home", "path" => "/var/lib/arb/run/home"},
            %{"kind" => "tmp", "path" => "/tmp"}
          ],
          "env" => %{"HEX_OFFLINE" => "1"},
          "secrets" => %{},
          "command" => ["sh", "-c", "echo \"$0\"", "mix test"],
          "checkout" => %{"branch" => "feature/x", "base" => "main", "read_only" => true},
          "offline" => %{"timeout_s" => 90, "writable" => ["_build", "deps", "priv/plts"]}
        },
        overrides
      )
    )
  end

  defp mount_at(pod, path),
    do: Enum.find(worker(pod)["volumeMounts"], &(&1["mountPath"] == path))

  test "a pod is built from the spec the primary's dispatcher composes" do
    dir = Path.join(System.tmp_dir!(), "pod-offline-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    wire = Archeto.Test.OfflineFakes.composed_spec!(dir, "off-pod")
    # The fixtures' controller serves one install and one registry.
    ref = "#{registry()}/w@sha256:" <> String.duplicate("a", 64)
    wire = put_in(wire["image"]["ref"], ref)
    wire = %{wire | "install" => "inst-1"}
    assert {:ok, spec} = Archeto.NodeAgent.RunSpec.validate(wire)

    pod = build!(spec)

    assert mount_at(pod, wire["cwd"])["readOnly"]
    assert List.last(worker(pod)["command"]) == "mix test"
    refute Enum.any?(worker(pod)["volumeMounts"], &(&1["name"] in ["run", "ca"]))
  end

  test "the tree and .git are read-only, the writable paths are not" do
    pod = build!(offline_spec())

    assert mount_at(pod, @wt) == %{
             "name" => "work",
             "mountPath" => @wt,
             "subPath" => "wt",
             "readOnly" => true
           }

    assert mount_at(pod, @wt <> "/.git")["readOnly"]

    for rel <- ["_build", "deps", "priv/plts"] do
      assert mount_at(pod, "#{@wt}/#{rel}") == %{
               "name" => "work",
               "mountPath" => "#{@wt}/#{rel}",
               "subPath" => "wt/#{rel}"
             }
    end

    # A parent is listed before what is mounted inside it.
    paths = Enum.map(worker(pod)["volumeMounts"], & &1["mountPath"])
    assert Enum.find_index(paths, &(&1 == @wt)) < Enum.find_index(paths, &(&1 == @wt <> "/deps"))
  end

  test "the command's container has no certificate, no secret, no bridge and no wrapper" do
    pod = build!(offline_spec())
    worker = worker(pod)

    refute Enum.any?(worker["volumeMounts"], &(&1["name"] in ["run", "ca"]))
    assert worker["command"] == ["tini", "--", "sh", "-c", "echo \"$$0\"", "mix test"]

    env = Map.new(worker["env"], &{&1["name"], &1["value"]})
    assert env["HEX_OFFLINE"] == "1"
    refute Enum.any?(Map.keys(env), &String.starts_with?(&1, "ARB_"))
  end

  test "no snapshotter and no event feed; services still run" do
    pod =
      build!(offline_spec(%{"services" => [%{"preset" => "postgres"}]}), %{event_feed: true})

    assert Enum.map(containers(pod), & &1["name"]) == ["seed", "svc-postgres", "worker"]

    refute Enum.any?(
             Map.keys(pod["metadata"]["annotations"] || %{}),
             &String.ends_with?(&1, "/events")
           )
  end

  test "the pod's deadline follows the command's limit" do
    assert build!(offline_spec())["spec"]["activeDeadlineSeconds"] == 90 + 1800
  end

  test "seed replaces a symlink at a writable path before the command sees it" do
    seed = container(build!(offline_spec()), "seed")
    assert ["sh", "-c", script, "sh", "_build", "deps", "priv/plts"] = seed["command"]
    refute script =~ "exec /opt/arbiter/bin/seed"
    assert script =~ "/opt/arbiter/bin/seed\n"
  end

  describe "the seed step's writable paths" do
    setup do
      root =
        Path.join(System.tmp_dir!(), "arb-offline-seed-#{System.unique_integer([:positive])}")

      wt = Path.join(root, "wt")
      File.mkdir_p!(Path.join(wt, "lib"))
      on_exit(fn -> File.rm_rf!(root) end)
      %{root: root, wt: wt}
    end

    defp run_step(root, paths) do
      System.cmd(
        "sh",
        ["-c", "set -eu\n" <> Archeto.NodeAgent.K8s.PodScripts.writable(), "sh" | paths],
        env: [{"ARB_WORK_ROOT", root}],
        stderr_to_stdout: true
      )
    end

    test "are made, and a link at or above one is replaced, not followed", %{root: root, wt: wt} do
      File.ln_s!("lib", Path.join(wt, "_build"))
      File.ln_s!("lib", Path.join(wt, "priv"))
      File.write!(Path.join(wt, "seeded.txt"), "x")

      assert {_, 0} = run_step(root, ["_build", "priv/plts", "seeded.txt"])

      for dir <- ["_build", "priv", "priv/plts"] do
        assert {:ok, %File.Stat{type: :directory}} = File.lstat(Path.join(wt, dir))
      end

      assert File.ls!(Path.join(wt, "lib")) == []
      assert File.regular?(Path.join(wt, "seeded.txt"))
    end

    test "a path through a file fails the run", %{root: root, wt: wt} do
      File.write!(Path.join(wt, "deps"), "not a directory")
      assert {_, status} = run_step(root, ["deps/x"])
      assert status != 0
    end
  end
end
