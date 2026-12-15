defmodule Wardmast.Repo.DialectTest do
  # Runs on both storage flavours: the pure translators take the flavour as an
  # argument so each is checked on both, and the `query!/2` tests hit whichever
  # database the build is on.
  use Wardmast.DataCase, async: true

  alias Wardmast.Repo
  alias Wardmast.Repo.Dialect

  describe "translate/3 on :sqlite" do
    test "leaves the SQL alone and fixes DateTime params to the stored width" do
      at = ~U[2026-12-15 10:00:00Z]

      assert {"SELECT ?1, ?2", ["x", "2026-12-15T10:00:00.000000Z"]} ==
               Dialect.translate("SELECT ?1, ?2", ["x", at], :sqlite)
    end
  end

  describe "translate/3 on :postgres" do
    test "numbers bare and numbered placeholders" do
      assert {"a = $1 AND b = $2 AND c = $1", ["x", "y"]} ==
               Dialect.translate("a = ?1 AND b = ?2 AND c = ?1", ["x", "y"], :postgres)

      assert {"a = $1 AND b = $2", ["x", "y"]} ==
               Dialect.translate("a = ? AND b = ?", ["x", "y"], :postgres)
    end

    test "binds a DateTime as the naive timestamp the column holds" do
      assert {"t >= $1", [~N[2026-12-15 10:00:00.250000]]} ==
               Dialect.translate("t >= ?", [~U[2026-12-15 10:00:00.250000Z]], :postgres)
    end
  end

  describe "normalize_value/2" do
    test "Postgres timestamps and decimals come back as SQLite's text and numbers" do
      assert "2026-12-15T10:00:00.250000Z" ==
               Dialect.normalize_value(~N[2026-12-15 10:00:00.250000], :postgres)

      assert 12 == Dialect.normalize_value(Decimal.new("12"), :postgres)
      assert 1.5 == Dialect.normalize_value(Decimal.new("1.5"), :postgres)
      assert "x" == Dialect.normalize_value("x", :postgres)
      assert nil == Dialect.normalize_value(nil, :postgres)
    end
  end

  describe "uuid/1" do
    test "round-trips through the flavour's own binding" do
      id = Ecto.UUID.generate()
      assert Dialect.uuid(nil) == nil
      assert Dialect.uuid("not-a-uuid") in ["not-a-uuid", nil]
      bound = Dialect.uuid(id)
      assert bound == id or bound == Ecto.UUID.dump!(id)
    end
  end

  describe "week_bucket/1" do
    test "is the Monday of the week, as YYYY-MM-DD text, on this flavour" do
      sql = "SELECT #{Dialect.week_bucket("?1")}"

      # 2026-12-13 is a Sunday: its week began Monday 2026-12-07.
      for {at, monday} <- [
            {~U[2026-12-13 23:59:59.999999Z], "2026-12-07"},
            {~U[2026-12-14 00:00:00.000000Z], "2026-12-14"},
            {~U[2026-12-16 12:00:00.000000Z], "2026-12-14"}
          ] do
        assert [[^monday]] = Dialect.query!(sql, [at]).rows
      end
    end
  end

  describe "query!/2 and rows!/2" do
    test "runs one SQLite-style statement and returns normalised maps" do
      assert [%{"a" => 1, "b" => "x"}] =
               Dialect.rows!("SELECT CAST(?1 AS INTEGER) AS a, CAST(?2 AS TEXT) AS b", [1, "x"])
    end

    test "a SUM over integers is an integer, not a Decimal" do
      assert [[6]] =
               Dialect.query!(
                 "SELECT CAST(SUM(v) AS BIGINT) FROM (SELECT 1 AS v UNION ALL SELECT 2 AS v UNION ALL SELECT 3 AS v) x",
                 []
               ).rows
    end

    test "placeholders/1 builds a numbered list" do
      assert "?1, ?2, ?3" == Dialect.placeholders(3)
      assert "?3, ?4" == Dialect.placeholders(2, 2)
    end
  end

  describe "ordering and LIKE" do
    test "insertion_order/2 and like_operator/0 name this flavour's spelling" do
      assert Dialect.insertion_order_sql("r", "id") in ["r.rowid", "r.id"]
      assert Dialect.like_operator() in ["LIKE", "ILIKE"]
      assert Repo.adapter_flavour() in [:sqlite, :postgres]
    end

    test "the case-insensitive operator matches across case on both flavours" do
      sql = "SELECT 1 WHERE ?1 #{Dialect.like_operator()} ?2"
      assert [[1]] = Dialect.query!(sql, ["Hello World", "%hello%"]).rows
    end
  end
end
