defmodule Archeto.Workflows.CodeReview.RemoteReviewTest do
  @moduledoc """
  bd-cb9yxg (K8S-4d): a Tier-2 review (`state[:review_cwd]`, an agentic reviewer
  against an untrusted PR head) runs on a node when the workspace's
  `worker.placement` allows it, as a read-only RunSpec, and on the server only
  when placement allows local.
  """
  use ExUnit.Case, async: true

  alias Archeto.NodeAgent.RunSpec
  alias Archeto.Tasks.Workspace
  alias Archeto.Workflows.CodeReview.RemoteReview

  defp ws(mode, worker \\ %{}, sandbox \\ %{"backend" => "podman"}) do
    %Workspace{
      id: "ws-1",
      config: %{
        "worker" => Map.put(worker, "placement", mode),
        "agent" => %{"security" => %{"sandbox" => sandbox}}
      }
    }
  end

  defp row(name, attrs \\ []) do
    Map.merge(
      %{
        id: "node-" <> name,
        name: name,
        state: :online,
        health: :ready,
        labels: [],
        workspace_ids: [],
        live: 0,
        max: 2
      },
      Map.new(attrs)
    )
  end

  defp place(workspace, rows) do
    key = "review-t-#{System.unique_integer([:positive])}"

    try do
      RemoteReview.place(workspace, key, nodes: rows, remote_available?: true)
    after
      RemoteReview.release(key)
    end
  end

  describe "place/3: where a Tier-2 review runs" do
    test "local_only and prefer_local keep it on the server, without looking at a node" do
      for mode <- ["local_only", "prefer_local"] do
        assert :local == place(ws(mode), [row("a")])
      end

      # no workspace at all (an ad-hoc review) is local_only
      assert :local == place(nil, [row("a")])
    end

    test "prefer_remote and remote_only take a node with a free slot" do
      for mode <- ["prefer_remote", "remote_only"] do
        assert {:node, %{name: "a"}} = place(ws(mode), [row("a")])
      end
    end

    test "prefer_remote with no node free falls back to the server" do
      assert :local == place(ws("prefer_remote"), [])
      assert :local == place(ws("prefer_remote"), [row("full", live: 2)])
    end

    test "remote_only with no node free is held, never local" do
      assert {:held, info} = place(ws("remote_only"), [row("full", live: 2)])
      assert info.mode == :remote_only
      assert is_binary(info.message)
    end

    test "the workspace's node allowlist bounds which node takes the untrusted PR head" do
      # `placement_nodes` names node b; only a is free.
      workspace = &ws(&1, %{"placement_nodes" => ["name:b"]})

      assert :local == place(workspace.("prefer_remote"), [row("a")])
      assert {:held, info} = place(workspace.("remote_only"), [row("a")])
      assert info.mode == :remote_only

      # the allowed node, when free, takes it
      for mode <- ["prefer_remote", "remote_only"] do
        assert {:node, %{name: "b"}} = place(workspace.(mode), [row("a"), row("b")])
      end
    end

    test "a bwrap workspace cannot run its review on a node: server (prefer_remote) or held" do
      bwrap = fn mode -> ws(mode, %{}, %{"backend" => "bwrap"}) end

      assert :local == place(bwrap.("prefer_remote"), [row("a")])
      assert {:held, %{mode: :remote_only}} = place(bwrap.("remote_only"), [row("a")])
    end

    test "sandbox.backend: auto lets a node take it" do
      auto = ws("prefer_remote", %{}, %{"backend" => "auto"})
      assert {:node, %{name: "a"}} = place(auto, [row("a")])
    end

    test "an unknown placement value is local_only, not remote" do
      assert :local == place(ws("elsewhere"), [row("a")])
    end
  end

  describe "local_allowed?/1" do
    test "only remote_only forbids the server" do
      assert RemoteReview.local_allowed?(nil)
      assert RemoteReview.local_allowed?(ws("local_only"))
      assert RemoteReview.local_allowed?(ws("prefer_local"))
      assert RemoteReview.local_allowed?(ws("prefer_remote"))
      refute RemoteReview.local_allowed?(ws("remote_only"))
    end
  end

  describe "build_spec/4: the read-only RunSpec" do
    setup do
      # not the ExUnit tmp_dir: its leaf carries the test name, and a spec path may not hold ":"
      proxy = Path.join(System.tmp_dir!(), "rr-proxy-#{System.unique_integer([:positive])}.sock")
      File.write!(proxy, "")
      on_exit(fn -> File.rm(proxy) end)

      request = %{
        name: "arb-review-1",
        image: %{
          tag: "localhost/x:1",
          plan: nil,
          ref: "reg.example/r/worker@sha256:" <> String.duplicate("a", 64)
        },
        worktree: "/work/clone",
        home: "/work/home",
        config_dir: "/work/config",
        config_files: %{},
        tmp_dir: "/work/tmp",
        prompt_paths: [],
        network: [proxy_socket: proxy, socat: "socat"],
        env: [],
        services: [],
        limits: %{},
        checkout: %{
          home: "/work/clone",
          branch: "arbiter/review",
          base: "main",
          seeded_paths: [],
          config_dir: "/work/config",
          read_only?: true
        },
        task_id: "review-1"
      }

      %{request: request}
    end

    test "is a spec the node's allowlist accepts, with a read-only checkout", %{request: request} do
      assert {:ok, spec} =
               RemoteReview.build_spec(
                 request,
                 ["claude", "--print"],
                 %{path: "/work/tmp/prompt.txt", content: "review this"},
                 "review-run-1"
               )

      assert {:ok, %RunSpec{} = validated} = RunSpec.validate(spec)
      assert validated.checkout.read_only?
      assert spec["checkout"]["read_only"] == true
      assert spec["extra_args"] in [nil, []]
    end

    test "the prompt rides as a read-only prompt mount and is fed on stdin", %{request: request} do
      {:ok, spec} =
        RemoteReview.build_spec(
          request,
          ["claude", "--print"],
          %{path: "/work/tmp/prompt.txt", content: "review this"},
          "review-run-1"
        )

      prompt = Enum.find(spec["mounts"], &(&1["kind"] == "prompt"))
      assert prompt["path"] == "/work/tmp/prompt.txt"
      assert Base.decode64!(prompt["content"]) == "review this"
      assert Enum.join(spec["command"], " ") =~ "< '/work/tmp/prompt.txt'"
    end

    test "refuses a request whose checkout is not read-only", %{request: request} do
      writable = put_in(request.checkout.read_only?, false)

      assert {:error, :checkout_not_read_only} =
               RemoteReview.build_spec(
                 writable,
                 ["claude"],
                 %{path: "/work/tmp/prompt.txt", content: "x"},
                 "review-run-1"
               )

      assert {:error, :checkout_not_read_only} =
               RemoteReview.build_spec(
                 %{request | checkout: nil},
                 ["claude"],
                 %{path: "/work/tmp/prompt.txt", content: "x"},
                 "review-run-1"
               )
    end
  end

  describe "collect/2" do
    test "gathers the stream until the exit status" do
      handle = {:remote, {"n", "r", make_ref()}}
      send(self(), {handle, {:data, {:eol, "{\"type\":\"a\"}"}}})
      send(self(), {handle, {:data, {:noeol, "tail"}}})
      send(self(), {handle, {:outcome, %{oom?: false, exit_code: 0}}})
      send(self(), {handle, {:exit_status, 0}})

      assert {:ok, 0, "{\"type\":\"a\"}\ntail"} = RemoteReview.collect(handle, 1_000)
    end

    test "a line the port split into :noeol fragments is rejoined without a newline inside it" do
      handle = {:remote, {"n", "r", make_ref()}}
      send(self(), {handle, {:data, {:noeol, "{\"type\":\"res"}}})
      send(self(), {handle, {:data, {:eol, "ult\"}"}}})
      send(self(), {handle, {:data, {:eol, "{\"type\":\"b\"}"}}})
      send(self(), {handle, {:exit_status, 0}})

      assert {:ok, 0, "{\"type\":\"result\"}\n{\"type\":\"b\"}\n"} =
               RemoteReview.collect(handle, 1_000)
    end

    test "a lost node is an error, not an empty review" do
      handle = {:remote, {"n", "r", make_ref()}}
      send(self(), {handle, {:outcome, %{oom?: false, exit_code: nil, node_lost?: true}}})
      send(self(), {handle, {:exit_status, 137}})

      assert {:error, :node_lost, _raw} = RemoteReview.collect(handle, 1_000)
    end

    test "times out when the run never ends" do
      handle = {:remote, {"n", "r", make_ref()}}
      assert {:error, :timeout, ""} = RemoteReview.collect(handle, 10)
    end
  end
end
