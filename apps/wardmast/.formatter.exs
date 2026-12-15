# `storage` is Wardmast.Resource.Storage's table macro, written like the
# `sqlite do` / `postgres do` section it expands to.
storage_locals = [storage: 1, storage: 2]

[
  import_deps: [:ash_phoenix, :ash_sqlite, :ash, :reactor, :ecto, :ecto_sql],
  subdirectories: ["priv/*/migrations"],
  plugins: [Spark.Formatter, Phoenix.LiveView.HTMLFormatter],
  inputs: ["*.{heex,ex,exs}", "{config,lib,test}/**/*.{heex,ex,exs}", "priv/*/seeds.exs"],
  locals_without_parens: storage_locals,
  export: [locals_without_parens: storage_locals]
]
