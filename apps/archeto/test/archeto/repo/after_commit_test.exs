defmodule Archeto.Repo.AfterCommitTest do
  @moduledoc """
  PG-5 (bd-5isz7d): `Archeto.Repo.after_commit/1` — run after the outermost
  commit, in order, once; never after a rollback or a raise. Untagged: the
  `transact/2` override is the same on both flavours.
  """
  use Archeto.DataCase, async: true

  import ExUnit.CaptureLog

  alias Archeto.Repo

  defp note(tag), do: fn -> send(self(), {:ran, tag}) end

  test "runs at once outside a transaction" do
    assert :ok = Repo.after_commit(note(:now))
    assert_received {:ran, :now}
  end

  test "waits for the commit, then runs every callback in registration order" do
    assert {:ok, :value} =
             Repo.transaction(fn ->
               Repo.after_commit(note(1))
               Repo.after_commit(note(2))
               refute_received {:ran, _}
               :value
             end)

    assert drain() == [{:ran, 1}, {:ran, 2}]
  end

  test "a nested transaction's commit is not the commit" do
    assert {:ok, _} =
             Repo.transaction(fn ->
               assert {:ok, _} = Repo.transaction(fn -> Repo.after_commit(note(:inner)) end)
               refute_received {:ran, :inner}
             end)

    assert_received {:ran, :inner}
    refute_received {:ran, :inner}
  end

  test "a rollback drops the callbacks" do
    assert {:error, :nope} =
             Repo.transaction(fn ->
               Repo.after_commit(note(:dropped))
               Repo.rollback(:nope)
             end)

    refute_received {:ran, :dropped}

    # ...and they do not resurface after the next commit.
    assert {:ok, _} = Repo.transaction(fn -> Repo.after_commit(note(:next)) end)
    assert drain() == [{:ran, :next}]
  end

  test "a raise out of the transaction drops the callbacks and still raises" do
    assert_raise RuntimeError, "boom", fn ->
      Repo.transaction(fn ->
        Repo.after_commit(note(:dropped))
        raise "boom"
      end)
    end

    refute_received {:ran, :dropped}
  end

  test "a raising callback is logged, and neither the result nor the next callback suffers" do
    log =
      capture_log(fn ->
        assert {:ok, :kept} =
                 Repo.transaction(fn ->
                   Repo.after_commit(fn -> raise "callback blew up" end)
                   Repo.after_commit(note(:after))
                   :kept
                 end)
      end)

    assert log =~ "callback blew up"
    assert_received {:ran, :after}
  end

  test "an Ecto.Multi transaction counts too" do
    multi =
      Ecto.Multi.run(Ecto.Multi.new(), :step, fn _repo, _ ->
        Repo.after_commit(note(:multi))
        {:ok, :done}
      end)

    assert {:ok, %{step: :done}} = Repo.transaction(multi)
    assert_received {:ran, :multi}

    failing =
      Ecto.Multi.run(Ecto.Multi.new(), :step, fn _repo, _ ->
        Repo.after_commit(note(:multi_failed))
        {:error, :nope}
      end)

    assert {:error, :step, :nope, _} = Repo.transaction(failing)
    refute_received {:ran, :multi_failed}
  end

  defp drain do
    receive do
      {:ran, _} = msg -> [msg | drain()]
    after
      0 -> []
    end
  end
end
