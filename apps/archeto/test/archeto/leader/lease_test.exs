defmodule Archeto.Leader.LeaseTest do
  # The lease row, flavour-agnostic: the SQL runs on SQLite and on Postgres
  # (the DB's own clock decides expiry on both). async: false so the lease
  # table is one shared sandbox transaction per test.
  use Archeto.DataCase, async: false

  alias Archeto.Leader.Lease

  setup do
    :ok = Lease.ensure_table!()
    {:ok, name: "test-lease-#{System.unique_integer([:positive])}"}
  end

  test "the first acquirer gets token 1; a second is refused while it is held", %{name: name} do
    assert {:ok, 1} = Lease.acquire(name, "a", 60_000)
    assert :held = Lease.acquire(name, "b", 60_000)
    assert %{holder: "a", token: 1} = Lease.current(name)
  end

  test "renewing keeps the token and extends the expiry", %{name: name} do
    {:ok, token} = Lease.acquire(name, "a", 1_000)
    before = Lease.current(name).expires_at_ms
    assert :ok = Lease.renew(name, "a", token, 60_000)
    assert Lease.current(name).expires_at_ms > before
    assert Lease.current(name).token == token
  end

  test "an expired lease is taken over with a higher fencing token", %{name: name} do
    {:ok, 1} = Lease.acquire(name, "a", 60_000)
    :ok = Lease.expire!(name)

    assert {:ok, 2} = Lease.acquire(name, "b", 60_000)
    assert %{holder: "b", token: 2} = Lease.current(name)
  end

  test "the old holder can neither renew nor re-acquire over the new one", %{name: name} do
    {:ok, token} = Lease.acquire(name, "a", 60_000)
    :ok = Lease.expire!(name)
    {:ok, _} = Lease.acquire(name, "b", 60_000)

    assert :lost = Lease.renew(name, "a", token, 60_000)
    assert :held = Lease.acquire(name, "a", 60_000)
    refute Lease.valid?(name, "a", token)
  end

  test "an expired lease cannot be renewed, even if nobody took it", %{name: name} do
    {:ok, token} = Lease.acquire(name, "a", 60_000)
    :ok = Lease.expire!(name)
    assert :lost = Lease.renew(name, "a", token, 60_000)
  end

  test "release frees the lease at once and the next holder's token is higher", %{name: name} do
    {:ok, token} = Lease.acquire(name, "a", 60_000)
    assert Lease.valid?(name, "a", token)
    assert :ok = Lease.release(name, "a", token)
    refute Lease.valid?(name, "a", token)
    assert {:ok, 2} = Lease.acquire(name, "b", 60_000)
  end

  test "release by a non-holder changes nothing", %{name: name} do
    {:ok, token} = Lease.acquire(name, "a", 60_000)
    assert :ok = Lease.release(name, "b", token)
    assert Lease.valid?(name, "a", token)
  end

  test "leases are independent per name", %{name: name} do
    assert {:ok, 1} = Lease.acquire(name, "a", 60_000)
    assert {:ok, 1} = Lease.acquire(name <> "-other", "b", 60_000)
  end
end
