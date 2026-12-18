defmodule Archeto.NodeAgent.K8s.Labels do
  @moduledoc """
  The label and annotation domain of the pods the controller writes and reads
  (ARC-R4, decision L7 of `docs/rename/archeto.md`).

  New objects carry `archeto.dev/<name>`. The pre-rename `wardmast.dev/<name>` key is
  written alongside it for the shim window and is read as a fallback:

    * **writes (`put/3`)** set both keys, so a pod is visible to an informer selector
      or an older controller that only knows `wardmast.dev/*`;
    * **reads (`fetch/2`)** prefer `archeto.dev/*` and fall back to `wardmast.dev/*`,
      so a pod created before the upgrade is still adopted, folded and swept;
    * **selectors (`selector/1`)** stay on the legacy keys: Kubernetes label selectors
      cannot OR two keys, and only the legacy keys are on pods of both generations.

  The `wardmast.dev` strings are label *keys* (names), not URLs: the domain lapses
  (operator, 2026-12-18) without effect on them. R8 retires the legacy writes and
  flips the selector, which is safe because every pod written since carries both.
  """

  @domain "archeto.dev"
  @legacy_domain "wardmast.dev"

  @doc "The `archeto.dev/<name>` key."
  @spec key(String.t()) :: String.t()
  def key(name), do: @domain <> "/" <> name

  @doc "The pre-rename `wardmast.dev/<name>` key."
  @spec legacy_key(String.t()) :: String.t()
  def legacy_key(name), do: @legacy_domain <> "/" <> name

  @doc "Both spellings of each name: the keys to carry over or to drop."
  @spec keys([String.t()]) :: [String.t()]
  def keys(names), do: Enum.flat_map(names, &[key(&1), legacy_key(&1)])

  @doc "Sets `name` under both domains."
  @spec put(map(), String.t(), String.t()) :: map()
  def put(map, name, value),
    do: map |> Map.put(key(name), value) |> Map.put(legacy_key(name), value)

  @doc "Removes each name under both domains."
  @spec drop(map(), [String.t()]) :: map()
  def drop(map, names), do: Map.drop(map, keys(names))

  @doc "The value of `name`: the `archeto.dev` one if present, else the `wardmast.dev` one."
  @spec fetch(map() | nil, String.t()) :: String.t() | nil
  def fetch(map, name) when is_map(map), do: map[key(name)] || map[legacy_key(name)]
  def fetch(_map, _name), do: nil

  @doc "A label selector map over the legacy keys (see the moduledoc)."
  @spec selector(%{optional(String.t()) => String.t()}) :: map()
  def selector(pairs), do: Map.new(pairs, fn {name, value} -> {legacy_key(name), value} end)
end
