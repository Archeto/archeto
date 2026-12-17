defmodule Archeto.Doctor.HeadlessTest do
  # bd-c51abk (K8S-4b): the server has no agent CLIs when every workspace is
  # `remote_only`, and agy needs none of its own when it holds a service account.
  use Archeto.DataCase, async: false

  alias Archeto.Accounts.{ProviderAccount, ProviderCredential}
  alias Archeto.Doctor.Headless
  alias Archeto.Tasks.Workspace

  defp ws(placement),
    do: %{name: "w", config: %{"worker" => %{"placement" => placement}}}

  describe "remote_only?/1" do
    test "true only when there are workspaces and every one is remote_only" do
      assert Headless.remote_only?([ws("remote_only"), ws("remote_only")])
      refute Headless.remote_only?([])
      refute Headless.remote_only?([ws("remote_only"), ws("prefer_remote")])
      refute Headless.remote_only?([%{name: "x", config: %{}}])
    end
  end

  describe "agy_service_account?/0" do
    test "false with no credential, true once an active service_account credential exists" do
      refute Headless.agy_service_account?()

      account =
        Ash.create!(ProviderAccount, %{
          provider: :antigravity,
          slug: "sa-#{System.unique_integer([:positive])}"
        })

      Ash.create!(ProviderCredential, %{
        provider_account_id: account.id,
        kind: :service_account,
        env_var: "GOOGLE_APPLICATION_CREDENTIALS",
        fingerprint: "abc",
        secret: "{}"
      })

      assert Headless.agy_service_account?()
    end

    test "false when the antigravity account is parked (enabled: false)" do
      account =
        Ash.create!(ProviderAccount, %{
          provider: :antigravity,
          slug: "sa-off-#{System.unique_integer([:positive])}"
        })

      Ash.create!(ProviderCredential, %{
        provider_account_id: account.id,
        kind: :service_account,
        env_var: "GOOGLE_APPLICATION_CREDENTIALS",
        fingerprint: "abc",
        secret: "{}"
      })

      assert Headless.agy_service_account?()
      Archeto.Repo.query!("UPDATE provider_accounts SET enabled = false")
      refute Headless.agy_service_account?()
    end
  end

  describe "agy_cli_skipped?/1" do
    test "follows the :headless override, else the database" do
      assert Headless.agy_cli_skipped?(headless: true)
      refute Headless.agy_cli_skipped?(headless: false)
      refute Headless.agy_cli_skipped?([])

      Ash.create!(Workspace, %{
        name: "ro-#{System.unique_integer([:positive])}",
        config: %{"worker" => %{"placement" => "remote_only"}}
      })

      assert Headless.agy_cli_skipped?([])
    end
  end
end
