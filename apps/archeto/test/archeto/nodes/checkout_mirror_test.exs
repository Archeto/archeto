defmodule Archeto.Nodes.CheckoutMirrorTest do
  @moduledoc """
  K8S-12: an ingest (`Archeto.Nodes.Checkout.ingest/2`) and a seed that takes a
  checkpoint of the work tree (`seed_bundle/2`) mirror the home clone to the object
  store (`Archeto.Nodes.HomeBundles`) before they return, when the checkout context
  names the ticket and repo. A failed mirror never fails either.

  The real node half (`Archeto.NodeAgent.Checkout`) on fixture repos: a forge, a main
  repo cloned from it, and the home clone, a private clone of it.
  """
  use ExUnit.Case, async: false

  import Archeto.Test.HomeBundleFixture
  import ExUnit.CaptureLog

  alias Archeto.NodeAgent.Checkout, as: Node
  alias Archeto.Nodes.{Checkout, HomeBundles}
  alias Archeto.Worker.Worktree

  @moduletag :tmp_dir
  @branch "arbiter/run"
  @repo "ck/repo"
  @ticket "bd-ckmir1"
  @run "0193b1e2-0000-7000-8000-00000000c0de"

  setup %{tmp_dir: tmp} do
    %{forge: forge} = forge!(tmp)
    repo = main_repo!(forge, Path.join(tmp, "cache/repos/repo"))
    use_worktree_root!(Path.join(tmp, "cache/worktrees"))
    store = store(Path.join(tmp, "objects"))
    enable!(store)

    {:ok, home} =
      Worktree.create(repo, @branch, "main", layout: :private_clone, seed_paths: false)

    ctx = %{
      run: @run,
      branch: @branch,
      base: "main",
      home: home,
      scratch: Path.join(tmp, "scratch"),
      ticket: @ticket,
      repo: @repo
    }

    %{home: home, ctx: ctx, tmp: tmp, store: store}
  end

  # The node: seed a shadow from the home clone, work in it, package the snapshot.
  defp node_upload!(c) do
    {:ok, seed} =
      Checkout.seed_bundle(c.home,
        run: @run,
        branch: @branch,
        base: "main",
        dest: Path.join(c.tmp, "seed.bundle")
      )

    shadow = Path.join(c.tmp, "node/shadow")

    {:ok, info} =
      Node.seed(%{
        store: Path.join(c.tmp, "node/store.git"),
        shadow: shadow,
        bundle: seed.path,
        run: @run,
        branch: @branch,
        base: "main"
      })

    File.write!(Path.join(shadow, "lib/node.ex"), "committed on the node\n")
    git!(shadow, ["add", "lib/node.ex"])
    git!(shadow, ["commit", "-q", "-m", "node commit"], author_env())
    File.write!(Path.join(shadow, "README.md"), "forge readme\nedited on the node\n")
    File.write!(Path.join(shadow, "lib/scratch.ex"), "untracked on the node\n")

    {:ok, up} =
      Node.package(%{
        shadow: shadow,
        run: @run,
        branch: @branch,
        known: info.known,
        dest: Path.join(c.tmp, "up.bundle")
      })

    up.path
  end

  defp keys do
    {:ok, entries} = Archeto.ObjectStore.list("bundles/", config: store_config())
    Enum.map(entries, & &1.key)
  end

  defp store_config, do: Application.fetch_env!(:archeto, :home_bundles)[:store][:config]

  test "an ingest mirrors the branch and its new checkpoint before it returns", c do
    upload = node_upload!(c)

    assert {:ok, result} = Checkout.ingest(upload, c.ctx)

    assert {:ok, manifest} = HomeBundles.latest(@repo, @ticket)
    assert manifest.event == "ingest"
    assert manifest.run == @run

    assert manifest.refs == %{
             ("refs/heads/" <> @branch) => result.head,
             Checkout.checkpoint_ref(@run) => result.snapshot
           }

    assert is_binary(manifest.bundle)
  end

  test "a context that names no ticket mirrors nothing (and the ingest is unchanged)", c do
    upload = node_upload!(c)

    assert {:ok, _result} = Checkout.ingest(upload, Map.drop(c.ctx, [:ticket, :repo]))
    assert keys() == []
  end

  test "a failed mirror is logged and does not fail the ingest", c do
    upload = node_upload!(c)
    # A store whose root is a file: every write fails.
    blocked = Path.join(c.tmp, "not-a-dir")
    File.write!(blocked, "")
    enable!(store(blocked))

    log =
      capture_log(fn ->
        assert {:ok, result} = Checkout.ingest(upload, c.ctx)
        assert git!(c.home, ["rev-parse", @branch]) == result.head
      end)

    assert log =~ "could not mirror #{@ticket}"
  end

  test "a seed that checkpoints the clone's uncommitted work mirrors that checkpoint", c do
    File.write!(Path.join(c.home, "README.md"), "forge readme\ncut off mid-task\n")

    assert {:ok, seed} =
             Checkout.seed_bundle(c.home,
               run: @run,
               branch: @branch,
               base: "main",
               dest: Path.join(c.tmp, "seed.bundle"),
               ticket: @ticket,
               repo: @repo
             )

    checkpoint = Map.fetch!(seed.refs, Checkout.checkpoint_ref(@run))

    assert {:ok, manifest} = HomeBundles.latest(@repo, @ticket)
    assert manifest.event == "checkpoint"
    assert manifest.refs[Checkout.checkpoint_ref(@run)] == checkpoint
  end

  test "a seed with nothing to checkpoint mirrors nothing", c do
    assert {:ok, _seed} =
             Checkout.seed_bundle(c.home,
               run: @run,
               branch: @branch,
               base: "main",
               dest: Path.join(c.tmp, "seed.bundle"),
               ticket: @ticket,
               repo: @repo
             )

    assert keys() == []
  end
end
