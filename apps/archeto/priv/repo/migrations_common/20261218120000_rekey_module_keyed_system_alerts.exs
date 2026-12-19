defmodule Archeto.Repo.Migrations.RekeyModuleKeyedSystemAlerts do
  @moduledoc """
  A `credential_expired` system alert used to be keyed by `inspect(adapter_module)`
  (`"Arbiter.Agents.Gemini:usage_poll"`), so the internals rename orphaned any
  alert raised before it: nothing clears that exact key any more. The key is now
  the stable adapter name (`"gemini:usage_poll"`).

  For every ACTIVE alert whose key starts with a module namespace
  (`Arbiter.`, `Wardmast.`, `Archeto.`):

    * a `credential_expired` alert is re-keyed to the stable form, so the next
      healthy usage poll can judge it; when an active alert with the stable key
      already exists the stale one is cleared instead (the unique index allows
      one active row per `(kind, key)`);
    * any other kind is cleared, with a note appended to its detail.

  Portable schemaless Ecto; self-contained so a later release cannot change it.
  """
  use Ecto.Migration

  import Ecto.Query

  @prefixes ["Arbiter.", "Wardmast.", "Archeto."]
  @note " [cleared by migration: stale module-name key]"

  def up, do: backfill(repo())

  def down, do: :ok

  @doc "Re-key or clear the active module-keyed alerts in `repo`. Returns `%{rekeyed: n, cleared: n}`."
  @spec backfill(module()) :: %{rekeyed: non_neg_integer(), cleared: non_neg_integer()}
  def backfill(repo) do
    rows =
      from(a in "system_alerts",
        where: is_nil(a.cleared_at),
        select: {a.id, a.kind, a.key, a.detail}
      )
      |> repo.all()
      |> Enum.filter(fn {_id, _kind, key, _detail} -> stale?(key) end)

    Enum.reduce(rows, %{rekeyed: 0, cleared: 0}, fn row, acc -> apply_row(repo, row, acc) end)
  end

  defp stale?(key), do: Enum.any?(@prefixes, &String.starts_with?(key, &1))

  defp apply_row(repo, {id, kind, key, detail}, acc) do
    new_key = if to_string(kind) == "credential_expired", do: stable_key(key)

    cond do
      is_nil(new_key) ->
        clear(repo, id, detail)
        %{acc | cleared: acc.cleared + 1}

      active?(repo, kind, new_key) ->
        clear(repo, id, detail)
        %{acc | cleared: acc.cleared + 1}

      true ->
        from(a in "system_alerts", where: a.id == ^id, update: [set: [key: ^new_key]])
        |> repo.update_all([])

        %{acc | rekeyed: acc.rekeyed + 1}
    end
  end

  defp active?(repo, kind, key) do
    from(a in "system_alerts",
      where: a.kind == ^kind and a.key == ^key and is_nil(a.cleared_at)
    )
    |> repo.exists?()
  end

  defp clear(repo, id, detail) do
    now = DateTime.utc_now()

    from(a in "system_alerts",
      where: a.id == ^id,
      update: [set: [cleared_at: type(^now, :utc_datetime_usec), detail: ^((detail || "") <> @note)]]
    )
    |> repo.update_all([])
  end

  # "Arbiter.Agents.Gemini:usage_poll" -> "gemini:usage_poll"
  defp stable_key(key) do
    [module, source] = String.split(key, ":", parts: 2) |> pad()

    name = module |> String.split(".") |> List.last() |> String.downcase()
    if source == "", do: name, else: name <> ":" <> source
  end

  defp pad([module]), do: [module, ""]
  defp pad(parts), do: parts
end
