defmodule ArchetoCli.ReferenceRepoFlags do
  @moduledoc """
  The per-ticket reference repo flags (bd-6hu632), shared by `archeto ticket
  create` and `archeto ticket update`:

    * `--ref-repo <repo>@<ref>` — a repo the ticket's runs get read-only:
      a `repo_paths` key, and a branch, tag or full commit SHA. Repeatable.
      On update the flags REPLACE the ticket's list;
    * `--clear-ref-repos` — (update) empty it.

  The server validates each entry. Coordinator/operator only.
  """

  alias ArchetoCli.Output

  @switches [
    ref_repo: [:string, :keep],
    clear_ref_repos: :boolean
  ]

  @doc "The `OptionParser` switches `arb ticket update` appends."
  @spec switches() :: keyword()
  def switches, do: @switches

  @doc "The switches `arb ticket create` appends: there is nothing to clear yet."
  @spec create_switches() :: keyword()
  def create_switches, do: Keyword.delete(@switches, :clear_ref_repos)

  @doc "`%{}` or `%{\"reference_repos\" => [..]}`. Halts on a malformed flag."
  @spec payload(keyword()) :: map()
  def payload(opts) do
    entries = opts |> Keyword.get_values(:ref_repo) |> Enum.map(&entry!/1)
    clear? = opts[:clear_ref_repos] == true

    cond do
      clear? and entries != [] ->
        Output.die("--ref-repo cannot be combined with --clear-ref-repos")

      clear? ->
        %{"reference_repos" => []}

      entries == [] ->
        %{}

      true ->
        %{"reference_repos" => entries}
    end
  end

  # The first `@`: a repo key has none, a ref may.
  defp entry!(value) do
    case String.split(value, "@", parts: 2) do
      [repo, ref] when repo != "" and ref != "" -> %{"repo" => repo, "ref" => ref}
      _ -> Output.die("--ref-repo takes <repo>@<ref>, got #{inspect(value)}")
    end
  end
end
