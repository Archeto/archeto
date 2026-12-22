defmodule ArchetoWeb.EndpointConfigTest do
  use ExUnit.Case

  @db_env_vars ~w(
    DATABASE_PATH
    DATABASE_URL
    DATABASE_URL_REF
    WARDMAST_DB_HOST
    WARDMAST_DB_PORT
    WARDMAST_DB_USER
    WARDMAST_DB_PASSWORD
    WARDMAST_DB_PASSWORD_REF
    WARDMAST_DB_NAME
    WARDMAST_DB_SSLMODE
    WARDMAST_DB_SSL_CA_FILE
  )

  defp configure_db_env! do
    Enum.each(@db_env_vars, &System.delete_env/1)

    Archeto.Repo.Dialect.pick(%{
      postgres: fn ->
        System.put_env("DATABASE_URL", "postgres://postgres:postgres@localhost:5432/archeto_test")
      end,
      sqlite: fn -> :ok end
    }).()
  end

  setup do
    saved = for k <- @db_env_vars, do: {k, System.get_env(k)}
    configure_db_env!()

    on_exit(fn ->
      for {k, v} <- saved do
        if v, do: System.put_env(k, v), else: System.delete_env(k)
      end
    end)

    :ok
  end

  describe "config/runtime.exs in dev mode" do
    test "requires SECRET_KEY_BASE environment variable for dev config" do
      # Simulate loading dev config without SECRET_KEY_BASE set
      # The runtime config should raise an error when the env var is missing
      assert_raise RuntimeError, ~r/SECRET_KEY_BASE is missing/, fn ->
        # Clear the env var if it exists
        original_value = System.get_env("SECRET_KEY_BASE")
        System.delete_env("SECRET_KEY_BASE")

        try do
          # Attempt to load the config by re-evaluating the runtime block
          # This simulates what happens when the app starts in dev mode
          Config.Reader.read!("../../config/runtime.exs", env: :dev)
        after
          # Restore original value
          if original_value do
            System.put_env("SECRET_KEY_BASE", original_value)
          end
        end
      end
    end
  end

  # bd-1c4pg3: the dashboard's auth model is "a loopback peer is trusted;
  # there is no login" — default the bind address to loopback in prod/release,
  # with WARDMAST_BIND_ADDRESS as the explicit, operator-opted-in override.
  describe "config/runtime.exs bind address (prod)" do
    setup do
      previous = System.get_env("SECRET_KEY_BASE")
      System.put_env("SECRET_KEY_BASE", previous || "test-secret-key-base")

      on_exit(fn ->
        if previous,
          do: System.put_env("SECRET_KEY_BASE", previous),
          else: System.delete_env("SECRET_KEY_BASE")
      end)

      :ok
    end

    defp read_prod_http_ip do
      config = Config.Reader.read!("../../config/runtime.exs", env: :prod)
      get_in(config, [:archeto_web, ArchetoWeb.Endpoint, :http, :ip])
    end

    test "defaults to 127.0.0.1 when WARDMAST_BIND_ADDRESS is unset" do
      System.delete_env("WARDMAST_BIND_ADDRESS")
      assert read_prod_http_ip() == {127, 0, 0, 1}
    end

    test "WARDMAST_BIND_ADDRESS overrides the bind address" do
      System.put_env("WARDMAST_BIND_ADDRESS", "0.0.0.0")
      on_exit(fn -> System.delete_env("WARDMAST_BIND_ADDRESS") end)

      assert read_prod_http_ip() == {0, 0, 0, 0}
    end

    test "an invalid WARDMAST_BIND_ADDRESS raises a clear error" do
      System.put_env("WARDMAST_BIND_ADDRESS", "not-an-ip")
      on_exit(fn -> System.delete_env("WARDMAST_BIND_ADDRESS") end)

      assert_raise RuntimeError, ~r/WARDMAST_BIND_ADDRESS is not a valid IP address/, fn ->
        read_prod_http_ip()
      end
    end
  end

  describe "config/runtime.exs bind address (dev)" do
    setup do
      previous = System.get_env("SECRET_KEY_BASE")
      System.put_env("SECRET_KEY_BASE", previous || "test-secret-key-base")

      on_exit(fn ->
        if previous,
          do: System.put_env("SECRET_KEY_BASE", previous),
          else: System.delete_env("SECRET_KEY_BASE")
      end)
    end

    defp read_dev_http_ip do
      config = Config.Reader.read!("../../config/runtime.exs", env: :dev)
      get_in(config, [:archeto_web, ArchetoWeb.Endpoint, :http, :ip])
    end

    test "defaults to 127.0.0.1 when WARDMAST_BIND_ADDRESS is unset" do
      System.delete_env("WARDMAST_BIND_ADDRESS")
      assert read_dev_http_ip() == {127, 0, 0, 1}
    end

    test "WARDMAST_BIND_ADDRESS overrides the bind address" do
      System.put_env("WARDMAST_BIND_ADDRESS", "::1")
      on_exit(fn -> System.delete_env("WARDMAST_BIND_ADDRESS") end)

      assert read_dev_http_ip() == {0, 0, 0, 0, 0, 0, 0, 1}
    end
  end

  describe "pro waitlist config and ARCHETO_PRO_WAITLIST_URL override" do
    setup do
      previous = System.get_env("ARCHETO_PRO_WAITLIST_URL")
      secret = System.get_env("SECRET_KEY_BASE")
      System.put_env("SECRET_KEY_BASE", secret || "test-secret-key-base")

      on_exit(fn ->
        if previous,
          do: System.put_env("ARCHETO_PRO_WAITLIST_URL", previous),
          else: System.delete_env("ARCHETO_PRO_WAITLIST_URL")

        if secret,
          do: System.put_env("SECRET_KEY_BASE", secret),
          else: System.delete_env("SECRET_KEY_BASE")
      end)

      :ok
    end

    test "config/config.exs ships the published Tally waitlist URL by default" do
      config = Config.Reader.read!("../../config/config.exs", env: :prod)
      assert get_in(config, [:archeto, :pro_waitlist_url]) == "https://tally.so/r/0VMg0B"
    end

    test "runtime.exs leaves :pro_waitlist_url untouched when ARCHETO_PRO_WAITLIST_URL is unset" do
      System.delete_env("ARCHETO_PRO_WAITLIST_URL")
      config = Config.Reader.read!("../../config/runtime.exs", env: :prod)
      refute Keyword.has_key?(Keyword.get(config, :archeto, []), :pro_waitlist_url)
    end

    test "runtime.exs overrides :pro_waitlist_url when ARCHETO_PRO_WAITLIST_URL is set" do
      System.put_env("ARCHETO_PRO_WAITLIST_URL", "https://example.org/custom-waitlist")
      config = Config.Reader.read!("../../config/runtime.exs", env: :prod)

      assert get_in(config, [:archeto, :pro_waitlist_url]) ==
               "https://example.org/custom-waitlist"
    end

    test "runtime.exs clears :pro_waitlist_url to nil when ARCHETO_PRO_WAITLIST_URL is blank" do
      for blank <- ["", "   "] do
        System.put_env("ARCHETO_PRO_WAITLIST_URL", blank)
        config = Config.Reader.read!("../../config/runtime.exs", env: :prod)
        assert Keyword.fetch!(Keyword.fetch!(config, :archeto), :pro_waitlist_url) == nil
      end
    end
  end
end
