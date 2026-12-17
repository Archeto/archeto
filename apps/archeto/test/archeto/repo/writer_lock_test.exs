defmodule Archeto.Repo.WriterLockTest do
  @moduledoc """
  PG-5 (bd-5isz7d): `Archeto.Repo.WriterLock`. The flavour-neutral half runs on
  both builds; the lock itself is Postgres's, observed from a second, unboxed
  connection (the sandbox would keep a transaction-scoped lock until the test
  ends).
  """
  use Archeto.DataCase, async: false

  alias Archeto.Repo
  alias Archeto.Repo.WriterLock
  alias Archeto.Test.Unboxed

  describe "key/1" do
    test "is a stable signed 64-bit integer per scope" do
      key = WriterLock.key({"rank", "ws-1"})

      assert key >= -0x8000000000000000 and key <= 0x7FFFFFFFFFFFFFFF
      assert WriterLock.key({"rank", "ws-1"}) == key
      assert WriterLock.key({:rank, "ws-1"}) == key
      assert WriterLock.key("rank:ws-1") == key
      refute WriterLock.key({"rank", "ws-2"}) == key
      refute WriterLock.key({"dependency_graph", "ws-1"}) == key
    end
  end

  describe "transaction/3" do
    test "returns what Repo.transaction/2 returns" do
      assert {:ok, :value} = WriterLock.transaction("wl-result", fn -> :value end)

      assert {:error, :nope} =
               WriterLock.transaction(["wl-a", "wl-b"], fn -> Repo.rollback(:nope) end)
    end

    # The advisory lock is Postgres's; SQLite has one writer.
    @tag :postgres_flavour
    test "holds each scope's lock until the transaction ends, and only that scope's" do
      scope = {"wl-held", System.unique_integer([:positive])}
      other = {"wl-other", System.unique_integer([:positive])}
      parent = self()

      holder =
        Task.async(fn ->
          Unboxed.run(fn ->
            WriterLock.transaction(scope, fn ->
              send(parent, :locked)

              receive do
                :release -> :released
              end
            end)
          end)
        end)

      assert_receive :locked, 5_000
      refute free?(scope)
      assert free?(other)

      send(holder.pid, :release)
      assert {:ok, :released} = Task.await(holder)
      assert free?(scope)
    end
  end

  describe "lock!/1" do
    # The advisory lock is Postgres's; SQLite has one writer.
    @tag :postgres_flavour
    test "outside a transaction takes nothing that outlives its statement" do
      scope = {"wl-loose", System.unique_integer([:positive])}

      assert :ok = Unboxed.run(fn -> WriterLock.lock!(scope) end)
      assert free?(scope)
    end
  end

  # Whether another connection could take `scope`'s lock right now. Its own
  # transaction, so a lock it does take ends with it.
  defp free?(scope) do
    Unboxed.run(fn ->
      {:ok, free?} =
        Repo.transaction(fn ->
          %{rows: [[free?]]} =
            Repo.query!("SELECT pg_try_advisory_xact_lock($1)", [WriterLock.key(scope)])

          free?
        end)

      free?
    end)
  end
end
