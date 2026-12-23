defmodule Archeto.Worker.ContainerSpawnRemoteCodexStoredTest do
  @moduledoc """
  bd-d6gt2i (K8S-4c): a remote Codex run whose ChatGPT login lives in `provider_credentials`
  (`AuthStore`), not in an `auth.json` on the primary's disk. The operator's codex home holds
  a `config.toml` only: there is no `CODEX_HOME/auth.json` anywhere on the primary except the
  run's own mirror under its tmp dir.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Accounts
  alias Archeto.Accounts.ProviderAccount
  alias Archeto.Agents.Codex.{AuthStore, ConfigDir}
  alias Archeto.Agents.SecurityPolicy
  alias Archeto.Test.GitFixture
  alias Archeto.Worker.CliSetFixture
  alias Archeto.Worker.ContainerSpawn
  alias Archeto.Worker.PrivateClone
  alias Archeto.Worker.ReferenceMount
  alias Archeto.Worker.RunReferences

  @moduletag :capture_log

  defp auth(refresh, stamp) do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => "id",
        "access_token" => "access-" <> refresh,
        "refresh_token" => refresh,
        "account_id" => "acct"
      },
      "last_refresh" => stamp
    })
  end

  defp put_env!(key, value) do
    previous = Application.fetch_env(:archeto, key)
    Application.put_env(:archeto, key, value)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:archeto, key, v)
        :error -> Application.delete_env(:archeto, key)
      end
    end)
  end

  setup do
    ctx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n"})
    {:ok, clone} = PrivateClone.create(ctx.checkout, "feature/bd-d6gt2i", "main")

    dir = Path.join(ctx.root, "scratch")
    File.mkdir_p!(dir)
    proxy = Path.join(dir, "proxy.sock")
    bridge = Path.join(dir, "arb.sock")
    File.write!(proxy, "")
    File.write!(bridge, "")

    # The operator's codex home has NO auth.json: only the backend config.
    source_home = Path.join(dir, "operator-codex")
    File.mkdir_p!(source_home)
    File.write!(Path.join(source_home, "config.toml"), ~s(model = "personal"\n))
    put_env!(:worker_codex_source_home, source_home)

    {:ok, account} = Ash.create(ProviderAccount, %{provider: :codex, slug: "k8s4c"})
    stored = auth("rt-STORED-1", "2026-10-01T00:00:00Z")
    {:ok, _} = Accounts.rotate_credential(account.id, %{kind: :codex_auth_json, secret: stored})

    cli_opts = CliSetFixture.put(Path.join(dir, "cli"))
    tmp_dir = Path.join(dir, "run-tmp")
    File.mkdir_p!(tmp_dir)

    put_env!(:worker_container_available, true)
    put_env!(:worker_container_network_available, true)
    put_env!(:worker_container_image, nil)

    egress = fn _opts ->
      {:ok, [proxy_socket: proxy, proxy_port: 41_001, bridges: [{41_002, bridge}]], "rtest"}
    end

    ref = "registry.example.com/arb/beam@sha256:" <> String.duplicate("b", 64)
    node = %{id: Ecto.UUID.generate(), kind: "machine", caps: %{"image" => "registry"}}

    opts =
      [
        provider: "codex",
        policy:
          SecurityPolicy.merge(SecurityPolicy.base(), %{"sandbox" => %{"backend" => "podman"}}),
        worktree_path: clone,
        owner: self(),
        task_id: "bd-d6gt2i-test",
        arb_token: "arb-secret-token",
        tmp_dir: tmp_dir,
        image: "localhost/arb-test/codex:1",
        podman: "/usr/bin/podman",
        egress: egress,
        node: node,
        publish: [stub: fn _ -> {:ok, %{ref: ref}} end]
      ] ++ cli_opts

    Map.merge(ctx, %{
      clone: clone,
      source_home: source_home,
      account: account,
      stored: stored,
      opts: opts
    })
  end

  defp wire_spec!(ctx, request) do
    port_args = %{
      argv: [ContainerSpawn.provider_path("codex"), "exec", "the prompt"],
      cd: ctx.clone,
      env: ContainerSpawn.apply_env([], request)
    }

    {:ok, spec} = ContainerSpawn.remote_spec(request, port_args, "run-d6gt2i-1")
    spec |> Jason.encode!() |> Jason.decode!()
  end

  defp login_in(spec) do
    Enum.find_value(spec["secret_files"], fn
      {_name, %{"link" => "auth.json", "content" => content}} -> Base.decode64!(content)
      _ -> nil
    end)
  end

  defp mirror(request), do: Path.join(request.config_dir, "auth.json")

  test "no auth.json exists in the operator's codex home, yet the spec carries the stored login",
       ctx do
    refute File.exists?(Path.join(ctx.source_home, "auth.json"))
    assert ConfigDir.source_home() == ctx.source_home

    assert {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)

    assert File.read!(mirror(request)) == ctx.stored
    assert login_in(wire_spec!(ctx, request)) == ctx.stored
    refute File.exists?(Path.join(ctx.source_home, "auth.json"))
  end

  test "the grant names the stored login as its source", ctx do
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)

    assert ContainerSpawn.credential_grant(request) == %{
             provider: "codex",
             source: AuthStore.source(ctx.account.id),
             mirror: mirror(request)
           }
  end

  test "a re-open stores what a node's carry-back left in the mirror, then carries it", ctx do
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    rotated = auth("rt-STORED-2", "2026-10-02T00:00:00Z")
    File.write!(mirror(request), rotated)

    wire = wire_spec!(ctx, request)

    assert {:ok, ^rotated} = AuthStore.read(ctx.account.id)
    assert login_in(wire) == rotated
    refute File.exists?(Path.join(ctx.source_home, "auth.json"))
  end

  test "a re-open pulls a newer stored login a sibling rotated into the mirror", ctx do
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    sibling = auth("rt-STORED-sibling", "2026-10-03T00:00:00Z")
    :ok = AuthStore.compare_and_swap(ctx.account.id, ctx.stored, sibling)

    wire = wire_spec!(ctx, request)

    assert File.read!(mirror(request)) == sibling
    assert login_in(wire) == sibling
  end

  test "teardown stores the mirror's rotation", ctx do
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    rotated = auth("rt-STORED-final", "2026-10-02T00:00:00Z")
    File.write!(mirror(request), rotated)

    port_args = %{
      argv: [ContainerSpawn.provider_path("codex"), "exec", "the prompt"],
      cd: ctx.clone,
      env: [],
      remote: %{node: ctx.opts[:node], request: request, run_id: "run-d6gt2i", prepared: nil}
    }

    assert :ok = ContainerSpawn.teardown(port_args)
    assert {:ok, ^rotated} = AuthStore.read(ctx.account.id)
  end

  test "a host that has not migrated keeps the file path", ctx do
    {:ok, _} = Accounts.delete_account(ctx.account.id, hard: false)
    other = auth("rt-FILE", "2026-10-01T00:00:00Z")
    File.write!(Path.join(ctx.source_home, "auth.json"), other)
    # the account is soft-deleted (parked): the install has no stored login any more
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)

    assert File.read!(mirror(request)) == other

    assert ContainerSpawn.credential_grant(request).source ==
             Path.join(ctx.source_home, "auth.json")
  end

  # bd-yonpn9: the run's references travel with a remote placement.
  test "a policy with reference mounts is placed, and the spec mounts them", ctx do
    path = Path.join(ctx.root, "_refs/bd-d6gt2i/0-specs")
    File.mkdir_p!(path)

    mount = %ReferenceMount{
      name: "0-specs",
      repo: "specs",
      ref: "main",
      sha: String.duplicate("a", 40),
      source: :ticket,
      mount_path: path
    }

    opts = Keyword.update!(ctx.opts, :policy, &RunReferences.apply_policy(&1, [mount]))

    assert {:ok, request} = ContainerSpawn.prepare_remote(opts)
    assert request.references == [mount]

    assert Enum.find(wire_spec!(ctx, request)["mounts"], &(&1["kind"] == "reference"))["path"] ==
             path
  end
end
