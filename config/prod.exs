import Config

config :archeto_web, ArchetoWeb.Endpoint, cache_static_manifest: "priv/static/cache_manifest.json"

# Do not print debug messages in production
config :logger, level: :info

config :archeto, :update_check, enabled: true

# SI1a (OD13): the daily upstream CLI bump + fetch (Archeto.Worker.CliFetcher.Scheduler).
config :archeto, :cli_fetcher, enabled: true

# Runtime production configuration, including reading
# of environment variables, is done on config/runtime.exs.
