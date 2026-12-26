defmodule ArchetoCli.Cmd.Screenshots do
  @moduledoc """
  UI screenshots: the plan check, and the capture records.

      archeto screenshots check [<ticket>]
                                        — validate .arbiter/screenshots.json the way the
                                          `arb done` commit gate will. Exits 1 when the branch
                                          touches the repo's ui_paths and the plan is missing or
                                          invalid. <ticket> defaults to $ARB_WORKER_BEAD_ID.
      archeto screenshots list [--days N] [--repo R] [--task T] [--state S] [--limit N]
                               [--workspace W]
                                        — capture records, newest first (default 7 days,
                                          100 rows)
      archeto screenshots stats [--days N] [--repo R] [--workspace W]
                                        — per repo: captured, delivered (the ticket got
                                          attachments), failed by code and stage, skipped by kind

  `list` and `stats` take `--json` for the server's body as it is. MCP twins:
  `screenshot_captures_list`, `screenshot_captures_summary` and, for `check`,
  `screenshots_plan_check`.

  The plan file's text is sent along with `check`, so a worker in a pod or on a cluster node
  (whose worktree the host cannot read) has the host record it for the commit gate.

  A valid `skip` passes. With `plan_required: false` a missing plan passes and the repo's
  `default_routes` are shot instead.
  """

  alias ArchetoCli.{ArgParser, Client, Output, Workspace}

  @stats_switches [days: :integer, repo: :string, workspace: :string]
  @list_switches @stats_switches ++ [task: :string, state: :string, limit: :integer]

  def run(argv) do
    cond do
      Output.help?(argv) -> IO.puts(@moduledoc)
      match?(["list" | _], argv) -> report(tl(argv), :list, @list_switches)
      match?(["stats" | _], argv) -> report(tl(argv), :stats, @stats_switches)
      true -> plan_check(argv)
    end
  end

  defp plan_check(argv) do
    {_opts, rest, mode} =
      ArgParser.parse(argv, command: "archeto screenshots", switches: [])

    case rest do
      ["check" | args] -> check(List.first(args) || System.get_env("ARB_WORKER_BEAD_ID"), mode)
      _ -> unknown()
    end
  end

  # ---- list / stats ------------------------------------------------------

  defp report(argv, kind, switches) do
    {opts, _rest, mode} =
      ArgParser.parse(argv,
        command: "archeto screenshots #{kind}",
        switches: switches,
        aliases: [w: :workspace]
      )

    params =
      [
        days: opts[:days],
        repo: opts[:repo],
        task_id: opts[:task],
        state: opts[:state],
        limit: opts[:limit],
        workspace: Workspace.selected_id(opts[:workspace])
      ]
      |> Enum.reject(fn {_, value} -> value in [nil, ""] end)

    path = if kind == :list, do: "/api/screenshots/captures", else: "/api/screenshots/summary"

    case Client.get(path, params) do
      {:ok, body} -> emit(kind, body, mode)
      {:error, err} -> Output.die(err)
    end
  end

  defp emit(_kind, body, :json), do: IO.puts(Jason.encode!(body))

  defp emit(:list, %{"captures" => []} = body, _mode),
    do: IO.puts("no screenshot captures in the last #{body["days"]} days")

  defp emit(:list, %{"captures" => captures}, _mode), do: Enum.each(captures, &print_record/1)

  defp emit(:stats, %{"repos" => []} = body, _mode),
    do: IO.puts("no screenshot captures in the last #{body["days"]} days")

  defp emit(:stats, %{"repos" => repos} = body, _mode) do
    IO.puts("screenshot captures, last #{body["days"]} days")
    Enum.each(repos, &print_repo/1)
  end

  defp print_record(r) do
    outcome =
      [r["state"], r["failure_code"] || r["skip_kind"], r["stage"] && "at #{r["stage"]}"]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    IO.puts(
      "#{r["inserted_at"]}  #{r["task_id"]}  #{r["repo"] || "-"}  #{outcome}  " <>
        "attachments=#{r["attachments"]}"
    )
  end

  defp print_repo(r) do
    IO.puts(
      "#{r["repo"] || "(no repo)"}: captured #{r["captured"]} (delivered #{r["delivered"]}), " <>
        "failed #{r["failed"]}, skipped #{r["skipped"]}"
    )

    Enum.each(r["failures"], fn f ->
      stage = if f["stage"], do: " at #{f["stage"]}", else: ""
      IO.puts("  failed  #{f["code"]}#{stage}: #{f["count"]}")
    end)

    Enum.each(Enum.sort(r["skipped_by_kind"]), fn {kind, n} ->
      IO.puts("  skipped #{kind}: #{n}")
    end)
  end

  # ---- check -------------------------------------------------------------

  @spec unknown() :: no_return()
  defp unknown do
    IO.puts(:stderr, "archeto: unknown screenshots subcommand")
    IO.puts(:stderr, "Run `archeto screenshots --help` for usage.")
    Output.halt(2)
  end

  defp check(nil, _mode),
    do: Output.die("archeto screenshots check requires: <ticket> (or $ARB_WORKER_BEAD_ID)")

  defp check(ticket, mode) do
    case Client.post("/api/issues/#{Client.path_segment(ticket)}/screenshots/check", payload()) do
      {:ok, body} ->
        if mode == :json, do: IO.puts(Jason.encode!(body)), else: print(body)
        if body["ok"] == false, do: Output.halt(1)

      {:error, err} ->
        Output.die(err)
    end
  end

  # The plan's text rides along when the file is here: a worker whose worktree the host cannot
  # read (a pod, a cluster node) has the host record it for the commit gate (#1693).
  defp payload do
    case File.read(".arbiter/screenshots.json") do
      {:ok, body} -> %{"plan" => body}
      _ -> %{}
    end
  end

  defp print(body) do
    IO.puts("screenshots plan: #{body["status"]}")
    Enum.each(body["messages"] || [], &IO.puts("  " <> &1))
  end
end
