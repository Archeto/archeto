import Config
config :ash, policies: [show_policy_breakdowns?: true]

# Repo → git-repo path mapping consumed by `Archeto.Worker.Dispatch` when it
# provisions a worktree for a freshly-dispatched worker. Tasks dispatched with
# a repo string not in this map skip worktree provisioning entirely.
# Repos can also be configured per-workspace via the dashboard
# (Workspace → config["repo_paths"]) so you don't have to redeploy to add one.
config :archeto, :repo_paths, %{}
config :archeto, :worktree_root, Path.expand("~/dev/arbiter-worktrees")

# Root for durable, append-only per-run worker transcripts
# (Archeto.Worker.OutputLog). One file per run: <root>/<run_id>.log.
config :archeto, :output_log_root, Path.expand("~/dev/arbiter-worker-logs")

# DB path is set in runtime.exs via DATABASE_PATH (all envs). Stacktrace is
# dev-only; the rest of the Repo config is covered by the runtime block.
config :archeto, Archeto.Repo, stacktrace: true

# The bind address (loopback unless WARDMAST_BIND_ADDRESS says otherwise, bd-1c4pg3)
# is set in config/runtime.exs, which can call `Archeto.Env`; this file cannot.
config :archeto_web, ArchetoWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT") || "4848")],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:archeto_web, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:archeto_web, ~w(--watch)]}
  ]

config :archeto_web, ArchetoWeb.Endpoint,
  live_reload: [
    web_console_logger: true,
    patterns: [
      ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"priv/gettext/.*\.po$",
      ~r"lib/archeto_web/router\.ex$",
      ~r"lib/archeto_web/(controllers|live|components)/.*\.(ex|heex)$"
    ]
  ]

config :archeto_web, dev_routes: true
config :logger, :default_formatter, format: "[$level] $message\n"
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  debug_heex_annotations: true,
  debug_attributes: true,
  enable_expensive_runtime_checks: true

config :phoenix, :stacktrace_depth, 20

# SI1: workers run only the verified, pinned upstream CLIs (Archeto.Worker.CliSet), and the
# scheduler is what fills that cache, so the dogfooded dev coordinator needs it on too.
# `WARDMAST_CLI_FETCHER=0` still turns it off; `mix archeto.fetch_clis` fills the cache by hand.
config :archeto, :cli_fetcher, enabled: true
