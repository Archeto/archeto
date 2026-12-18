defmodule Archeto.Nodes.HomeBundles.ExpirerTest do
  @moduledoc """
  K8S-12: the timer that expires a closed (or deleted) ticket's home-clone bundles
  (`Archeto.Nodes.HomeBundles.Expirer`): on the primary only, and only while
  mirroring is on.
  """
  use Archeto.DataCase, async: false

  import Archeto.Test.HomeBundleFixture, only: [enable!: 1, enable!: 2, store: 1]

  alias Archeto.Nodes.HomeBundles
  alias Archeto.Nodes.HomeBundles.Expirer
  alias Archeto.ObjectStore

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    config = store(Path.join(tmp, "objects"))
    enable!(config)

    # A ticket this database has never had: its bundles go at once.
    key = HomeBundles.run_prefix("hb/repo", "bd-gone01", "run-1") <> "manifest.json"
    :ok = ObjectStore.put(key, "{}", config: config)

    %{config: config, key: key}
  end

  defp keys(config) do
    {:ok, entries} = ObjectStore.list("bundles/", config: config)
    Enum.map(entries, & &1.key)
  end

  defp expirer!(opts) do
    opts = Keyword.merge([name: nil, interval_ms: :timer.hours(1)], opts)
    start_supervised!(Supervisor.child_spec({Expirer, opts}, id: make_ref()))
  end

  test "expire_now/1 expires a deleted ticket's bundles", c do
    pid = expirer!(enabled: false)

    assert {:ok, ["bd-gone01"]} = Expirer.expire_now(pid)
    assert keys(c.config) == []
  end

  test "a tick expires on the primary, and leaves the store alone elsewhere", c do
    standby = expirer!(enabled: true, primary?: fn -> false end)
    send(standby, :expire)
    _ = :sys.get_state(standby)
    assert keys(c.config) == [c.key]

    primary = expirer!(enabled: true, primary?: fn -> true end)
    send(primary, :expire)
    _ = :sys.get_state(primary)
    assert keys(c.config) == []
  end

  test "with mirroring off it lists and deletes nothing", c do
    enable!(c.config, enabled: false)
    pid = expirer!(enabled: true, primary?: fn -> true end)

    assert {:ok, :disabled} = Expirer.expire_now(pid)
    send(pid, :expire)
    _ = :sys.get_state(pid)
    assert keys(c.config) == [c.key]
  end
end
