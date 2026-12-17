defmodule Archeto.Repo.Migrations.BackfillArchetoModuleNames do
  @moduledoc """
  R2, the internals rename (`docs/rename/archeto.md`, phase 2): rewrite the
  module names a few rows store as strings to the `Archeto` namespace.

    * `workflow_machine_states.workflow_module` (`inspect/1`: `"<Root>.Workflows.Work"`);
    * `issues.merge_watch`: the Watchdog lane's `adapter` and
      `auto_resume_dispatcher` (`"Elixir.<Root>.Mergers.Github"`);
    * `issues.review_gate_state`: the same two keys under `merge_opts`, the
      overrides a ReviewGate round's author was dispatched with.

  A leading `Arbiter` or `Wardmast` namespace (or its `Web` twin, with or
  without `Elixir.`) is rewritten; nothing else is. Every reader already accepts
  each spelling (`Archeto.LegacyModuleName`, R1), so this is tidy-up rather than
  a precondition, and `down/0` writes the `Wardmast` spelling back for a
  rollback to a release that writes it (which reads both). Paper-trail
  `*_versions` rows are history and are left as written.

  Portable: schemaless Ecto queries, the JSON columns read and written through
  `type(_, :map)`, so SQLite's JSON text and Postgres' `jsonb` both round-trip.
  Self-contained on purpose: a migration must not depend on application code
  that a later release may change.
  """
  use Ecto.Migration

  import Ecto.Query

  @to "Archeto"
  @legacy ["Arbiter", "Wardmast"]
  # The `merge_watch` / `merge_opts` keys whose values are module names.
  @module_keys ["adapter", "auto_resume_dispatcher"]

  def up, do: log(backfill(repo(), @legacy, @to))

  def down, do: log(backfill(repo(), [@to], "Wardmast"))

  @doc """
  Rewrite a leading `from` namespace to `to` in every stored module name, in
  `repo`. Returns how many rows of each table changed.
  """
  @spec backfill(module(), [String.t()], String.t()) :: %{atom() => non_neg_integer()}
  def backfill(repo, from, to) do
    %{
      workflow_machine_states: machine_states(repo, from, to),
      issues: issues(repo, from, to)
    }
  end

  defp machine_states(repo, from, to) do
    from(m in "workflow_machine_states", select: {m.id, m.workflow_module})
    |> repo.all()
    |> Enum.count(fn {id, name} ->
      case respell(name, from, to) do
        ^name ->
          false

        new ->
          from(m in "workflow_machine_states",
            where: m.id == ^id,
            update: [set: [workflow_module: ^new]]
          )
          |> repo.update_all([])

          true
      end
    end)
  end

  defp issues(repo, from, to) do
    from(i in "issues",
      where: not is_nil(i.merge_watch) or not is_nil(i.review_gate_state),
      select: {i.id, type(i.merge_watch, :map), type(i.review_gate_state, :map)}
    )
    |> repo.all()
    |> Enum.count(fn {id, lane, gate} ->
      new_lane = respell_keys(lane, from, to)
      new_gate = respell_merge_opts(gate, from, to)

      if {new_lane, new_gate} == {lane, gate} do
        false
      else
        from(i in "issues",
          where: i.id == ^id,
          update: [
            set: [
              merge_watch: type(^new_lane, :map),
              review_gate_state: type(^new_gate, :map)
            ]
          ]
        )
        |> repo.update_all([])

        true
      end
    end)
  end

  defp respell_merge_opts(%{"merge_opts" => %{} = opts} = gate, from, to),
    do: %{gate | "merge_opts" => respell_keys(opts, from, to)}

  defp respell_merge_opts(gate, _from, _to), do: gate

  defp respell_keys(%{} = map, from, to) do
    Map.new(map, fn
      {key, name} when key in @module_keys -> {key, respell(name, from, to)}
      pair -> pair
    end)
  end

  defp respell_keys(other, _from, _to), do: other

  defp respell(name, from, to) when is_binary(name) do
    roots = Enum.map_join(from, "|", &Regex.escape/1)
    Regex.replace(~r/\A(Elixir\.)?(?:#{roots})(Web)?\./, name, "\\1#{to}\\2.")
  end

  defp respell(other, _from, _to), do: other

  defp log(counts) do
    if Enum.any?(counts, fn {_table, n} -> n > 0 end) do
      IO.puts("backfill_archeto_module_names: rewrote #{inspect(counts)}")
    end
  end
end
