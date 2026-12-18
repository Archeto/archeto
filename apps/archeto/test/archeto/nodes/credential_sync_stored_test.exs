defmodule Archeto.Nodes.CredentialSyncStoredTest do
  @moduledoc """
  bd-d6gt2i (K8S-4c): the node carry-back (`CredentialSync.accept/3`) against a login stored
  in `provider_credentials`. There is no `auth.json` at the source: the grant's source is the
  stored login's source string and the mirror is the run's only file.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Accounts
  alias Archeto.Accounts.ProviderAccount
  alias Archeto.Agents.Codex.AuthStore
  alias Archeto.Nodes.CredentialSync

  @moduletag :tmp_dir
  @moduletag :capture_log

  defp auth(refresh, last_refresh, account \\ "acct") do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => "id",
        "access_token" => "access-" <> refresh,
        "refresh_token" => refresh,
        "account_id" => account
      },
      "last_refresh" => last_refresh
    })
  end

  defp ago(seconds),
    do: DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.to_iso8601()

  setup %{tmp_dir: dir} do
    {:ok, account} = Ash.create(ProviderAccount, %{provider: :codex, slug: "cred-sync"})
    seeded = auth("rt-0", ago(3600))
    {:ok, _} = Accounts.rotate_credential(account.id, %{kind: :codex_auth_json, secret: seeded})

    mirror = Path.join(dir, "run-tmp/codex-home/auth.json")
    File.mkdir_p!(Path.dirname(mirror))
    File.write!(mirror, seeded)
    owner = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(owner, :kill) end)

    grant = %{
      run: "run-1",
      provider: "codex",
      source: AuthStore.source(account.id),
      mirror: mirror,
      owner: owner
    }

    %{
      account: account,
      seeded: seeded,
      mirror: mirror,
      grant: grant,
      scratch: Path.join(dir, "data/node-credentials"),
      dir: dir
    }
  end

  defp accept(grant, body, ctx), do: CredentialSync.accept(grant, body, scratch: ctx.scratch)

  test "the source of a Codex run's login is the stored login when an account holds one", ctx do
    assert CredentialSync.source("codex") == AuthStore.source(ctx.account.id)
    assert CredentialSync.source("claude") == nil
  end

  test "a node's rotation is stored (compare-and-swap) and lands in the mirror, with no file at all",
       ctx do
    rotated = auth("rt-1", ago(5))

    assert {:ok, :adopted} = accept(ctx.grant, rotated, ctx)

    assert {:ok, ^rotated} = AuthStore.read(ctx.account.id)
    assert File.read!(ctx.mirror) == rotated
    assert File.ls!(Path.dirname(ctx.mirror)) == ["auth.json"]
  end

  test "an orphaned grant (no mirror) still stores the rotation", ctx do
    rotated = auth("rt-1", ago(5))
    orphan = %{ctx.grant | mirror: nil, owner: nil}

    assert {:ok, :adopted} = accept(orphan, rotated, ctx)
    assert {:ok, ^rotated} = AuthStore.read(ctx.account.id)
  end

  test "the same login again changes nothing; an older or other account's upload is superseded",
       ctx do
    assert {:ok, :unchanged} = accept(ctx.grant, ctx.seeded, ctx)
    assert {:ok, :superseded} = accept(ctx.grant, auth("rt-old", ago(7200)), ctx)
    assert {:ok, :superseded} = accept(ctx.grant, auth("rt-x", ago(5), "other"), ctx)
    assert AuthStore.read(ctx.account.id) == {:ok, ctx.seeded}
  end

  test "two simultaneous carry-backs (a pod and a re-open's sync) leave exactly one valid token",
       ctx do
    first = auth("rt-a", ago(20))
    second = auth("rt-b", ago(10))

    results =
      [first, second]
      |> Enum.map(fn body -> Task.async(fn -> accept(ctx.grant, body, ctx) end) end)
      |> Task.await_many(30_000)

    assert Enum.all?(results, &match?({:ok, r} when r in [:adopted, :superseded], &1))
    assert {:ok, stored} = AuthStore.read(ctx.account.id)
    # the newest login wins no matter which upload landed first
    assert stored == second

    active =
      Archeto.Accounts.ProviderCredential
      |> Ash.read!()
      |> Enum.filter(&(&1.provider_account_id == ctx.account.id and &1.active))

    assert [_one] = active
  end
end
