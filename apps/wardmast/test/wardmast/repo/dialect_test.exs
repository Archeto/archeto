defmodule Wardmast.Repo.DialectTest do
  use Wardmast.DataCase, async: true

  alias Wardmast.Repo.Dialect

  @uuid "0192a9d2-7c3b-7a52-9d3e-2f4b6c8d0e1f"

  describe "translate/3 (pure)" do
    test "SQLite keeps the statement and parameters as written" do
      assert {"SELECT ?1, ?", [1, 2]} = Dialect.translate("SELECT ?1, ?", [1, 2], :sqlite)
    end

    test "Postgres turns numbered placeholders into $N, reuse included" do
      assert {"UPDATE t SET a = $1 WHERE b = $2 AND c = $1", [1, 2]} ==
               Dialect.translate("UPDATE t SET a = ?1 WHERE b = ?2 AND c = ?1", [1, 2], :postgres)
    end

    test "Postgres numbers bare ? in order" do
      assert {"SELECT $1, $2, $3", [1, 2, 3]} ==
               Dialect.translate("SELECT ?, ?, ?", [1, 2, 3], :postgres)
    end

    test "a ? inside a string literal is left alone" do
      assert {"SELECT '?' || $1", ["x"]} ==
               Dialect.translate("SELECT '?' || ?1", ["x"], :postgres)

      assert {"SELECT 'it''s ?' || $1", ["x"]} ==
               Dialect.translate("SELECT 'it''s ?' || ?1", ["x"], :postgres)
    end

    test "Postgres turns a DateTime parameter into a NaiveDateTime" do
      at = ~U[2026-10-01 12:00:00.123456Z]

      assert {_, [~N[2026-10-01 12:00:00.123456]]} =
               Dialect.translate("SELECT ?1", [at], :postgres)
    end
  end

  describe "parameter and result coercion" do
    test "uuid/1 dumps a uuid string on Postgres and keeps it on SQLite" do
      expected = Dialect.pick(%{sqlite: @uuid, postgres: Ecto.UUID.dump!(@uuid)})
      assert Dialect.uuid(@uuid) == expected
    end

    test "uuid/1 passes an already-dumped 16-byte binary through, and nil" do
      bin = Ecto.UUID.dump!(@uuid)
      assert Dialect.uuid(bin) == Dialect.pick(%{sqlite: bin, postgres: bin})
      assert Dialect.uuid(nil) == nil
    end

    test "load_uuid/1 returns the string form of whatever the flavour read back" do
      raw = Dialect.pick(%{sqlite: @uuid, postgres: Ecto.UUID.dump!(@uuid)})
      assert Dialect.load_uuid(raw) == @uuid
      assert Dialect.load_uuid(nil) == nil
    end

    test "datetime/1 is what a timestamp column takes on this flavour" do
      at = ~U[2026-10-01 12:00:00.000000Z]

      assert Dialect.datetime(at) ==
               Dialect.pick(%{
                 sqlite: "2026-10-01T12:00:00.000000Z",
                 postgres: ~N[2026-10-01 12:00:00.000000]
               })
    end

    test "timestamp/1 keeps a DateTime on SQLite, a NaiveDateTime on Postgres, nil as nil" do
      at = ~U[2026-10-01 12:00:00.123456Z]

      assert Dialect.timestamp(at) ==
               Dialect.pick(%{sqlite: at, postgres: ~N[2026-10-01 12:00:00.123456]})

      assert Dialect.timestamp(nil) == nil
    end
  end

  describe "ensure_sqlite!/2" do
    test "lets SQLite-only code run on SQLite" do
      assert Dialect.ensure_sqlite!("Some.Backfill", :sqlite) == :ok
    end

    test "refuses, naming the code and the flavour, on Postgres" do
      assert_raise ArgumentError,
                   ~r/Some.Backfill is SQLite-only.*refusing to run it on postgres/,
                   fn ->
                     Dialect.ensure_sqlite!("Some.Backfill", :postgres)
                   end
    end
  end

  describe "query!/2" do
    test "runs SQLite-style placeholders on whichever flavour this is" do
      assert %{rows: [[3]]} = Dialect.query!("SELECT ?1 + ?2", [1, 2])
    end
  end
end
