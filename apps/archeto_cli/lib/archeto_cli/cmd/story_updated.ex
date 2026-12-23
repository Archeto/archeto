defmodule ArchetoCli.Cmd.StoryUpdated do
  @moduledoc """
  `archeto ticket story-updated <epic>` — mark an epic's "story context update
  due" item handled: its story folder now reflects these landed children.

      archeto ticket story-updated <epic> --child <id> [--child <id> ...] [--note "<text>"]
      archeto ticket story-updated <epic> --all [--note "<text>"]

  Wraps `POST /api/issues/:id/story_updated` (bd-2jtoqw). Prints every landing
  it marked and every one still open, so a child that landed since you last
  looked is visible.
  """

  alias ArchetoCli.{ArgParser, Client, Output}

  @switches [json: :boolean, child: [:string, :keep], all: :boolean, note: :string]

  @spec run([String.t()]) :: :ok
  def run(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      do_run(argv)
    end
  end

  defp do_run(argv) do
    {opts, rest, _mode} =
      ArgParser.parse(argv, command: "archeto ticket story-updated", switches: @switches)

    mode = if opts[:json], do: :json, else: :text
    id = parse_id(rest)
    body = body(Keyword.get_values(opts, :child), opts[:all] == true, opts[:note])

    case Client.post("/api/issues/" <> id <> "/story_updated", body) do
      {:ok, result} -> emit(result, mode)
      {:error, err} -> Output.die(err)
    end
  end

  defp parse_id([id]), do: id

  defp parse_id(_),
    do: Output.die("story-updated takes exactly one positional argument: the epic id")

  defp body(children, all?, note) do
    selection =
      case {children, all?} do
        {[], true} -> %{"all" => true}
        {[_ | _], false} -> %{"children" => children}
        _ -> Output.die("story-updated needs either --child <id> (repeatable) or --all")
      end

    if note in [nil, ""], do: selection, else: Map.put(selection, "note", note)
  end

  defp emit(result, :json), do: Output.emit_json(result)

  defp emit(result, :text) do
    IO.puts("handled: " <> listing(result["handled"]))
    IO.puts("still open: " <> listing(result["open"]))
  end

  defp listing([_ | _] = rows), do: Enum.map_join(rows, ", ", &row/1)
  defp listing(_), do: "none"

  defp row(%{"child_id" => id, "pr_ref" => ref}) when is_binary(ref), do: "#{id} (#{ref})"
  defp row(%{"child_id" => id}), do: id
end
