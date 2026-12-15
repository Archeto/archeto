defmodule Wardmast.DbConfigTest do
  use ExUnit.Case, async: true

  alias Wardmast.DbConfig

  defp env(map), do: fn name -> Map.get(map, name) end

  defp ref_resolver(map) do
    fn ref ->
      case Map.fetch(map, ref) do
        {:ok, v} -> {:ok, v}
        :error -> {:error, :not_found}
      end
    end
  end

  defp pg(vars, opts \\ []) do
    DbConfig.resolve!(
      :postgres,
      Keyword.merge([env: env(vars), resolve_ref: ref_resolver(%{})], opts)
    )
  end

  defp sqlite(vars),
    do: DbConfig.resolve!(:sqlite, env: env(vars), default_path: "/data/a.sqlite3")

  describe "postgres: DATABASE_URL" do
    test "parses every part and defaults the pool to 10, ssl off" do
      cfg = pg(%{"DATABASE_URL" => "postgres://bob:s%40cret@db.example:6543/arb"})
      assert cfg[:hostname] == "db.example"
      assert cfg[:port] == 6543
      assert cfg[:username] == "bob"
      assert cfg[:password] == "s@cret"
      assert cfg[:database] == "arb"
      assert cfg[:ssl] == false
      assert cfg[:pool_size] == 10
      refute Keyword.has_key?(cfg, :url)
    end

    test "POOL_SIZE overrides the pool" do
      cfg = pg(%{"DATABASE_URL" => "postgres://u@h/d", "POOL_SIZE" => "25"})
      assert cfg[:pool_size] == 25
      assert cfg[:port] == 5432
    end

    test "sslmode in the URL query is honoured" do
      cfg = pg(%{"DATABASE_URL" => "postgresql://u@h/d?sslmode=require"})
      assert cfg[:ssl][:verify] == :verify_none
    end

    test "a non-postgres scheme is refused" do
      assert_raise ArgumentError, ~r/DATABASE_URL/, fn ->
        pg(%{"DATABASE_URL" => "mysql://u@h/d"})
      end
    end
  end

  describe "postgres: DATABASE_URL_REF" do
    test "the ref wins over an inline URL" do
      cfg =
        pg(%{"DATABASE_URL" => "postgres://u@inline/d", "DATABASE_URL_REF" => "file:/x"},
          resolve_ref: ref_resolver(%{"file:/x" => "postgres://u:p@fromref/d2"})
        )

      assert cfg[:hostname] == "fromref"
      assert cfg[:database] == "d2"
    end

    test "an unresolvable ref raises naming the variable, not a value" do
      err =
        assert_raise ArgumentError, fn ->
          pg(%{"DATABASE_URL_REF" => "file:/missing"})
        end

      assert err.message =~ "DATABASE_URL_REF"
    end
  end

  describe "postgres: parts" do
    @parts %{
      "WARDMAST_DB_HOST" => "pg.internal",
      "WARDMAST_DB_PORT" => "5433",
      "WARDMAST_DB_USER" => "arb",
      "WARDMAST_DB_PASSWORD" => "pw",
      "WARDMAST_DB_NAME" => "wardmast"
    }

    test "inline password" do
      cfg = pg(@parts)

      assert {cfg[:hostname], cfg[:port], cfg[:username], cfg[:password], cfg[:database]} ==
               {"pg.internal", 5433, "arb", "pw", "wardmast"}
    end

    test "PASSWORD_REF wins over inline" do
      vars = Map.put(@parts, "WARDMAST_DB_PASSWORD_REF", "file:/pw")
      cfg = pg(vars, resolve_ref: ref_resolver(%{"file:/pw" => "from-ref"}))
      assert cfg[:password] == "from-ref"
    end

    test "host and name are required" do
      assert_raise ArgumentError, ~r/WARDMAST_DB_HOST/, fn ->
        pg(%{"WARDMAST_DB_NAME" => "x"})
      end

      assert_raise ArgumentError, ~r/WARDMAST_DB_NAME/, fn ->
        pg(%{"WARDMAST_DB_HOST" => "x"})
      end
    end

    test "sslmode disable" do
      assert pg(Map.put(@parts, "WARDMAST_DB_SSLMODE", "disable"))[:ssl] == false
    end

    test "sslmode require does not verify" do
      assert pg(Map.put(@parts, "WARDMAST_DB_SSLMODE", "require"))[:ssl][:verify] == :verify_none
    end

    test "sslmode verify-ca verifies the chain with the CA file, not the hostname" do
      vars =
        Map.merge(@parts, %{
          "WARDMAST_DB_SSLMODE" => "verify-ca",
          "WARDMAST_DB_SSL_CA_FILE" => "/ca.pem"
        })

      ssl = pg(vars)[:ssl]
      assert ssl[:verify] == :verify_peer
      assert ssl[:cacertfile] == ~c"/ca.pem"
      assert ssl[:customize_hostname_check][:match_fun].(1, 2)
    end

    test "sslmode verify-full verifies the hostname too" do
      vars =
        Map.merge(@parts, %{
          "WARDMAST_DB_SSLMODE" => "verify-full",
          "WARDMAST_DB_SSL_CA_FILE" => "/ca.pem"
        })

      ssl = pg(vars)[:ssl]
      assert ssl[:verify] == :verify_peer
      assert ssl[:cacertfile] == ~c"/ca.pem"
      assert ssl[:server_name_indication] == ~c"pg.internal"
    end

    test "verify modes without a CA file fall back to the system trust store" do
      ssl = pg(Map.put(@parts, "WARDMAST_DB_SSLMODE", "verify-full"))[:ssl]
      assert is_list(ssl[:cacerts])
    end

    test "an unknown sslmode is refused" do
      assert_raise ArgumentError, ~r/WARDMAST_DB_SSLMODE/, fn ->
        pg(Map.put(@parts, "WARDMAST_DB_SSLMODE", "prefer"))
      end
    end
  end

  describe "refusals" do
    test "two families name the variables" do
      err =
        assert_raise ArgumentError, fn ->
          pg(%{"DATABASE_URL" => "postgres://u@h/d", "WARDMAST_DB_HOST" => "h"})
        end

      assert err.message =~ "DATABASE_URL"
      assert err.message =~ "WARDMAST_DB_HOST"

      err =
        assert_raise ArgumentError, fn ->
          pg(%{"DATABASE_URL_REF" => "file:/x", "DATABASE_PATH" => "/p"})
        end

      assert err.message =~ "DATABASE_URL_REF" and err.message =~ "DATABASE_PATH"
    end

    test "postgres flavour with only DATABASE_PATH" do
      assert_raise ArgumentError, ~r/postgres.*DATABASE_PATH|DATABASE_PATH.*postgres/is, fn ->
        pg(%{"DATABASE_PATH" => "/p"})
      end
    end

    test "postgres flavour with nothing configured" do
      assert_raise ArgumentError, ~r/DATABASE_URL/, fn -> pg(%{}) end
    end

    test "sqlite flavour with a URL or parts" do
      assert_raise ArgumentError, ~r/DATABASE_URL/, fn ->
        sqlite(%{"DATABASE_URL" => "postgres://u@h/d"})
      end

      assert_raise ArgumentError, ~r/WARDMAST_DB_HOST/, fn ->
        sqlite(%{"WARDMAST_DB_HOST" => "h"})
      end

      assert_raise ArgumentError, ~r/DATABASE_URL_REF/, fn ->
        sqlite(%{"DATABASE_URL_REF" => "file:/x"})
      end
    end

    test "WARDMAST_DB_KEY (or _REF) with postgres" do
      for k <- ["WARDMAST_DB_KEY", "WARDMAST_DB_KEY_REF"] do
        assert_raise ArgumentError, ~r/#{k}/, fn ->
          pg(%{"DATABASE_URL" => "postgres://u@h/d", k => "x"})
        end
      end
    end
  end

  describe "sqlite" do
    test "DATABASE_PATH wins, default otherwise, pool 5" do
      assert sqlite(%{"DATABASE_PATH" => "/x.db"})[:database] == "/x.db"
      assert sqlite(%{})[:database] == "/data/a.sqlite3"
      assert sqlite(%{})[:pool_size] == 5
      assert sqlite(%{"POOL_SIZE" => "3"})[:pool_size] == 3
    end

    test "a bad POOL_SIZE is refused" do
      assert_raise ArgumentError, ~r/POOL_SIZE/, fn -> sqlite(%{"POOL_SIZE" => "abc"}) end
    end
  end

  describe "describe/1 (doctor)" do
    test "postgres shows host and database, never the password or a URI" do
      cfg = pg(%{"DATABASE_URL" => "postgres://bob:topsecret@db.example/arb?sslmode=require"})
      d = DbConfig.describe(cfg)
      assert d.host == "db.example"
      assert d.database == "arb"
      assert d.sslmode == "require"
      refute inspect(d) =~ "topsecret"
      refute inspect(d) =~ "postgres://"
    end

    test "sqlite shows the path" do
      assert %{flavour: :sqlite, path: "/x.db"} = DbConfig.describe(database: "/x.db")
    end
  end
end
