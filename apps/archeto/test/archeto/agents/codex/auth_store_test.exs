defmodule Archeto.Agents.Codex.AuthStoreTest do
  @moduledoc """
  bd-d6gt2i (K8S-4c): the ChatGPT `auth.json` held encrypted in `provider_credentials`
  (kind `:codex_auth_json`), rotated by compare-and-swap.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Accounts
  alias Archeto.Accounts.{Credentials, ProviderAccount, ProviderCredential}
  alias Archeto.Agents.Codex.AuthStore

  require Ash.Query

  @moduletag :capture_log
  @moduletag :tmp_dir

  defp auth(refresh, last_refresh \\ "2026-10-01T00:00:00Z", account \\ "acct") do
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

  defp account!(provider \\ :codex, slug \\ "store") do
    {:ok, account} = Ash.create(ProviderAccount, %{provider: provider, slug: slug})
    account
  end

  defp store!(account, body) do
    {:ok, cred} = Accounts.rotate_credential(account.id, %{kind: :codex_auth_json, secret: body})
    cred
  end

  defp active(account) do
    ProviderCredential
    |> Ash.Query.filter(provider_account_id == ^account.id and active == true)
    |> Ash.read!()
  end

  describe "Accounts.rotate_credential/2 with kind :codex_auth_json" do
    test "stores the login encrypted and reads it back" do
      account = account!()
      body = auth("rt-1")
      cred = store!(account, body)

      assert cred.kind == :codex_auth_json
      refute is_binary(cred.encrypted_secret) and cred.encrypted_secret =~ "rt-1"
      assert {:ok, ^body} = AuthStore.read(account.id)
    end

    test "refuses a body that is not a usable login" do
      account = account!()

      assert {:error, {:invalid_codex_auth, _}} =
               Accounts.rotate_credential(account.id, %{kind: :codex_auth_json, secret: "nope"})

      assert {:error, {:invalid_codex_auth, _}} =
               Accounts.rotate_credential(account.id, %{
                 kind: :codex_auth_json,
                 secret: ~s({"tokens":{}})
               })
    end

    test "refuses a non-string secret instead of crashing" do
      account = account!()

      for secret <- [%{"tokens" => %{"refresh_token" => "rt"}}, 42, ["x"]] do
        assert {:error, {:invalid_codex_auth, :not_a_usable_login}} =
                 Accounts.rotate_credential(account.id, %{kind: :codex_auth_json, secret: secret})
      end

      assert AuthStore.read(account.id) == :none
    end

    test "is a codex account's credential only" do
      claude = account!(:claude, "not-codex")

      assert {:error, {:kind_not_supported, :codex_auth_json, :claude}} =
               Accounts.rotate_credential(claude.id, %{
                 kind: :codex_auth_json,
                 secret: auth("rt-1")
               })
    end

    test "never becomes a worker env value" do
      account = account!()
      store!(account, auth("rt-1"))
      {:ok, ws} = Ash.create(Archeto.Tasks.Workspace, %{name: "ws", prefix: "cs"})
      {:ok, _} = Accounts.attach_workspace(ws.id, :codex, account.id)

      assert Credentials.workspace_pairs(ws.id, :codex) == []
      assert Credentials.install_credential("CODEX_HOME") == :none
    end
  end

  describe "read/1" do
    test "is :none without a stored login" do
      assert AuthStore.read(account!().id) == :none
      assert AuthStore.read("not-a-uuid") == :none
    end
  end

  describe "compare_and_swap/3" do
    test "replaces the active row when the expected body is still current" do
      account = account!()
      old = auth("rt-1")
      new = auth("rt-2", "2026-10-02T00:00:00Z")
      first = store!(account, old)

      assert :ok = AuthStore.compare_and_swap(account.id, old, new)
      assert {:ok, ^new} = AuthStore.read(account.id)

      assert [%{id: id}] = active(account)
      refute id == first.id
    end

    test "a stale expected body loses without touching the stored login" do
      account = account!()
      old = auth("rt-1")
      winner = auth("rt-2", "2026-10-02T00:00:00Z")
      loser = auth("rt-3", "2026-10-03T00:00:00Z")
      store!(account, old)

      assert :ok = AuthStore.compare_and_swap(account.id, old, winner)
      assert {:error, :conflict} = AuthStore.compare_and_swap(account.id, old, loser)
      assert {:ok, ^winner} = AuthStore.read(account.id)
      assert length(active(account)) == 1
    end

    test "two simultaneous swaps from the same login leave exactly one valid token" do
      account = account!()
      old = auth("rt-1")
      store!(account, old)
      candidates = [auth("rt-a", "2026-10-02T00:00:00Z"), auth("rt-b", "2026-10-02T00:00:01Z")]

      results =
        candidates
        |> Enum.map(fn new ->
          Task.async(fn -> AuthStore.compare_and_swap(account.id, old, new) end)
        end)
        |> Task.await_many(30_000)

      assert Enum.sort(results) == [:ok, {:error, :conflict}]
      assert [%{id: _}] = active(account)
      assert {:ok, stored} = AuthStore.read(account.id)
      assert stored in candidates
    end

    test "without a stored login there is nothing to swap" do
      account = account!()

      assert {:error, :no_credential} =
               AuthStore.compare_and_swap(account.id, auth("a"), auth("b"))
    end
  end

  describe "import_file/2" do
    test "imports an existing auth.json as the account's login", %{tmp_dir: dir} do
      account = account!()
      path = Path.join(dir, "auth.json")
      body = auth("rt-import")
      File.write!(path, body)

      assert {:ok, _cred} = AuthStore.import_file(account.id, path)
      assert {:ok, ^body} = AuthStore.read(account.id)
      assert File.read!(path) == body
    end

    test "refuses a missing or malformed file", %{tmp_dir: dir} do
      account = account!()

      assert {:error, {:unreadable, :enoent}} =
               AuthStore.import_file(account.id, Path.join(dir, "none"))

      bad = Path.join(dir, "bad.json")
      File.write!(bad, "{}")
      assert {:error, {:invalid_codex_auth, _}} = AuthStore.import_file(account.id, bad)
    end
  end

  describe "source_for/1" do
    test "names the workspace's codex account holding a stored login, else nil" do
      account = account!()
      {:ok, ws} = Ash.create(Archeto.Tasks.Workspace, %{name: "ws", prefix: "cs"})
      {:ok, _} = Accounts.attach_workspace(ws.id, :codex, account.id)

      assert AuthStore.source_for(ws.id) == nil
      store!(account, auth("rt-1"))
      assert AuthStore.source_for(ws.id) == "codex-account://" <> account.id
      # No workspace in hand: the install's only stored login.
      assert AuthStore.source_for(nil) == "codex-account://" <> account.id
    end

    test "a workspace attached to a parked account never borrows another account's login" do
      parked = account!(:codex, "parked")
      other = account!(:codex, "other")
      store!(parked, auth("rt-1"))
      store!(other, auth("rt-2", "2026-10-01T00:00:00Z", "other"))
      {:ok, ws} = Ash.create(Archeto.Tasks.Workspace, %{name: "ws", prefix: "cs"})
      {:ok, _} = Accounts.attach_workspace(ws.id, :codex, parked.id)

      assert AuthStore.source_for(ws.id) == "codex-account://" <> parked.id

      {:ok, _} = Accounts.update_account(parked.id, %{enabled: false})

      assert AuthStore.source_for(ws.id) == nil
      # A workspace with no codex link still gets the install's lone enabled login.
      {:ok, free} = Ash.create(Archeto.Tasks.Workspace, %{name: "free", prefix: "cf"})
      assert AuthStore.source_for(free.id) == "codex-account://" <> other.id
    end

    test "a workspace-less lookup is ambiguous across two logins" do
      store!(account!(:codex, "one"), auth("rt-1"))
      store!(account!(:codex, "two"), auth("rt-2", "2026-10-01T00:00:00Z", "other"))
      assert AuthStore.source_for(nil) == nil
    end
  end
end
