defmodule Wardmast.Release.UpdateCheckAppliedTest do
  # `applied_migrations/0` reads the real `schema_migrations` of the test
  # database, so it needs the SQL sandbox (the manifest tests in
  # `update_check_test.exs` inject the list instead).
  use Wardmast.DataCase, async: true

  alias Wardmast.Release.UpdateCheck

  test "reads this database's schema_migrations on either flavour" do
    applied = UpdateCheck.applied_migrations()

    assert is_list(applied)
    assert Wardmast.Migrations.Paths.baseline_version() in applied
  end
end
