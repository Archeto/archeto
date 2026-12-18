defmodule Archeto.Migrations.RekeyModuleKeyedSystemAlertsTest do
  @moduledoc """
  The migration that re-keys active `credential_expired` alerts raised under
  `inspect(module)` to the stable adapter name, and clears other stale ones.
  """
  use Archeto.DataCase, async: false

  alias Archeto.Alerts
  alias Archeto.Alerts.SystemAlert
  alias Archeto.Repo

  @migration "priv/repo/migrations_common/*_rekey_module_keyed_system_alerts.exs"

  setup_all do
    [file] = Path.wildcard(Path.join(File.cwd!(), @migration))
    [{migration, _}] = Code.require_file(file)
    {:ok, migration: migration}
  end

  defp raise!(kind, key),
    do: Alerts.raise_alert(%{kind: kind, key: key, workspace_id: "ws", subject: "s", detail: "d"})

  test "re-keys a seeded Arbiter.Agents.Gemini:usage_poll alert", %{migration: migration} do
    {:ok, _} = raise!(:credential_expired, "Arbiter.Agents.Gemini:usage_poll")
    {:ok, _} = raise!(:credential_expired, "claude:periodic_probe")

    assert %{rekeyed: 1, cleared: 0} = migration.backfill(Repo)

    assert ["claude:periodic_probe", "gemini:usage_poll"] ==
             Alerts.active(kind: :credential_expired) |> Enum.map(& &1.key) |> Enum.sort()
  end

  test "clears a stale row when the stable key is already active", %{migration: migration} do
    {:ok, _} = raise!(:credential_expired, "Ward" <> "mast.Agents.Gemini:usage_poll")
    {:ok, _} = raise!(:credential_expired, "gemini:usage_poll")

    assert %{rekeyed: 0, cleared: 1} = migration.backfill(Repo)
    assert ["gemini:usage_poll"] == Alerts.active() |> Enum.map(& &1.key)
  end

  test "clears other kinds keyed by a module name, with a note", %{migration: migration} do
    {:ok, alert} = raise!(:quota_poll_failing, "Arbiter.Something:x")

    assert %{cleared: 1} = migration.backfill(Repo)
    assert Alerts.active() == []

    cleared = Ash.get!(SystemAlert, alert.id)
    assert cleared.cleared_at
    assert cleared.detail =~ "cleared by migration"
  end
end
