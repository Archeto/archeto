defmodule Archeto.ReleaseBin do
  @moduledoc """
  The start script of an unpacked release, on either side of the internals
  rename (docs/rename/archeto.md, R2).

  A release from the rename on has `bin/archeto` (and, beside it, the shim
  under the old name, which execs it); a release from before has only the old
  script, `wardmast`, and its modules live under the old namespace. Whatever
  finds, packs, unpacks or runs a release that may be an older one (a
  rollback, a pinned deploy, a node agent's upgrade, a desktop bundle) asks
  here rather than naming either script, and builds an `eval` expression from
  `:namespace`.

  Lives in `:archeto_release_env` because both the server and the `archeto`
  escript need it.
  """

  # Newest first: a release that has both runs the new one directly.
  @scripts [{"archeto", "Archeto"}, {"wardmast", "Wardmast"}]

  @type found :: %{bin: Path.t(), namespace: String.t()}

  @doc "The start script names a release's `bin/` may hold, newest first."
  @spec names() :: [String.t()]
  def names, do: Enum.map(@scripts, &elem(&1, 0))

  @doc """
  The start script of the release in `dir` and the root namespace of its
  modules (`"Archeto"`, or `"Wardmast"` for a release from before the rename),
  or `:error` when `dir` holds neither script.
  """
  @spec find(Path.t()) :: {:ok, found()} | :error
  def find(dir) do
    Enum.find_value(@scripts, :error, fn {name, namespace} ->
      bin = Path.join([dir, "bin", name])
      if File.regular?(bin), do: {:ok, %{bin: bin, namespace: namespace}}
    end)
  end

  @doc "Whether `dir` is an unpacked release (it has one of the start scripts)."
  @spec release?(Path.t()) :: boolean()
  def release?(dir), do: find(dir) != :error
end
