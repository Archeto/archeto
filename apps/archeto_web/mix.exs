defmodule ArchetoWeb.MixProject do
  use Mix.Project

  def project do
    [
      app: :archeto_web,
      version:
        case System.get_env("RELEASE_VERSION") do
          v when is_binary(v) and byte_size(v) > 0 ->
            v |> String.trim() |> String.trim_leading("v")

          _ ->
            case System.cmd("git", ["describe", "--tags", "--abbrev=0"], stderr_to_stdout: true) do
              {tag, 0} -> tag |> String.trim() |> String.trim_leading("v")
              _ -> "0.0.0"
            end
        end,
      # A WARDMAST_DB_ADAPTER=postgres build (Archeto.Resource.Storage) compiles
      # every resource differently, so it gets its own tree, never `_build`.
      build_path:
        if(System.get_env("WARDMAST_DB_ADAPTER") == "postgres",
          do: "../../_build_postgres",
          else: "../../_build"
        ),
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      dialyzer: dialyzer()
    ]
  end

  # Point at the umbrella-root PLT rather than this app's own build dir, so
  # `mix dialyzer` from inside apps/archeto_web reuses the single PLT the root builds
  # instead of spending minutes constructing a near-identical third copy.
  # See the root mix.exs `dialyzer/0` for the rationale in full.
  defp dialyzer do
    [
      plt_core_path: "../../priv/plts",
      plt_local_path: "../../priv/plts",
      plt_add_apps: [:mix, :eex, :ex_unit],
      ignore_warnings: "../../.dialyzer_ignore.exs",
      list_unused_filters: true,
      flags: [:error_handling, :unknown]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {ArchetoWeb.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      # 1.8.18+ clears EEF-CVE-2026-121807 (socket message decoding memory).
      {:phoenix, "~> 1.8.18"},
      # Static analysis / security scanning. Also declared at the umbrella
      # root, which owns the shared PLT config — see the root mix.exs and the
      # `mix audit` alias there.
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.14", only: [:dev, :test], runtime: false},
      {:phoenix_ecto, "~> 4.5"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.1.0"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:meck, "~> 1.2", only: :test},
      {:phoenix_live_dashboard, "~> 0.8.3"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.5.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:archeto, in_umbrella: true},
      {:jason, "~> 1.2"},
      # Markdown rendering + HTML sanitization in one pass (comrak + ammonia,
      # shipped as a precompiled Rust NIF — no local toolchain required).
      {:mdex, "~> 0.13"},
      # Only needed so the *release* build can force a source build of that
      # NIF: upstream's precompiled `mdex_native` artifact requires
      # GLIBC_2.34, which RHEL 8 / our `redhat/ubi8` build image (2.28)
      # cannot load — v0.1.64 could not boot because of it (#1728). The
      # release workflow sets RUSTLER_PRECOMPILED_FORCE_BUILD_ALL=1, which
      # makes `rustler_precompiled` hand off to Rustler; Rustler in turn has
      # to already be in the dependency tree (mdex_native declares it
      # `optional: true`, so it is not fetched otherwise).
      #
      # Fetching it costs nothing here: `rustler` is pure Elixir and only
      # shells out to cargo when a NIF is actually built, so dev machines and
      # CI still use the downloaded artifact and need no Rust toolchain.
      # Version must track the `rustler` crate version in
      # mdex_native's Cargo.toml (0.38) — Rustler refuses a mismatch.
      {:rustler, "~> 0.38", optional: true, runtime: false},
      {:finch, "~> 0.19"},
      {:bandit, "~> 1.5"},
      # finch pins mint "~> 1.8"; force the patched line to clear known CVEs.
      {:mint, ">= 1.12.2 and < 2.0.0", override: true}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "assets.setup", "assets.build"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["compile", "tailwind archeto_web", "esbuild archeto_web"],
      "assets.deploy": [
        "tailwind archeto_web --minify",
        "esbuild archeto_web --minify",
        "phx.digest"
      ]
    ] ++ migration_path_aliases()
  end

  # bd-6qgvtd: the Repo lives in the `archeto` app, so `ecto.migrate` run from
  # here would otherwise only see the default `priv/repo/migrations` (SQLite
  # history, no `migrations_common`). Mirror `apps/archeto/mix.exs`'s aliases
  # with absolute paths into that app's priv dir (flags are resolved against
  # the cwd, which is this app).
  defp migration_path_aliases do
    dirs =
      if System.get_env("WARDMAST_DB_ADAPTER") == "postgres",
        do: ["migrations_postgres", "migrations_common"],
        else: ["migrations", "migrations_common"]

    flags =
      Enum.map_join(dirs, " ", fn dir ->
        "--migrations-path #{Path.expand("../archeto/priv/repo/#{dir}", __DIR__)}"
      end)

    for task <- ["ecto.migrate", "ecto.rollback", "ecto.migrations"] do
      {String.to_atom(task), ["#{task} #{flags}"]}
    end
  end
end
