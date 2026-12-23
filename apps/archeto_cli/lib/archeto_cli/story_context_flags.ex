defmodule ArchetoCli.StoryContextFlags do
  @moduledoc """
  The epic story context flags (bd-2jtoqw), shared by `archeto ticket create`
  and `archeto ticket update`:

    * `--story-context <repo>:<ref>:<path>` — an epic's planning folder: a
      `repo_paths` key, a story branch and a folder below the repo root;
    * `--clear-story-context` — (update) remove it.

  The server validates each part. Coordinator/operator only.
  """

  alias ArchetoCli.Output

  @switches [story_context: :string, clear_story_context: :boolean]

  @doc "The `OptionParser` switches `arb ticket update` appends."
  @spec switches() :: keyword()
  def switches, do: @switches

  @doc "The switches `arb ticket create` appends: there is nothing to clear yet."
  @spec create_switches() :: keyword()
  def create_switches, do: Keyword.delete(@switches, :clear_story_context)

  @doc "`%{}` or `%{\"story_context\" => map | nil}`. Halts on a malformed flag."
  @spec payload(keyword()) :: map()
  def payload(opts) do
    case {opts[:story_context], opts[:clear_story_context] == true} do
      {nil, false} -> %{}
      {nil, true} -> %{"story_context" => nil}
      {value, false} -> %{"story_context" => parse!(value)}
      _ -> Output.die("--story-context cannot be combined with --clear-story-context")
    end
  end

  # A repo key and a ref have no `:`; a path may.
  defp parse!(value) do
    case String.split(value, ":", parts: 3) do
      [repo, ref, path] when repo != "" and ref != "" and path != "" ->
        %{"repo" => repo, "ref" => ref, "path" => path}

      _ ->
        Output.die("--story-context takes <repo>:<ref>:<path>, got #{inspect(value)}")
    end
  end
end
