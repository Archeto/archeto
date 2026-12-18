defmodule Archeto.Quota.GrantDbTest do
  @moduledoc """
  The quota poller's dedicated Claude grant held in an encrypted
  `provider_credentials` row (`:cli_credentials_grant`, bd-832hdm / K8S-4e)
  instead of a `.credentials.json` on a disk a pod does not have.

  Covers: the row's payload being read for the poll, a refresh that runs the
  CLI against a private tmp `CLAUDE_CONFIG_DIR` and persists the rotated
  payload back with compare-and-swap, and two refreshers never both rotating.
  """
  use Archeto.DataCase, async: false

  # Linux-only: the fake CLI is run under GNU `timeout` by the refresher.
  @moduletag :linux
  @moduletag :tmp_dir

  alias Archeto.Accounts
  alias Archeto.Accounts.Credentials
  alias Archeto.Accounts.ProviderCredential
  alias Archeto.Leader.Lease
  alias Archeto.Quota.GrantFile
  alias Archeto.Quota.GrantRefresher
  alias Archeto.Quota.GrantStore

  @hour_ms 3_600_000

  setup %{tmp_dir: tmp_dir} do
    :ok = Lease.ensure_table!()

    cwd =
      Path.join(System.tmp_dir!(), "grant-db-cwd-#{System.unique_integer([:positive])}")

    File.mkdir_p!(cwd)
    on_exit(fn -> File.rm_rf(cwd) end)

    {:ok, account} = Accounts.create_account(%{provider: :claude, slug: "db-grant"})

    %{
      cwd: cwd,
      account: account,
      record: Path.join(tmp_dir, "cli-record"),
      tmp_dir: tmp_dir
    }
  end

  defp now_ms, do: System.system_time(:millisecond)

  defp payload(access, expires_at_ms, refresh \\ "refresh-1") do
    Jason.encode!(%{
      "claudeAiOauth" => %{
        "accessToken" => access,
        "refreshToken" => refresh,
        "expiresAt" => expires_at_ms
      }
    })
  end

  defp store_grant!(account, json) do
    {:ok, credential} =
      Accounts.rotate_credential(account.id, %{kind: :cli_credentials_grant, secret: json})

    credential
  end

  defp active_grants(account) do
    require Ash.Query

    ProviderCredential
    |> Ash.Query.filter(
      provider_account_id == ^account.id and kind == :cli_credentials_grant and active == true
    )
    |> Ash.read!()
  end

  # A stand-in for `claude`: records the config dir it was given (and whether a
  # grant was in it), then rewrites `$CLAUDE_CONFIG_DIR/.credentials.json` the
  # way a real refresh rotates it.
  defp fake_cli!(%{tmp_dir: tmp_dir, record: record}, mode) do
    path = Path.join(tmp_dir, "fake-claude")

    body =
      case mode do
        :renews ->
          rotate_script("renewed-access", "refresh-2", "")

        :slow_renews ->
          rotate_script("renewed-access", "refresh-2", "sleep 1\n")
      end

    File.write!(path, """
    #!/bin/sh
    {
      echo "config_dir=$CLAUDE_CONFIG_DIR"
      echo "had_grant=$(test -f "$CLAUDE_CONFIG_DIR/.credentials.json" && echo yes || echo no)"
      echo "seen_refresh=$(grep -o 'refresh-[0-9]' "$CLAUDE_CONFIG_DIR/.credentials.json" | head -1)"
    } >> "#{record}"
    #{body}
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp rotate_script(access, refresh, prefix) do
    prefix <>
      ~s(printf '{"claudeAiOauth":{"accessToken":"#{access}","refreshToken":"#{refresh}","expiresAt":%s}}' ) <>
      ~s("#{now_ms() + 8 * @hour_ms}" > "$CLAUDE_CONFIG_DIR/.credentials.json"\nexit 0)
  end

  defp start_refresher(ctx, cli, name) do
    start_supervised!(
      Supervisor.child_spec(
        {GrantRefresher,
         [
           name: nil,
           enabled: true,
           interval_ms: @hour_ms,
           claude_cmd: cli,
           cwd: ctx.cwd,
           grants_fun: fn -> Credentials.quota_grants() end
         ]},
        id: name
      )
    )
  end

  defp record_lines(record) do
    case File.read(record) do
      {:ok, body} -> String.split(body, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  describe "the stored grant" do
    test "rotate_credential stores the payload encrypted and the account reports a db grant",
         %{account: account} do
      store_grant!(account, payload("db-access", now_ms() + @hour_ms))

      assert {:ok, ref} = Credentials.account_quota_grant_path(account.id)
      assert GrantStore.db_ref?(ref)

      assert {:ok, %GrantFile{access_token: "db-access", path: ^ref}} = GrantFile.read(ref)

      assert [%{account_id: id, path: ^ref}] = Credentials.quota_grants()
      assert id == account.id
    end

    test "refuses a payload with no access token", %{account: account} do
      assert {:error, {:invalid_credentials_grant, :no_access_token}} =
               Accounts.rotate_credential(account.id, %{
                 kind: :cli_credentials_grant,
                 secret: ~s({"claudeAiOauth":{}})
               })
    end

    test "a stored grant supersedes the account's path reference", %{
      account: account,
      tmp_dir: tmp_dir
    } do
      dir = Path.join(tmp_dir, "quota-claude")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, ".credentials.json"), payload("disk-access", now_ms() + 1000))

      {:ok, _} =
        Accounts.rotate_credential(account.id, %{kind: :cli_credentials_path, secret: dir})

      store_grant!(account, payload("db-access", now_ms() + @hour_ms))

      assert {:ok, ref} = Credentials.account_quota_grant_path(account.id)
      assert GrantStore.db_ref?(ref)
    end
  end

  describe "the quota poll" do
    setup context do
      Application.put_env(:archeto, :oauth_usage_http_stub, true)
      Req.Test.set_req_test_to_shared(context)
      on_exit(fn -> Archeto.Quota.OAuthUsage.reset_cooldown!(context.account.id) end)
      :ok
    end

    test "authenticates with the stored grant's access token, re-read every poll", %{
      account: account,
      tmp_dir: tmp_dir
    } do
      test_pid = self()

      Req.Test.stub(Archeto.Quota.OAuthUsage.HTTP, fn conn ->
        send(test_pid, {:usage_call, Plug.Conn.get_req_header(conn, "authorization")})
        Req.Test.json(conn, %{"seven_day_sonnet" => %{"utilization" => 42}})
      end)

      store_grant!(account, payload("db-token-1", now_ms() + @hour_ms))

      assert {:ok, _} = Archeto.Quota.capture_oauth_usage(account.id)
      assert_received {:usage_call, ["Bearer db-token-1"]}

      # A refresh rotated the stored grant: the next poll uses the new token.
      store_grant!(account, payload("db-token-2", now_ms() + @hour_ms, "refresh-2"))
      Archeto.Quota.OAuthUsage.reset_cooldown!(account.id)

      assert {:ok, _} = Archeto.Quota.capture_oauth_usage(account.id)
      assert_received {:usage_call, ["Bearer db-token-2"]}

      # No .credentials.json was ever put on disk for it.
      assert Path.wildcard(Path.join(tmp_dir, "**/.credentials.json"), match_dot: true) == []
    end
  end

  describe "refreshing with no .credentials.json on persistent disk" do
    test "runs the CLI in a private tmp config dir and persists the rotated grant to the DB",
         ctx do
      %{account: account, record: record} = ctx
      old = store_grant!(account, payload("old-access", now_ms() + 60_000))
      pid = start_refresher(ctx, fake_cli!(ctx, :renews), :solo)

      GrantRefresher.tick(pid)

      # The CLI saw the stored grant (refresh-1), in a dir that is gone afterwards.
      assert ["config_dir=" <> dir, "had_grant=yes", "seen_refresh=refresh-1"] =
               record_lines(record)

      refute File.exists?(dir)
      refute File.exists?(Path.join(dir, ".credentials.json"))

      # The rotation landed in the DB: a new active row, the old one retired.
      assert [%{id: new_id} = new] = active_grants(account)
      refute new_id == old.id
      assert ProviderCredential.secret(new) =~ "renewed-access"
      assert ProviderCredential.secret(new) =~ "refresh-2"

      {:ok, ref} = Credentials.account_quota_grant_path(account.id)
      assert {:ok, %GrantFile{access_token: "renewed-access"}} = GrantFile.read(ref)

      assert %{grants: %{^ref => %{status: :ok}}} = GrantRefresher.state(pid)
    end

    test "leaves a grant alone while its access token is far from expiry", ctx do
      store_grant!(ctx.account, payload("fresh", now_ms() + 2 * @hour_ms))
      pid = start_refresher(ctx, fake_cli!(ctx, :renews), :idle)

      GrantRefresher.tick(pid)

      assert record_lines(ctx.record) == []
    end
  end

  describe "reporting" do
    test "credential health reads the stored grant and names the arb re-login", %{
      account: account
    } do
      store_grant!(account, payload("db-access", now_ms() + @hour_ms))

      [entry] = Archeto.Accounts.CredentialHealth.for_account(account, refresher: nil)
      assert entry.kind == :quota_grant
      assert entry.access_expires_at

      store_grant!(account, ~s({"claudeAiOauth":{"accessToken":"x","expiresAt":1}}))
      [stale] = Archeto.Accounts.CredentialHealth.for_account(account, refresher: nil)
      refute stale.health == :ok
      assert stale.relogin =~ "arb account rotate claude:db-grant --kind cli_credentials_grant"
    end

    test "a failing stored grant pages with the arb command, not a config dir", %{
      account: account
    } do
      ws = Ash.create!(Archeto.Tasks.Workspace, %{name: "grant-db-ws"})
      ref = GrantStore.db_ref(account.id)

      :ok =
        Archeto.Messages.CoordinatorNotifier.quota_grant_failing(
          %{workspace_id: ws.id, account: "claude:db-grant"},
          ref,
          {:refresh_failed, :cli_timeout}
        )

      [msg] = Archeto.Messages.Message.inbox(Archeto.Messages.Message.coordinator_ref())
      assert msg.subject =~ "stored grant of claude:db-grant"
      assert msg.body =~ "arb account rotate claude:db-grant --kind cli_credentials_grant"
      refute msg.body =~ "CLAUDE_CONFIG_DIR=db"
    end
  end

  describe "single writer" do
    test "a rotation based on a superseded row is refused (compare-and-swap)", %{
      account: account
    } do
      first = store_grant!(account, payload("a", now_ms() + 1000))
      _newer = store_grant!(account, payload("b", now_ms() + @hour_ms, "refresh-9"))

      assert {:error, :stale} =
               Accounts.rotate_grant_payload(
                 account.id,
                 first.id,
                 payload("from-the-loser", now_ms() + 8 * @hour_ms)
               )

      assert [only] = active_grants(account)
      assert ProviderCredential.secret(only) =~ "refresh-9"
      refute ProviderCredential.secret(only) =~ "from-the-loser"
    end

    test "two refreshers at once run the CLI once; the loser re-reads the winner's grant",
         ctx do
      %{account: account, record: record} = ctx
      store_grant!(account, payload("old-access", now_ms() + 60_000))
      cli = fake_cli!(ctx, :slow_renews)
      a = start_refresher(ctx, cli, :a)
      b = start_refresher(ctx, cli, :b)

      tasks = Enum.map([a, b], fn pid -> Task.async(fn -> GrantRefresher.tick(pid) end) end)
      Enum.each(tasks, &Task.await(&1, 30_000))

      # Exactly one CLI run: one config_dir / had_grant / seen_refresh triple.
      assert length(record_lines(record)) == 3

      assert [%{} = row] = active_grants(account)
      assert ProviderCredential.secret(row) =~ "refresh-2"

      # A later tick of either sees the renewed grant and does nothing.
      GrantRefresher.tick(a)
      GrantRefresher.tick(b)
      assert length(record_lines(record)) == 3

      {:ok, ref} = Credentials.account_quota_grant_path(account.id)
      assert %{grants: %{^ref => %{status: :ok}}} = GrantRefresher.state(a)
      assert %{grants: %{^ref => %{status: :ok}}} = GrantRefresher.state(b)
    end
  end
end
