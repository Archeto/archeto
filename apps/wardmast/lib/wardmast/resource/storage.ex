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
    * `Wardmast.Repo` is built on `repo_base/1` of the flavour, and
      `Wardmast.Repo.adapter_flavour/0` reports the flavour at runtime.

  ## What goes in a `storage` block

  The body of the data layer's section, minus `table` and `repo`, written so it
  means the same to both data layers. `references`/`reference` and
  `custom_indexes`/`index` (`unique`, `where`, `name`, `include`, `using`,
  `message`) are spelled the same in `sqlite` and `postgres`, as are
  `custom_statements`, `migration_types`, `migration_defaults`,
  `base_filter_sql` and the `*_names` options. `strict?` is SQLite-only and
  `check_constraints`, `identity_wheres_to_sql` and friends are Postgres-only;
  there is no per-flavour escape hatch yet. SQL strings (`where:`,
  `base_filter_sql`, statements) pass through verbatim, so keep them portable.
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
  defmacro storage(table, body \\ []), do: section_ast(@flavour, table, body)

  @doc """
  `storage/2` for an explicit `flavour` instead of this build's. Only for
  compiling a fixture resource against the other data layer, as the spike test
  does to prove the Postgres expansion in a SQLite build; resources use
  `storage/2`.
  """
  defmacro section(flavour, table, body \\ []), do: section_ast(flavour, table, body)

  defp section_ast(flavour, table, body) do
    if flavour not in @flavours do
      raise ArgumentError,
            "storage flavour must be one of #{inspect(@flavours)}, got: #{Macro.to_string(flavour)}"
    end

    block =
      case body do
        [] ->
          nil

        [do: block] ->
          block

        other ->
          raise ArgumentError,
                "storage takes a table and an optional do-block, got: #{Macro.to_string(other)}"
      end

    contents =
      quote do
        table unquote(table)
        repo Wardmast.Repo
        unquote(block)
      end

    # `sqlite do ... end` / `postgres do ... end`: the data layer's own section
    # macro, which `use Ash.Resource` imported into the resource.
    {flavour, [], [[do: contents]]}
  end
end
