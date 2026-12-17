defmodule ArchetoWeb.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The same positive, fail-closed role check as `Archeto.Application.start/2`
    # (docs/design/remote-workers.md §3). An agent-role VM runs no web tier: with
    # no `ArchetoWeb.Endpoint` there is no listener and no port is bound.
    with {:ok, role} <- Archeto.NodeAgent.role(),
         {:ok, children} <- supervisor_children(role) do
      # See https://hexdocs.pm/elixir/Supervisor.html
      # for other strategies and supported options
      Supervisor.start_link(children, strategy: :one_for_one, name: ArchetoWeb.Supervisor)
    end
  end

  @doc """
  The web tier's top-level children for `role`. `:agent` returns `[]` and never
  calls `primary_fun`; `:primary` returns `primary_fun.()`; any other role is an
  error and nothing starts.
  """
  @spec supervisor_children(term(), (-> list())) ::
          {:ok, list()} | {:error, {:unknown_role, term()}}
  def supervisor_children(role, primary_fun \\ &primary_children/0)
  def supervisor_children(:agent, _primary_fun), do: {:ok, []}
  def supervisor_children(:primary, primary_fun), do: {:ok, primary_fun.()}
  def supervisor_children(other, _primary_fun), do: {:error, {:unknown_role, other}}

  # Boot-time side effects live here, not in `start/2`, so they run only for a
  # role that serves the dashboard.
  defp primary_children do
    # Resolve the running git SHA at boot so /api/version always reflects
    # the currently-checked-out commit, not a stale compile-time value.
    Application.put_env(:archeto_web, :runtime_git_sha, resolve_git_sha())

    # Initialize the version tooltip cache for efficient access in layouts
    ArchetoWeb.VersionHelper.init_cache()

    warn_if_bound_off_loopback()
    enforce_endpoint_fips!()

    [
      ArchetoWeb.Telemetry,
      # Outbound HTTP pool for the Anthropic proxy (bd-5boun6) — forwards Claude
      # CLI traffic to api.anthropic.com and streams SSE responses back.
      {Finch, name: ArchetoWeb.Finch, pools: Archeto.Fips.finch_pools()},
      # Routes Archeto.MCP session ids → their open GET /mcp SSE streams so
      # server-initiated messages reach the right client (ArchetoWeb.MCP.Session).
      {Registry, keys: :unique, name: ArchetoWeb.MCP.Session.registry()},
      # One-time dashboard login tokens (bd-3gycsz).
      ArchetoWeb.DashboardAuth.LoginTokens,
      # Failed-authentication lockout counters (bd-699lmv).
      ArchetoWeb.AuthLockout,
      # Slot table for the `/api` concurrency limit (bd-66anxj).
      ArchetoWeb.Plugs.ApiConcurrencyLimit.Counter,
      # Start a worker by calling: ArchetoWeb.Worker.start_link(arg)
      # {ArchetoWeb.Worker, arg},
      # Start to serve requests, typically the last entry
      ArchetoWeb.Endpoint
    ] ++ operator_socket_children()
  end

  @doc """
  The operator socket (`Archeto.MCP.OperatorSocket`, bd-8381tk) that
  `arb mcp token mint` proves operator identity over. It runs only beside an
  endpoint that actually serves HTTP, and its path is keyed by that
  endpoint's port, so a dev server and the release on the same host don't
  collide. `config :archeto, Archeto.MCP.OperatorSocket, enabled: false`
  turns it off. Tokens can then only be minted by a caller that already
  holds one.

  Options (defaults read from the running config): `:serve?`, `:port`,
  `:enabled?`.
  """
  @spec operator_socket_children(keyword()) :: [Supervisor.child_spec() | {module(), keyword()}]
  def operator_socket_children(opts \\ []) do
    serve? =
      Keyword.get_lazy(opts, :serve?, fn ->
        Phoenix.Endpoint.server?(:archeto_web, ArchetoWeb.Endpoint)
      end)

    enabled? =
      Keyword.get_lazy(opts, :enabled?, fn ->
        :archeto
        |> Application.get_env(Archeto.MCP.OperatorSocket, [])
        |> Keyword.get(:enabled, true)
      end)

    port =
      Keyword.get_lazy(opts, :port, fn ->
        :archeto_web
        |> Application.get_env(ArchetoWeb.Endpoint, [])
        |> Keyword.get(:http, [])
        |> Keyword.get(:port, 4848)
      end)

    if serve? and enabled? and is_integer(port) do
      [{Archeto.MCP.OperatorSocket, path: Archeto.MCP.OperatorProof.socket_path(port)}]
    else
      []
    end
  end

  defp warn_if_bound_off_loopback do
    ip =
      :archeto_web
      |> Application.get_env(ArchetoWeb.Endpoint, [])
      |> Keyword.get(:http, [])
      |> Keyword.get(:ip)

    if ip, do: ArchetoWeb.Boot.BindAddressCheck.warn_if_off_loopback(ip)
  end

  defp resolve_git_sha do
    case System.cmd("git", ["rev-parse", "--short", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> "unknown"
    end
  end

  @fips_live_view_signing_salt "0ekr3cZr-fips-16b"
  @min_fips_pbkdf2_salt_bytes 16

  @doc """
  Restricts `ArchetoWeb.Endpoint`'s `:https` listener options to FIPS-approved
  TLS versions, cipher suites, curves, and signature algorithms when FIPS mode
  is active. No-op when FIPS is disabled or `:https` is not configured.
  """
  @spec apply_fips_https(keyword(), boolean()) :: keyword()
  def apply_fips_https(endpoint_config, fips? \\ Archeto.Fips.enabled?())
      when is_list(endpoint_config) do
    if fips? and Keyword.keyword?(endpoint_config[:https]) do
      Keyword.update!(endpoint_config, :https, &Archeto.Fips.merge_bandit_https_options/1)
    else
      endpoint_config
    end
  end

  @doc """
  Ensures `ArchetoWeb.Endpoint`'s `:live_view` `:signing_salt` is at least
  16 bytes when FIPS mode is active, satisfying OpenSSL FIPS PBKDF2 lower-bound
  checks. Leaves custom salts >= 16 bytes and non-FIPS configs untouched.

  Note: `Phoenix.LiveView.Utils.salt!/1` requires a binary `:signing_salt`
  (it rejects `{M, f, a}` tuples), so this is adjusted on the endpoint config
  before `ArchetoWeb.Endpoint` starts rather than via an MFA.
  """
  @spec apply_fips_live_view(keyword(), boolean()) :: keyword()
  def apply_fips_live_view(endpoint_config, fips? \\ Archeto.Fips.enabled?())
      when is_list(endpoint_config) do
    if fips? do
      lv_opts = Keyword.get(endpoint_config, :live_view, [])
      salt = Keyword.get(lv_opts, :signing_salt)

      if is_binary(salt) and byte_size(salt) >= @min_fips_pbkdf2_salt_bytes do
        endpoint_config
      else
        Keyword.put(
          endpoint_config,
          :live_view,
          Keyword.put(lv_opts, :signing_salt, @fips_live_view_signing_salt)
        )
      end
    else
      endpoint_config
    end
  end

  defp enforce_endpoint_fips! do
    cfg = Application.get_env(:archeto_web, ArchetoWeb.Endpoint, [])

    updated =
      cfg
      |> apply_fips_https()
      |> apply_fips_live_view()

    if updated != cfg do
      Application.put_env(:archeto_web, ArchetoWeb.Endpoint, updated)
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    # No Endpoint runs in agent mode, so there is nothing to reconfigure.
    if Archeto.NodeAgent.agent?() do
      :ok
    else
      enforce_endpoint_fips!()
      ArchetoWeb.Endpoint.config_change(changed, removed)
    end

    :ok
  end
end
