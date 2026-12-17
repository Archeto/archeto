defmodule Archeto.Quota.QuotaSnapshotTest do
  use Archeto.DataCase, async: false

  alias Archeto.Quota.QuotaSnapshot

  test ":record stores integer utilization and ceiling as floats" do
    ws =
      Ash.create!(Archeto.Tasks.Workspace, %{
        name: "qs-#{System.unique_integer([:positive])}",
        prefix: "qs"
      })

    {:ok, account_id} = Archeto.Accounts.Resolver.ensure_account_id(ws.id, "claude")

    snap =
      Ash.create!(QuotaSnapshot, %{
        provider_account_id: account_id,
        provider: "claude",
        window: "5h",
        utilization: 0,
        ceiling: 1,
        captured_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    assert snap.utilization === 0.0
    assert snap.ceiling === 1.0
  end
end
