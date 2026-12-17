defmodule ArchetoCliTest do
  use ExUnit.Case, async: true

  test "module is defined" do
    Code.ensure_loaded!(ArchetoCli)
    assert is_atom(ArchetoCli)
  end
end
