defmodule Wardmast.Worker.ImageLabels do
  @moduledoc """
  Reads the worker-image labels under either product namespace.

  Published worker images carry `arbiter.*` labels (`arbiter.runtime-contract`,
  `arbiter.cli-set`, `arbiter.cli.<provider>.version`, `arbiter.seed-lock`, ...).
  Already-published images keep them forever, and the Archeto rename bridge
  (bd-nq9fkd, `docs/rename/archeto.md`) lets a later release write `archeto.*`
  instead. Readers therefore accept both: `archeto.<key>` first, then
  `arbiter.<key>`.

  Writers are unchanged in this release: every label still goes out as
  `arbiter.*`.
  """

  @prefixes ["archeto.", "arbiter."]

  @doc "The label namespaces a reader accepts, preferred first."
  @spec prefixes() :: [String.t()]
  def prefixes, do: @prefixes

  @doc """
  The value of label `key` (without its namespace, e.g. `\"runtime-contract\"`),
  or nil. A present `archeto.` label wins over an `arbiter.` one.
  """
  @spec get(map(), String.t()) :: String.t() | nil
  def get(labels, key) when is_map(labels) and is_binary(key) do
    Enum.find_value(@prefixes, fn prefix -> Map.get(labels, prefix <> key) end)
  end

  def get(_labels, _key), do: nil
end
