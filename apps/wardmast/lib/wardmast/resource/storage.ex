defmodule Wardmast.Resource.Storage do
  @moduledoc """
  The storage build flavour: the Ash data layer and Ash repo this build of
  Wardmast keeps its resources in.

  An Ash resource's data layer is fixed when the resource compiles, so Postgres
  support is a build flavour, not a runtime switch (bd-ikxop3). The flavour is
  `config :wardmast, :db_adapter`, `:sqlite` (the default) or `:postgres`, which
  `config/config.exs` sets from `WARDMAST_DB_ADAPTER` at build time:

      mix compile                                # SQLite flavour, in _build/
      WARDMAST_DB_ADAPTER=postgres mix compile   # Postgres flavour, in _build_postgres/

  This module reads it once, with `Application.compile_env!/2`, and is the one
  place that names a data layer:

    * `use Wardmast.Resource`, every resource's base, hands `data_layer/0` to
      `use Ash.Resource`;
    * a resource's `storage "table" do ... end` expands to `sqlite do ... end`
      or `postgres do ... end`, with `table "table"` and `repo Wardmast.Repo`
      filled in;
    * `Wardmast.Repo` is built on the flavour's `repo_base/1`
      (`Wardmast.Repo.Flavour`), and `Wardmast.Repo.adapter_flavour/0` reports
      the flavour at runtime.

  Code that differs by flavour picks its branch when it compiles, as
  `Wardmast.Repo` does, or looks the flavour up in a map. A runtime `case` on
  `flavour/0` draws a type warning: the type checker knows it is one constant
  per build, so the other flavour's clause can never match.

  ## What goes in a `storage` block

  The body of the data layer's section, minus `table` and `repo`, written so it
  means the same to both data layers. `references`/`reference` and
  `custom_indexes`/`index` (`unique`, `where`, `name`, `include`, `using`,
  `message`) are spelled the same in `sqlite` and `postgres`, as are
  `custom_statements`, `migration_types`, `migration_defaults`,
  `base_filter_sql` and the `*_names` options. `strict?` and the `references`
  section's `polymorphic_name` are SQLite-only, and `check_constraints`,
  `identity_wheres_to_sql` and friends Postgres-only; there is no per-flavour
  escape hatch yet. SQL strings (`where:`, `base_filter_sql`, statements) pass
  through verbatim, so keep them portable.
  """

  @flavours [:sqlite, :postgres]

  @flavour Application.compile_env!(:wardmast, :db_adapter)

  if @flavour not in @flavours do
    raise ArgumentError,
          "config :wardmast, :db_adapter must be one of #{inspect(@flavours)}, " <>
            "got: #{inspect(@flavour)}"
  end

  @typedoc "A storage build flavour."
  @type flavour :: :sqlite | :postgres

  @doc "The flavour this build was compiled for. Fixed at compile time."
  @spec flavour() :: flavour()
  def flavour, do: @flavour

  @doc "The Ash data layer of this build's flavour."
  @spec data_layer() :: module()
  def data_layer, do: data_layer(@flavour)

  @doc "The Ash data layer of `flavour`."
  @spec data_layer(flavour()) :: module()
  def data_layer(:sqlite), do: AshSqlite.DataLayer
  def data_layer(:postgres), do: AshPostgres.DataLayer

  @doc "The Ash repo `Wardmast.Repo` is built on in `flavour` (`Wardmast.Repo.Flavour`)."
  @spec repo_base(flavour()) :: module()
  def repo_base(:sqlite), do: AshSqlite.Repo
  def repo_base(:postgres), do: AshPostgres.Repo

  @doc """
  A resource's storage on this build's data layer: its `table`, in
  `Wardmast.Repo`, plus the optional block (see "What goes in a `storage`
  block" above).

      storage "skills" do
        references do
          reference :workspace, on_delete: :delete
        end

        custom_indexes do
          index [:name], unique: true, where: "workspace_id IS NULL"
        end
      end

  is `sqlite do table "skills"; repo Wardmast.Repo; references ...; custom_indexes ... end`
  in the SQLite flavour and the same `postgres do ... end` in the Postgres one.
  """
  defmacro storage(table, opts \\ []) do
    section_ast(@flavour, table, Wardmast.Repo, block!(opts))
  end

  @doc """
  `storage/2` for an explicit `flavour` instead of this build's, and a `repo:`
  of that flavour's kind (`Wardmast.Repo` by default; AshSqlite asks its repo
  about transactions while the resource compiles). Only for compiling a fixture
  resource against the other data layer, as the spike test does to prove the
  Postgres expansion in a SQLite build; resources use `storage/2`.
  """
  # `section :sqlite, "t", repo: R do ... end` passes the do-block as a fourth
  # argument, apart from the options.
  defmacro section(flavour, table, opts \\ [], body \\ []) do
    {repo, rest} = Keyword.pop(opts ++ body, :repo, Wardmast.Repo)
    section_ast(flavour, table, repo, block!(rest))
  end

  defp block!([]), do: nil
  defp block!(do: block), do: block

  defp block!(other) do
    raise ArgumentError,
          "storage takes a table and an optional do-block, got: #{Macro.to_string(other)}"
  end

  defp section_ast(flavour, table, repo, block) do
    if flavour not in @flavours do
      raise ArgumentError,
            "storage flavour must be one of #{inspect(@flavours)}, got: #{Macro.to_string(flavour)}"
    end

    contents =
      quote do
        table unquote(table)
        repo unquote(repo)
        unquote(block)
      end

    # `sqlite do ... end` / `postgres do ... end`: the data layer's own section
    # macro, which `use Ash.Resource` imported into the resource.
    {flavour, [], [[do: contents]]}
  end
end
