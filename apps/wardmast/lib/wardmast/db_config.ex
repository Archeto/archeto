defmodule Wardmast.DbConfig do
  @moduledoc """
  Runtime database configuration (PG-2), the one place that turns the
  environment into `Wardmast.Repo` options for the build's storage flavour.

  Exactly one *source family* may be set:

    * URL: `DATABASE_URL` or `DATABASE_URL_REF` (a pointer wins, see
      `Wardmast.SecretRefs.External`), Postgres only;
    * parts: `WARDMAST_DB_HOST`, `_PORT`, `_USER`, `_PASSWORD` or
      `_PASSWORD_REF`, `_NAME`, `_SSLMODE` (`disable`, `require`, `verify-ca`,
      `verify-full`), `_SSL_CA_FILE`, Postgres only;
    * `DATABASE_PATH`, SQLite only (and the SQLite default).

  More than one family fails the boot naming the variables set. A flavour/source
  mismatch (Postgres with only `DATABASE_PATH` or nothing, SQLite with a URL or
  parts, `WARDMAST_DB_KEY[_REF]` with Postgres, which has no SQLCipher) is
  refused with a message saying what to change. `POOL_SIZE` sizes the pool
  (default 10 on Postgres, 5 on SQLite). The SSL mode defaults to `disable`.

  `describe/1` is the redacted view `arb doctor` shows: host, port, database,
  user and SSL mode, never the password or the URI.
  """

  alias Wardmast.SecretRefs.External

  @url_vars ["DATABASE_URL", "DATABASE_URL_REF"]
  @part_vars ~w(WARDMAST_DB_HOST WARDMAST_DB_PORT WARDMAST_DB_USER WARDMAST_DB_PASSWORD
                WARDMAST_DB_PASSWORD_REF WARDMAST_DB_NAME WARDMAST_DB_SSLMODE
                WARDMAST_DB_SSL_CA_FILE)
  @path_vars ["DATABASE_PATH"]
  @key_vars ["WARDMAST_DB_KEY", "WARDMAST_DB_KEY_REF"]
  @sslmodes ~w(disable require verify-ca verify-full)

  @doc """
  Repo options for `flavour` from the environment. Raises `ArgumentError` on a
  bad configuration.

  Options (for tests): `:env` (`name -> value | nil`), `:resolve_ref`
  (`ref -> {:ok, value} | {:error, reason}`), `:default_path` (SQLite default
  database path, a string or zero-arity function).
  """
  @spec resolve!(:postgres | :sqlite, keyword()) :: keyword()
  def resolve!(flavour, opts \\ []) when flavour in [:postgres, :sqlite] do
    env = Keyword.get(opts, :env, &System.get_env/1)
    set = fn names -> Enum.filter(names, &present?(env.(&1))) end

    url = set.(@url_vars)
    parts = set.(@part_vars)
    path = set.(@path_vars)

    families = Enum.reject([url, parts, path], &(&1 == []))

    if length(families) > 1 do
      raise ArgumentError,
            "Database configuration: more than one source is set (#{Enum.join(url ++ parts ++ path, ", ")}). " <>
              "Set exactly one of DATABASE_URL[_REF], the WARDMAST_DB_* parts, or DATABASE_PATH."
    end

    pool = pool_size!(env, if(flavour == :postgres, do: 10, else: 5))

    case flavour do
      :postgres -> postgres!(env, opts, url, parts, path, set, pool)
      :sqlite -> sqlite!(env, opts, url ++ parts, path, pool)
    end
  end

  defp sqlite!(_env, _opts, wrong, _path, _pool) when wrong != [] do
    raise ArgumentError,
          "Database configuration: this is the SQLite build but #{Enum.join(wrong, ", ")} is set. " <>
            "Unset it and use DATABASE_PATH, or run a Postgres build (WARDMAST_DB_ADAPTER=postgres)."
  end

  defp sqlite!(env, opts, _wrong, _path, pool) do
    default = Keyword.get(opts, :default_path)
    default = if is_function(default, 0), do: default.(), else: default

    database = if present?(env.("DATABASE_PATH")), do: env.("DATABASE_PATH"), else: default
    [database: database, pool_size: pool]
  end

  defp postgres!(env, opts, url, parts, path, set, pool) do
    case set.(@key_vars) do
      [] ->
        :ok

      keys ->
        raise ArgumentError,
              "Database configuration: #{Enum.join(keys, ", ")} is set but the Postgres flavour " <>
                "has no SQLCipher file encryption. Unset it; encrypt at the Postgres/volume layer."
    end

    cond do
      url != [] ->
        url_config!(resolve_url!(env, opts))

      parts != [] ->
        parts_config!(env, opts)

      path != [] ->
        raise ArgumentError,
              "Database configuration: this is the Postgres build but only DATABASE_PATH is set " <>
                "(a SQLite path). Set DATABASE_URL[_REF] or the WARDMAST_DB_* parts."

      true ->
        raise ArgumentError,
              "Database configuration: this is the Postgres build but no database is configured. " <>
                "Set DATABASE_URL (or DATABASE_URL_REF) or WARDMAST_DB_HOST/WARDMAST_DB_NAME."
    end
    |> Keyword.put(:pool_size, pool)
  end

  # -- URL ---------------------------------------------------------------------

  defp resolve_url!(env, opts) do
    if present?(env.("DATABASE_URL_REF")) do
      ref = String.trim(env.("DATABASE_URL_REF"))
      resolve_ref!("DATABASE_URL_REF", ref, opts)
    else
      env.("DATABASE_URL")
    end
  end

  defp url_config!(url) do
    uri = URI.parse(String.trim(url))
    validate_url_scheme!(uri)

    {user, password} = parse_userinfo(uri.userinfo)
    query = URI.decode_query(uri.query || "")
    database = url_database!(uri)
    mode = Map.get(query, "sslmode", "disable")

    [
      hostname: uri.host,
      port: uri.port || 5432,
      username: user,
      password: password,
      database: database,
      ssl: ssl!("sslmode in DATABASE_URL", mode, uri.host, query["sslrootcert"])
    ]
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
  end

  defp validate_url_scheme!(uri) do
    unless uri.scheme in ["postgres", "postgresql"] and is_binary(uri.host) and uri.host != "" do
      raise ArgumentError,
            "DATABASE_URL must be a postgres:// or postgresql:// URL with a host " <>
              "(the value is not shown)."
    end
  end

  defp parse_userinfo(nil), do: {nil, nil}

  defp parse_userinfo(info) do
    case String.split(info, ":", parts: 2) do
      [u] -> {URI.decode(u), nil}
      [u, p] -> {URI.decode(u), URI.decode(p)}
    end
  end

  defp url_database!(uri) do
    database = (uri.path || "") |> String.trim_leading("/") |> URI.decode()

    if database == "" do
      raise ArgumentError, "DATABASE_URL must name a database (postgres://host/<database>)."
    end

    database
  end

  # -- parts -------------------------------------------------------------------

  defp parts_config!(env, opts) do
    host = required!(env, "WARDMAST_DB_HOST")
    name = required!(env, "WARDMAST_DB_NAME")
    password = parts_password(env, opts)
    port = parts_port!(env.("WARDMAST_DB_PORT"))

    mode =
      if present?(env.("WARDMAST_DB_SSLMODE")), do: env.("WARDMAST_DB_SSLMODE"), else: "disable"

    ca = if present?(env.("WARDMAST_DB_SSL_CA_FILE")), do: env.("WARDMAST_DB_SSL_CA_FILE")

    [
      hostname: host,
      port: port,
      username: env.("WARDMAST_DB_USER"),
      password: password,
      database: name,
      ssl: ssl!("WARDMAST_DB_SSLMODE", mode, host, ca)
    ]
    |> Enum.reject(fn {_, v} -> is_nil(v) or v == "" end)
  end

  defp parts_password(env, opts) do
    if present?(env.("WARDMAST_DB_PASSWORD_REF")) do
      ref = String.trim(env.("WARDMAST_DB_PASSWORD_REF"))
      resolve_ref!("WARDMAST_DB_PASSWORD_REF", ref, opts)
    else
      env.("WARDMAST_DB_PASSWORD")
    end
  end

  defp parts_port!(v) when v in [nil, ""], do: 5432

  defp parts_port!(v) do
    case Integer.parse(v) do
      {n, ""} when n in 1..65_535 -> n
      _ -> raise ArgumentError, "WARDMAST_DB_PORT must be a port number (1-65535)."
    end
  end

  defp required!(env, name) do
    case env.(name) do
      v when is_binary(v) and v != "" ->
        v

      _ ->
        raise ArgumentError,
              "Database configuration: #{name} is required with the WARDMAST_DB_* parts."
    end
  end

  # -- SSL ---------------------------------------------------------------------

  defp ssl!(_label, "disable", _host, _ca), do: false
  defp ssl!(_label, "require", _host, _ca), do: [verify: :verify_none]

  defp ssl!(_label, "verify-ca", _host, ca) do
    [
      verify: :verify_peer,
      customize_hostname_check: [match_fun: fn _, _ -> true end]
    ] ++ trust(ca)
  end

  defp ssl!(_label, "verify-full", host, ca) do
    [
      verify: :verify_peer,
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ] ++ trust(ca)
  end

  defp ssl!(label, other, _host, _ca) do
    raise ArgumentError,
          "#{label}: unknown SSL mode #{inspect(other)}; use one of #{Enum.join(@sslmodes, ", ")}."
  end

  defp trust(ca) when is_binary(ca) and ca != "", do: [cacertfile: String.to_charlist(ca)]
  defp trust(_), do: [cacerts: :public_key.cacerts_get()]

  # -- helpers -----------------------------------------------------------------

  defp pool_size!(env, default) do
    case env.("POOL_SIZE") do
      v when v in [nil, ""] ->
        default

      v ->
        case Integer.parse(v) do
          {n, ""} when n >= 1 -> n
          _ -> raise ArgumentError, "POOL_SIZE must be a positive integer, got #{inspect(v)}."
        end
    end
  end

  defp resolve_ref!(var, ref, opts) do
    resolver = Keyword.get(opts, :resolve_ref, &External.resolve/1)

    case resolver.(ref) do
      {:ok, value} when is_binary(value) and value != "" ->
        value

      {:ok, _} ->
        raise ArgumentError, "#{var}=#{ref} resolved to an empty value."

      {:error, reason} ->
        raise ArgumentError, "#{var}=#{ref} could not be resolved: #{describe_ref_error(reason)}"
    end
  end

  defp describe_ref_error(reason) do
    External.describe_error(reason)
  rescue
    _ -> inspect(reason)
  end

  defp present?(v), do: is_binary(v) and String.trim(v) != ""

  # -- doctor ------------------------------------------------------------------

  @doc """
  The redacted description of a resolved repo config for `arb doctor`: never
  the password or the URI.
  """
  @spec describe(keyword()) :: map()
  def describe(config) do
    if Keyword.has_key?(config, :hostname) do
      %{
        flavour: :postgres,
        host: config[:hostname],
        port: config[:port],
        database: config[:database],
        user: config[:username],
        sslmode: sslmode(config[:ssl])
      }
    else
      %{flavour: :sqlite, path: config[:database]}
    end
  end

  defp sslmode(false), do: "disable"
  defp sslmode(nil), do: "disable"

  defp sslmode(ssl) when is_list(ssl) do
    cond do
      ssl[:verify] != :verify_peer -> "require"
      Keyword.has_key?(ssl, :server_name_indication) -> "verify-full"
      true -> "verify-ca"
    end
  end
end
