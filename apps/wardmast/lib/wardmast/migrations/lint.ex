defmodule Wardmast.Migrations.Lint do
  @moduledoc """
  The portable-DSL lint for `priv/repo/migrations_common/` (bd-6qgvtd,
  `docs/database-migrations.md`).

  Those migrations run on both SQLite and Postgres, so they are written in
  Ecto's migration DSL only. Raw SQL is not portable, and the call that carries
  it is easy to spot in the syntax tree:

    * `execute/1,2` (a local call, or `Ecto.Migration.execute`);
    * `query/query!` on a repo or `Ecto.Adapters.SQL` (and any other
      `Ecto.Adapters.SQL.*` call);
    * `fragment/1`, which is what a dialect-specific column `default:` is
      written with.

  A call is allowed inside an adapter branch: the body of an `if`, `unless`,
  `case`, `cond` clause or `with` whose condition names the adapter
  (`Wardmast.Repo.adapter_flavour()` or `repo().__adapter__()`). The branch is
  what says "this SQL is for that adapter", so the other adapter gets its own
  arm or nothing.

      case Wardmast.Repo.adapter_flavour() do
        :postgres -> execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")
        :sqlite -> :ok
      end

  `check_file/1` and `check_dir/1` return violations; the lint test calls
  `check_dir/1` on the real directory, which is what gates a change in CI.
  """

  @type violation :: %{file: Path.t(), line: pos_integer(), call: String.t()}

  # Bare names that carry raw SQL as a local call.
  @local_calls [:execute, :query, :query!, :fragment]

  # Aliased modules whose every call is raw SQL (`Ecto.Adapters.SQL.query!`).
  @sql_modules [[:Ecto, :Adapters, :SQL]]

  # Names whose presence in a condition makes it an adapter check.
  @adapter_names [:adapter_flavour, :__adapter__, :adapter]

  @doc "Violations in every `*.exs` under `dir` (not recursive), sorted by file and line."
  @spec check_dir(Path.t()) :: [violation()]
  def check_dir(dir) do
    dir
    |> Path.join("*.exs")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.flat_map(&check_file/1)
  end

  @doc "Violations in one migration file, in source order."
  @spec check_file(Path.t()) :: [violation()]
  def check_file(file) do
    ast = file |> File.read!() |> Code.string_to_quoted!(file: file, columns: false)

    ast
    |> walk(false, [])
    |> Enum.reverse()
    |> Enum.map(fn {line, call} -> %{file: file, line: line, call: call} end)
  end

  @doc "Human-readable report, one line per violation, ending with the remedy."
  @spec format([violation()]) :: String.t()
  def format([]), do: ""

  def format(violations) do
    lines = Enum.map(violations, &"  #{&1.file}:#{&1.line}  #{&1.call}")

    Enum.join(
      ["raw SQL in a portable migration, outside an adapter branch:" | lines] ++
        [
          "",
          "Write it in Ecto's migration DSL, or wrap it in a branch on the adapter " <>
            "(case/if on Wardmast.Repo.adapter_flavour()) with an arm for each adapter."
        ],
      "\n"
    )
  end

  # ---- the walk ----------------------------------------------------------------

  # `branched?` is whether an enclosing branch's condition names the adapter.
  defp walk({form, _meta, args} = node, branched?, acc) when is_atom(form) and is_list(args) do
    acc = flag(node, branched?, acc)

    cond do
      form in [:if, :unless, :case, :with] and args != [] ->
        {conditions, bodies} = split_branch(form, args)
        inner? = branched? or Enum.any?(conditions, &adapter?/1)
        acc = walk_list(conditions, branched?, acc)
        walk_list(bodies, inner?, acc)

      form == :-> ->
        [heads, body] = args
        acc = walk(heads, branched?, acc)
        walk(body, branched? or adapter?(heads), acc)

      true ->
        walk_list(args, branched?, acc)
    end
  end

  defp walk({left, right}, branched?, acc), do: walk_list([left, right], branched?, acc)

  defp walk({form, _meta, args} = node, branched?, acc) when is_list(args) do
    acc = flag(node, branched?, acc)
    walk(form, branched?, walk_list(args, branched?, acc))
  end

  defp walk(list, branched?, acc) when is_list(list), do: walk_list(list, branched?, acc)
  defp walk(_other, _branched?, acc), do: acc

  defp walk_list(nodes, branched?, acc),
    do: Enum.reduce(nodes, acc, &walk(&1, branched?, &2))

  # `if cond, do: a, else: b` / `if cond do ... end`: the condition is the first
  # argument, the rest (`[do: ..., else: ...]`) the bodies. `case` and `with`
  # take the subject / the `<-` clauses first. A `cond`'s arms are `->` clauses,
  # handled in `walk/3` by their own heads.
  defp split_branch(:with, args) do
    {clauses, [opts]} = Enum.split(args, -1)
    {clauses, [opts]}
  end

  defp split_branch(_form, [condition | rest]), do: {[condition], rest}

  # ---- what counts as raw SQL / an adapter check ------------------------------

  defp flag({name, meta, args}, false, acc) when name in @local_calls and is_list(args) do
    [{Keyword.get(meta, :line, 0), Atom.to_string(name)} | acc]
  end

  defp flag({{:., _, [{:__aliases__, _, mod}, fun]}, meta, args}, false, acc)
       when is_atom(fun) and is_list(args) do
    cond do
      mod == [:Ecto, :Migration] and fun in @local_calls ->
        [{Keyword.get(meta, :line, 0), "Ecto.Migration.#{fun}"} | acc]

      mod in @sql_modules ->
        [{Keyword.get(meta, :line, 0), "Ecto.Adapters.SQL.#{fun}"} | acc]

      true ->
        acc
    end
  end

  # `repo().query!(...)`, `Wardmast.Repo.query(...)`: a remote `query`/`query!`.
  defp flag({{:., _, [_target, fun]}, meta, args}, false, acc)
       when fun in [:query, :query!] and is_list(args) do
    [{Keyword.get(meta, :line, 0), Atom.to_string(fun)} | acc]
  end

  defp flag(_node, _branched?, acc), do: acc

  # True when the AST mentions an adapter lookup anywhere.
  defp adapter?(ast) do
    {_, found?} =
      Macro.prewalk(ast, false, fn
        {name, _, args} = node, _ when name in @adapter_names and is_list(args) ->
          {node, true}

        {{:., _, [_, name]}, _, args} = node, _ when name in @adapter_names and is_list(args) ->
          {node, true}

        node, found? ->
          {node, found?}
      end)

    found?
  end
end
