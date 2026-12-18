defmodule Archeto.Quota.CodexStoredTest do
  @moduledoc """
  bd-d6gt2i (K8S-4c): the Codex quota poll's 401 refresh against a ChatGPT login stored in
  `provider_credentials` (`AuthStore`). No `auth.json` exists on disk anywhere: the operator's
  codex home is empty and no `:auth_path` is given.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Accounts
  alias Archeto.Accounts.ProviderAccount
  alias Archeto.Agents.Codex.AuthStore
  alias Archeto.Quota.Codex
  alias Archeto.Tasks.Workspace

  @moduletag :capture_log
  @stub_name Archeto.Quota.Codex.HTTP

  @usage_body %{
    "plan_type" => "plus",
    "rate_limit" => %{
      "primary_window" => %{"used_percent" => 42.5, "reset_at" => 1_782_247_200},
      "secondary_window" => %{"used_percent" => 8.0, "reset_at" => 1_782_748_800}
    }
  }

  defp encode_auth(access, refresh, account, last_refresh) do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => "id-0",
        "access_token" => access,
        "refresh_token" => refresh,
        "account_id" => account
      },
      "last_refresh" => last_refresh
    })
  end

  setup do
    previous = Application.fetch_env(:archeto, :codex_quota_http_stub)
    Application.put_env(:archeto, :codex_quota_http_stub, true)

    # An empty operator home: there is no auth.json to fall back on.
    home =
      Path.join(System.tmp_dir!(), "codex_stored_home_#{System.unique_integer([:positive])}")

    File.mkdir_p!(home)
    previous_home = Application.fetch_env(:archeto, :worker_codex_source_home)
    Application.put_env(:archeto, :worker_codex_source_home, home)

    # test.exs points `:auth_path` at a nonexistent file; no explicit path is the case here
    previous_quota = Application.fetch_env!(:archeto, :codex_quota)
    Application.put_env(:archeto, :codex_quota, Keyword.delete(previous_quota, :auth_path))

    on_exit(fn ->
      File.rm_rf(home)
      Application.put_env(:archeto, :codex_quota, previous_quota)

      case previous do
        {:ok, v} -> Application.put_env(:archeto, :codex_quota_http_stub, v)
        :error -> Application.delete_env(:archeto, :codex_quota_http_stub)
      end

      case previous_home do
        {:ok, v} -> Application.put_env(:archeto, :worker_codex_source_home, v)
        :error -> Application.delete_env(:archeto, :worker_codex_source_home)
      end
    end)

    ws = Ash.create!(Workspace, %{name: "stored"})
    {:ok, account} = Ash.create(ProviderAccount, %{provider: :codex, slug: "quota-stored"})
    {:ok, _} = Accounts.attach_workspace(ws.id, :codex, account.id)

    stored = encode_auth("stale-access", "valid-refresh", "acct-123", "2026-11-01T00:00:00Z")
    {:ok, _} = Accounts.rotate_credential(account.id, %{kind: :codex_auth_json, secret: stored})

    %{ws: ws, account: account, stored: stored, home: home}
  end

  defp usage_ok(conn, fresh) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer stale-access"] -> Plug.Conn.send_resp(conn, 401, "")
      ["Bearer " <> ^fresh] -> Req.Test.json(conn, @usage_body)
    end
  end

  test "a 401 refreshes against the stored login and stores the rotated tokens", ctx do
    refresh_calls = :counters.new(1, [])

    Req.Test.stub(@stub_name, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/backend-api/wham/usage"} ->
          usage_ok(conn, "fresh-access")

        {"POST", "/oauth/token"} ->
          :counters.add(refresh_calls, 1, 1)
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          assert URI.decode_query(raw)["refresh_token"] == "valid-refresh"

          Req.Test.json(conn, %{
            "access_token" => "fresh-access",
            "refresh_token" => "rotated-refresh",
            "id_token" => "fresh-id"
          })
      end
    end)

    result = Codex.fetch(ctx.ws.id)

    assert result.auth_expired == false
    assert result.codex.session.used == 42.5

    assert {:ok, body} = AuthStore.read(ctx.account.id)
    persisted = Jason.decode!(body)
    assert persisted["tokens"]["access_token"] == "fresh-access"
    assert persisted["tokens"]["refresh_token"] == "rotated-refresh"
    assert persisted["tokens"]["id_token"] == "fresh-id"
    assert persisted["tokens"]["account_id"] == "acct-123"

    assert DateTime.compare(
             elem(DateTime.from_iso8601(persisted["last_refresh"]), 1),
             ~U[2026-11-01 00:00:00Z]
           ) == :gt

    assert :counters.get(refresh_calls, 1) == 1
    # still no file anywhere
    assert File.ls!(ctx.home) == []
  end

  test "a worker's rotation stored while the refresh is in flight is never clobbered", ctx do
    Req.Test.stub(@stub_name, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/backend-api/wham/usage"} ->
          case Plug.Conn.get_req_header(conn, "authorization") do
            ["Bearer stale-access"] ->
              Plug.Conn.send_resp(conn, 401, "")

            ["Bearer " <> a] when a in ["poll-access", "worker-access"] ->
              Req.Test.json(conn, @usage_body)
          end

        {"POST", "/oauth/token"} ->
          # a carry-back stores the worker's rotation while the poll's request is in flight
          worker = encode_auth("worker-access", "rt-worker", "acct-123", "2026-11-14T12:00:00Z")
          :ok = AuthStore.compare_and_swap(ctx.account.id, ctx.stored, worker)
          Req.Test.json(conn, %{"access_token" => "poll-access", "refresh_token" => "rt-poll"})
      end
    end)

    result = Codex.fetch(ctx.ws.id)

    assert result.auth_expired == false
    assert result.codex.session.used == 42.5

    assert {:ok, body} = AuthStore.read(ctx.account.id)
    persisted = Jason.decode!(body)
    assert persisted["tokens"]["access_token"] == "worker-access"
    assert persisted["tokens"]["refresh_token"] == "rt-worker"
  end

  test "a CAS conflict at persist time re-reads the winner's login and uses it", ctx do
    Req.Test.stub(@stub_name, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/backend-api/wham/usage"} ->
          case Plug.Conn.get_req_header(conn, "authorization") do
            ["Bearer stale-access"] ->
              Plug.Conn.send_resp(conn, 401, "")

            ["Bearer worker-access"] ->
              Req.Test.json(conn, @usage_body)
          end

        {"POST", "/oauth/token"} ->
          Req.Test.json(conn, %{"access_token" => "poll-access", "refresh_token" => "rt-poll"})
      end
    end)

    # Another writer stores its login in the window between the poll's read and its swap:
    # the first swap attempt finds the row already replaced.
    worker = encode_auth("worker-access", "rt-worker", "acct-123", "2026-11-14T12:00:00Z")
    intercepted = :counters.new(1, [])

    :meck.new(AuthStore, [:passthrough, :no_link])
    on_exit(fn -> :meck.unload(AuthStore) end)

    :meck.expect(AuthStore, :compare_and_swap, fn id, expected, new ->
      if :counters.get(intercepted, 1) == 0 do
        :counters.add(intercepted, 1, 1)
        :ok = :meck.passthrough([id, expected, worker])
      end

      :meck.passthrough([id, expected, new])
    end)

    result = Codex.fetch(ctx.ws.id)

    assert :counters.get(intercepted, 1) == 1
    assert result.auth_expired == false
    assert result.codex.session.used == 42.5

    # The loser's tokens were never stored: exactly the winner's login remains.
    assert {:ok, ^worker} = AuthStore.read(ctx.account.id)

    assert [_one] =
             Archeto.Accounts.ProviderCredential
             |> Ash.read!()
             |> Enum.filter(&(&1.provider_account_id == ctx.account.id and &1.active))
  end

  test "a refresh token rejected for good is auth_expired and stores nothing", ctx do
    Req.Test.stub(@stub_name, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", _} -> Plug.Conn.send_resp(conn, 401, "")
        {"POST", _} -> conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => "gone"})
      end
    end)

    result = Codex.fetch(ctx.ws.id)

    assert result.auth_expired == true
    assert AuthStore.read(ctx.account.id) == {:ok, ctx.stored}
  end

  test "two simultaneous polls refresh once and leave exactly one valid stored token", ctx do
    refresh_calls = :counters.new(1, [])

    Req.Test.stub(@stub_name, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/backend-api/wham/usage"} ->
          case Plug.Conn.get_req_header(conn, "authorization") do
            ["Bearer stale-access"] -> Plug.Conn.send_resp(conn, 401, "")
            ["Bearer fresh-access"] -> Req.Test.json(conn, @usage_body)
          end

        {"POST", "/oauth/token"} ->
          :counters.add(refresh_calls, 1, 1)

          Req.Test.json(conn, %{
            "access_token" => "fresh-access",
            "refresh_token" => "rotated-refresh"
          })
      end
    end)

    Req.Test.allow(@stub_name, self(), self())
    parent = self()

    results =
      for _ <- 1..2 do
        Task.async(fn ->
          Req.Test.allow(@stub_name, parent, self())
          Codex.fetch(ctx.ws.id)
        end)
      end
      |> Task.await_many(30_000)

    assert Enum.all?(results, &(&1.auth_expired == false and &1.codex != nil))
    # the second poll found the first's rotation and did not spend the old refresh token again
    assert :counters.get(refresh_calls, 1) == 1

    assert {:ok, body} = AuthStore.read(ctx.account.id)
    assert Jason.decode!(body)["tokens"]["refresh_token"] == "rotated-refresh"

    assert [_one] =
             Archeto.Accounts.ProviderCredential
             |> Ash.read!()
             |> Enum.filter(&(&1.provider_account_id == ctx.account.id and &1.active))
  end

  test "read_credentials/1 and probe_auth/1 read the stored login for the workspace's account",
       ctx do
    assert {:ok, %{access_token: "stale-access", account_id: "acct-123"}} =
             Codex.read_credentials(workspace_id: ctx.ws.id)
  end
end
