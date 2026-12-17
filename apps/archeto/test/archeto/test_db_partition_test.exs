defmodule Archeto.TestDbPartitionTest do
  use ExUnit.Case, async: true

  # config/test.exs requires config/support/test_db_partition.ex before this
  # suite starts, so Archeto.TestDbPartition is already loaded.

  test "suffix is deterministic for the same cwd" do
    assert Archeto.TestDbPartition.suffix("/tmp/worktree-a") ==
             Archeto.TestDbPartition.suffix("/tmp/worktree-a")
  end

  test "suffix differs across different cwds" do
    refute Archeto.TestDbPartition.suffix("/tmp/worktree-a") ==
             Archeto.TestDbPartition.suffix("/tmp/worktree-b")
  end
end
