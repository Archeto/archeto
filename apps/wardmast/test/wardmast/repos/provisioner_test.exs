defmodule Wardmast.Repos.ProvisionerTest do
  # Mutates Application env (:repo_paths, :worktree_root) and WARDMAST_CACHE_ROOT.
  use ExUnit.Case, async: false

  alias Wardmast.Config.Paths
  alias Wardmast.Repos.Provisioner
  alias Wardmast.Worker.PrivateClone

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: tmp} do
    # A local bare repo is the "forge": one commit on main.
    forge = Path.join(tmp, "forge/acme.git")
    seed = Path.join(tmp, "seed")
    File.mkdir_p!(forge)
    git!(forge, ["init", "--bare", "-b", "main"])
    git!(tmp, ["clone", forge, seed])
    git!(seed, ["config", "user.email", "t@example.com"])
    git!(seed, ["config", "user.name", "T"])
    git!(seed, ["checkout", "-b", "main"])
    File.write!(Path.join(seed, "README.md"), "one\n")
    git!(seed, ["add", "."])
    git!(seed, ["commit", "-m", "one"])
    git!(seed, ["push", "origin", "main"])

    previous = Application.fetch_env(:wardmast, :repo_paths)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:wardmast, :repo_paths, v)
        :error -> Application.delete_env(:wardmast, :repo_paths)
      end
    end)

    %{forge: forge, seed: seed}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp spec(name, path, url), do: %{name: name, path: path, url: url, workspace: nil}

  describe "ensure_clone/2" do
    test "clones a missing main repo from the forge", %{tmp_dir: tmp, forge: forge} do
      path = Path.join(tmp, "cache/repos/acme")

      assert {:ok, :cloned} = Provisioner.ensure_clone(spec("acme", path, forge))
      assert File.regular?(Path.join(path, "README.md"))
      assert git!(path, ["remote", "get-url", "origin"]) =~ forge
      # No half-clone is left beside it.
      assert File.ls!(Path.dirname(path)) == ["acme"]
    end

    test "fetches an existing checkout instead of re-cloning", %{
      tmp_dir: tmp,
      forge: forge,
      seed: seed
    } do
      path = Path.join(tmp, "cache/repos/acme")
      assert {:ok, :cloned} = Provisioner.ensure_clone(spec("acme", path, forge))

      # A marker only a surviving checkout can carry, and a new forge commit.
      File.write!(Path.join(path, "LOCAL"), "mine\n")
      File.write!(Path.join(seed, "two.txt"), "two\n")
      git!(seed, ["add", "."])
      git!(seed, ["commit", "-m", "two"])
      git!(seed, ["push", "origin", "main"])
      forge_head = String.trim(git!(seed, ["rev-parse", "HEAD"]))

      assert {:ok, :fetched} = Provisioner.ensure_clone(spec("acme", path, forge))
      assert File.read!(Path.join(path, "LOCAL")) == "mine\n"
      assert String.trim(git!(path, ["rev-parse", "origin/main"])) == forge_head
    end

    test "an existing checkout whose fetch fails stays usable (host install offline)", %{
      tmp_dir: tmp,
      forge: forge
    } do
      path = Path.join(tmp, "cache/repos/acme")
      assert {:ok, :cloned} = Provisioner.ensure_clone(spec("acme", path, forge))
      git!(path, ["remote", "set-url", "origin", Path.join(tmp, "gone.git")])

      assert {:ok, {:fetch_failed, message}} = Provisioner.ensure_clone(spec("acme", path, nil))
      assert is_binary(message)
    end

    test "a failing clone is an error and leaves nothing at the path", %{tmp_dir: tmp} do
      path = Path.join(tmp, "cache/repos/acme")

      assert {:error, {:clone_failed, message}} =
               Provisioner.ensure_clone(spec("acme", path, Path.join(tmp, "missing.git")))

      assert is_binary(message)
      refute File.exists?(path)
      assert File.ls!(Path.dirname(path)) == []
    end

    test "a missing repo with no url is skipped, not failed", %{tmp_dir: tmp} do
      assert {:ok, {:skipped, :no_url}} =
               Provisioner.ensure_clone(spec("acme", Path.join(tmp, "nope"), nil))
    end

    test "a non-empty directory that is not a git repo is an error", %{tmp_dir: tmp, forge: forge} do
      path = Path.join(tmp, "occupied")
      File.mkdir_p!(path)
      File.write!(Path.join(path, "x"), "x")

      assert {:error, {:not_a_git_repo, ^path}} =
               Provisioner.ensure_clone(spec("acme", path, forge))
    end

    test "credentials embedded in the url never reach the error", %{tmp_dir: tmp} do
      url = "https://user:s3cr3t-token@127.0.0.1:1/acme.git"

      assert {:error, {:clone_failed, message}} =
               Provisioner.ensure_clone(spec("acme", Path.join(tmp, "c/acme"), url))

      refute message =~ "s3cr3t-token"
    end
  end

  describe "server" do
    test "clones every app :repo_paths entry at boot and reports ready", %{
      tmp_dir: tmp,
      forge: forge
    } do
      path = Path.join(tmp, "cache/repos/acme")

      Application.put_env(:wardmast, :repo_paths, %{
        "acme" => %{"path" => path, "url" => forge}
      })

      pid = start_supervised!({Provisioner, name: :prov_ok, workspaces: fn -> [] end})
      assert :ok = Provisioner.await(pid, 30_000)
      assert Provisioner.readiness(pid) == :ok
      assert File.dir?(Path.join(path, ".git"))
    end

    test "a clone failure keeps readiness failing and names the repo", %{tmp_dir: tmp} do
      Application.put_env(:wardmast, :repo_paths, %{
        "acme" => %{"path" => Path.join(tmp, "cache/repos/acme"), "url" => "/nonexistent/x.git"}
      })

      pid =
        start_supervised!(
          {Provisioner, name: :prov_fail, workspaces: fn -> [] end, retry_ms: nil}
        )

      assert {:error, {:failed, ["acme"]}} = Provisioner.await(pid, 30_000)
      assert Provisioner.readiness(pid) == {:error, {:repos, ["acme"]}}
    end

    test "readiness is pending until provisioning ends", %{tmp_dir: tmp} do
      Application.put_env(:wardmast, :repo_paths, %{
        "acme" => %{"path" => Path.join(tmp, "r/acme"), "url" => "/nonexistent/x.git"}
      })

      gate = self()

      pid =
        start_supervised!(
          {Provisioner,
           name: :prov_pending,
           workspaces: fn ->
             send(gate, {:collecting, self()})

             receive do
               :go -> []
             end
           end,
           retry_ms: nil}
        )

      assert_receive {:collecting, collector}
      assert Provisioner.readiness(pid) == {:error, {:repos, []}}
      send(collector, :go)
      assert {:error, {:failed, ["acme"]}} = Provisioner.await(pid, 30_000)
    end

    test "a failed repo is retried and readiness recovers once the forge is back", %{
      tmp_dir: tmp,
      forge: forge
    } do
      path = Path.join(tmp, "cache/repos/acme")
      url = Path.join(tmp, "late.git")
      Application.put_env(:wardmast, :repo_paths, %{"acme" => %{"path" => path, "url" => url}})

      pid =
        start_supervised!(
          {Provisioner, name: :prov_retry, workspaces: fn -> [] end, retry_ms: 50}
        )

      assert {:error, {:failed, ["acme"]}} = Provisioner.await(pid, 30_000)

      File.cp_r!(forge, url)
      assert :ok = Provisioner.await(pid, 30_000, retry: true)
      assert Provisioner.readiness(pid) == :ok
    end

    test "a crashing pass keeps the server alive and readiness at 503", %{tmp_dir: tmp} do
      Application.put_env(:wardmast, :repo_paths, %{
        "acme" => %{"path" => Path.join(tmp, "r/acme"), "url" => "/nonexistent/x.git"}
      })

      pid =
        start_supervised!(
          {Provisioner, name: :prov_crash, workspaces: fn -> raise "boom" end, retry_ms: nil}
        )

      assert {:error, {:failed, [_ | _]}} = Provisioner.await(pid, 30_000)
      assert {:error, {:repos, [_ | _]}} = Provisioner.readiness(pid)
      assert GenServer.whereis(:prov_crash) == pid
    end

    test "refresh on a healthy server keeps readiness :ok while the pass runs", %{
      tmp_dir: tmp,
      forge: forge
    } do
      path = Path.join(tmp, "cache/repos/acme")
      Application.put_env(:wardmast, :repo_paths, %{"acme" => %{"path" => path, "url" => forge}})
      gate = self()

      pid =
        start_supervised!(
          {Provisioner,
           name: :prov_refresh,
           workspaces: fn ->
             send(gate, {:collecting, self()})

             receive do
               :go -> []
             end
           end,
           retry_ms: nil}
        )

      assert_receive {:collecting, first}
      send(first, :go)
      assert :ok = Provisioner.await(pid, 30_000)

      :ok = Provisioner.refresh(pid)
      assert_receive {:collecting, second}
      assert Provisioner.readiness(pid) == :ok
      send(second, :go)
      assert Provisioner.readiness(pid) == :ok
    end

    test "readiness is :ok when no provisioner runs" do
      assert Provisioner.readiness(:no_such_provisioner) == :ok
    end
  end

  describe "one cache root" do
    setup %{tmp_dir: tmp} do
      root = Path.join(tmp, "cache")
      previous = System.get_env("WARDMAST_CACHE_ROOT")
      prev_wt = Application.fetch_env(:wardmast, :worktree_root)
      System.put_env("WARDMAST_CACHE_ROOT", root)
      Application.delete_env(:wardmast, :worktree_root)

      on_exit(fn ->
        if previous,
          do: System.put_env("WARDMAST_CACHE_ROOT", previous),
          else: System.delete_env("WARDMAST_CACHE_ROOT")

        case prev_wt do
          {:ok, v} -> Application.put_env(:wardmast, :worktree_root, v)
          :error -> :ok
        end
      end)

      %{root: root}
    end

    test "repos and worktrees resolve under the cache root", %{root: root} do
      assert Paths.cache_root() == root
      assert Paths.repos_root() == Path.join(root, "repos")
      assert Paths.worktree_root() == Path.join(root, "worktrees")
    end

    test "alternates of a worktree clone stay valid under the cache root", %{
      root: root,
      forge: forge
    } do
      repo = Path.join(Paths.repos_root(), "acme")
      assert {:ok, :cloned} = Provisioner.ensure_clone(spec("acme", repo, forge))
      git!(repo, ["config", "user.email", "t@example.com"])
      git!(repo, ["config", "user.name", "T"])

      assert {:ok, clone} = PrivateClone.create(repo, "feature/x", "main", [])
      assert String.starts_with?(clone, Paths.worktree_root() <> "/")

      alternates = Path.join(clone, ".git/objects/info/alternates")
      [objects | _] = alternates |> File.read!() |> String.split("\n", trim: true)

      assert String.starts_with?(objects, root <> "/")
      assert objects == Path.join(repo, ".git/objects")
      assert File.dir?(objects)
      # Valid in practice, not just on paper: git resolves every object through it.
      assert git!(clone, ["fsck", "--connectivity-only"]) != nil
      assert git!(clone, ["rev-parse", "origin/main"]) =~ ~r/^[0-9a-f]{40}/
    end
  end
end
