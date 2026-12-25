defmodule ArchetoCli.AcceptanceChecksFlags do
  @moduledoc """
  The command-verified acceptance check flags (bd-mag0uy), shared by `archeto
  ticket create` and `archeto ticket update`:

    * `--acceptance-checks <path>` — the repo-relative JSON file of check items
      the ReviewGate reads at the head under review (`acceptance_checks_path`).
      Not `--acceptance-file`, which reads the markdown criteria from a local file;
    * `--[no-]acceptance-append-only` — items of that file may be added but not
      changed or removed;
    * `--clear-acceptance-checks` — (update) drop the path and the ticket's own items.

  The server validates them. Coordinator/operator only.
  """

  alias ArchetoCli.Output

  @switches [
    acceptance_checks: :string,
    acceptance_append_only: :boolean,
    clear_acceptance_checks: :boolean
  ]

  @doc "The `OptionParser` switches `arb ticket update` appends."
  @spec switches() :: keyword()
  def switches, do: @switches

  @doc "The switches `arb ticket create` appends: there is nothing to clear yet."
  @spec create_switches() :: keyword()
  def create_switches, do: Keyword.delete(@switches, :clear_acceptance_checks)

  @doc "The request fields the flags ask for; `%{}` without any."
  @spec payload(keyword()) :: map()
  def payload(opts) do
    path = opts[:acceptance_checks]
    clear? = opts[:clear_acceptance_checks] == true

    if clear? and not is_nil(path),
      do: Output.die("--acceptance-checks cannot be combined with --clear-acceptance-checks")

    %{}
    |> put_path(path, clear?)
    |> put_append_only(opts[:acceptance_append_only])
  end

  defp put_path(payload, _path, true),
    do: Map.merge(payload, %{"acceptance_checks" => [], "acceptance_checks_path" => ""})

  defp put_path(payload, nil, false), do: payload
  defp put_path(payload, path, false), do: Map.put(payload, "acceptance_checks_path", path)

  defp put_append_only(payload, nil), do: payload
  defp put_append_only(payload, on?), do: Map.put(payload, "acceptance_append_only", on?)
end
