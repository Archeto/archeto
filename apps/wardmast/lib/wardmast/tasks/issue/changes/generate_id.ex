defmodule Wardmast.Tasks.Issue.Changes.GenerateId do
  @moduledoc """
  Generates the Issue's string PK on create as `"{workspace.prefix}-{short_id}"`.

  short_id: 6 chars base36 random, uniform over 36^6 (about 2.18 billion) values.
  That is small enough that birthday collisions are real at bulk scale (a batch
  of 1,100 collides with probability about 0.03%), so `unique_id/4` retries on
  a collision with an existing row or with an id this process handed out
  recently (ids inside one bulk batch are not in the table yet).

  Load order:
  1. Resolve the workspace from `workspace_id` argument.
  2. Read its `prefix` attribute.
  3. Generate a fresh, collision-checked short_id.
  4. Force the `:id` attribute.
  """

  use Ash.Resource.Change

  import Ecto.Query, only: [from: 2]

  alias Ash.Changeset

  @recent_key {__MODULE__, :recent_ids}
  @recent_max 10_000
  @max_attempts 50

  @impl true
  def change(changeset, _opts, _context) do
    Changeset.before_action(changeset, fn cs ->
      workspace_id = Changeset.get_attribute(cs, :workspace_id)

      case Ash.get(Wardmast.Tasks.Workspace, workspace_id) do
        {:ok, workspace} ->
          id = unique_id(workspace.prefix, &id_exists?/1, &generate_short_id/0)
          Changeset.force_change_attribute(cs, :id, id)

        {:error, _} ->
          Changeset.add_error(cs,
            field: :workspace_id,
            message: "workspace not found"
          )
      end
    end)
  end

  @doc """
  Returns `"prefix-short"` for a short id that `exists?` does not report taken
  and this process has not issued recently. Retries up to 50 times, then raises.
  """
  def unique_id(prefix, exists?, generator, attempt \\ 1) do
    id = "#{prefix}-#{generator.()}"
    recent = Process.get(@recent_key, MapSet.new())

    if MapSet.member?(recent, id) or exists?.(id) do
      if attempt >= @max_attempts do
        raise "could not generate a unique issue id after #{@max_attempts} attempts"
      end

      unique_id(prefix, exists?, generator, attempt + 1)
    else
      recent = if MapSet.size(recent) >= @recent_max, do: MapSet.new(), else: recent
      Process.put(@recent_key, MapSet.put(recent, id))
      id
    end
  end

  defp id_exists?(id), do: Wardmast.Repo.exists?(from(i in "issues", where: i.id == ^id))

  defp generate_short_id do
    # Uniform over 36^6: draw 8 bytes, reduce mod 36^6 (bias ~1e-10), base36, left-pad.
    :crypto.strong_rand_bytes(8)
    |> :binary.decode_unsigned()
    |> rem(2_176_782_336)
    |> Integer.to_string(36)
    |> String.downcase()
    |> String.pad_leading(6, "0")
  end
end
