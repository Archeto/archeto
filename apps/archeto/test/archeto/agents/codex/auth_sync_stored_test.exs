defmodule Archeto.Agents.Codex.AuthSyncStoredTest do
  @moduledoc """
  bd-d6gt2i: `AuthSync` against a login stored in `provider_credentials`
  (`AuthStore.source/1`) instead of an `auth.json` on disk. No file exists at the source.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Accounts
  alias Archeto.Accounts.ProviderAccount
  alias Archeto.Agents.Codex.{AuthStore, AuthSync}

  @moduletag :capture_log
  @moduletag :tmp_dir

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
    {:ok, account} = Ash.create(ProviderAccount, %{provider: :codex, slug: "stored-sync"})
    stored = auth("rt-0", ago(3600))

    {:ok, _} =
      Accounts.rotate_credential(account.id, %{kind: :codex_auth_json, secret: stored})

    run = Path.join(dir, "run/codex-home/auth.json")
    File.mkdir_p!(Path.dirname(run))
    %{account: account, source: AuthStore.source(account.id), run: run, stored: stored}
  end

  test "seed/2 copies the stored login to a private regular file", %{source: s, run: r, stored: b} do
    assert :ok = AuthSync.seed(s, r)
    assert File.read!(r) == b
    assert {:ok, %File.Stat{type: :regular, mode: mode}} = File.lstat(r)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "seed/2 with no stored login is :no_source", %{run: r} do
    {:ok, other} = Ash.create(ProviderAccount, %{provider: :codex, slug: "empty"})
    assert :no_source = AuthSync.seed(AuthStore.source(other.id), r)
    refute File.exists?(r)
  end

  test "sync/2 adopts a rotated run copy into the stored login", %{
    account: a,
    source: s,
    run: r
  } do
    rotated = auth("rt-1", ago(60))
    File.write!(r, rotated)

    assert :adopted = AuthSync.sync(s, r)
    assert {:ok, ^rotated} = AuthStore.read(a.id)
    assert :unchanged = AuthSync.sync(s, r)
  end

  test "sync/2 drops an older rotation and another account's login", %{
    account: a,
    source: s,
    run: r,
    stored: stored
  } do
    File.write!(r, auth("rt-old", ago(7200)))
    assert :superseded = AuthSync.sync(s, r)

    File.write!(r, auth("rt-x", ago(60), "someone-else"))
    assert :superseded = AuthSync.sync(s, r)

    assert {:ok, ^stored} = AuthStore.read(a.id)
  end

  test "sync_locked/2 adopts too", %{account: a, source: s, run: r} do
    rotated = auth("rt-1", ago(60))
    File.write!(r, rotated)
    assert :adopted = AuthSync.sync_locked(s, r)
    assert {:ok, ^rotated} = AuthStore.read(a.id)
  end

  test "pull/2 replaces an unrotated run copy with a newer stored login", %{
    account: a,
    source: s,
    run: r,
    stored: stored
  } do
    File.write!(r, auth("rt-older", ago(7200)))
    assert :pulled = AuthSync.pull(s, r)
    assert File.read!(r) == stored
    assert {:ok, ^stored} = AuthStore.read(a.id)
  end

  # Another writer (a quota poll, a carry-back on another node) stores `competitor` in the
  # window between this carry-back's read of the stored login and its swap: the first swap
  # finds the row already replaced.
  defp lose_first_swap_to(competitor) do
    seen = :counters.new(1, [])
    :meck.new(AuthStore, [:passthrough, :no_link])
    on_exit(fn -> :meck.unload(AuthStore) end)

    :meck.expect(AuthStore, :compare_and_swap, fn id, expected, new ->
      if :counters.get(seen, 1) == 0 do
        :counters.add(seen, 1, 1)
        :ok = :meck.passthrough([id, expected, competitor])
      end

      :meck.passthrough([id, expected, new])
    end)

    seen
  end

  test "a CAS conflict re-reads and still adopts a carry-back newer than the winner", %{
    account: a,
    source: s,
    run: r
  } do
    competitor = auth("rt-competitor", ago(1800))
    ours = auth("rt-ours", ago(60))
    seen = lose_first_swap_to(competitor)
    File.write!(r, ours)

    assert :adopted = AuthSync.sync(s, r)
    assert :counters.get(seen, 1) == 1
    assert {:ok, ^ours} = AuthStore.read(a.id)
    assert length(active_rows(a)) == 1
  end

  test "a CAS conflict re-reads and drops a carry-back older than the winner", %{
    account: a,
    source: s,
    run: r
  } do
    competitor = auth("rt-competitor", ago(10))
    seen = lose_first_swap_to(competitor)
    File.write!(r, auth("rt-ours", ago(60)))

    assert :superseded = AuthSync.sync(s, r)
    assert :counters.get(seen, 1) == 1
    assert {:ok, ^competitor} = AuthStore.read(a.id)
    assert length(active_rows(a)) == 1
  end

  defp active_rows(account) do
    Archeto.Accounts.ProviderCredential
    |> Ash.read!()
    |> Enum.filter(&(&1.provider_account_id == account.id and &1.active))
  end

  test "two run copies carried back at once leave exactly the newest stored", %{
    account: a,
    source: s,
    tmp_dir: dir
  } do
    run_a = Path.join(dir, "ra/codex-home/auth.json")
    run_b = Path.join(dir, "rb/codex-home/auth.json")
    File.mkdir_p!(Path.dirname(run_a))
    File.mkdir_p!(Path.dirname(run_b))
    older = auth("rt-a", ago(120))
    newer = auth("rt-b", ago(30))
    File.write!(run_a, older)
    File.write!(run_b, newer)

    results =
      [run_a, run_b]
      |> Enum.map(fn run -> Task.async(fn -> AuthSync.sync(s, run) end) end)
      |> Task.await_many(30_000)

    assert :adopted in results
    assert {:ok, ^newer} = AuthStore.read(a.id)

    assert [_one] =
             Archeto.Accounts.ProviderCredential
             |> Ash.read!()
             |> Enum.filter(&(&1.provider_account_id == a.id and &1.active))
  end
end
