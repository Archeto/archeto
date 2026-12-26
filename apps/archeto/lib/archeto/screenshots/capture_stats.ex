defmodule Archeto.Screenshots.CaptureStats do
  @moduledoc """
  Read side of `screenshot_captures` (bd-utkc2j): the record listing and the per-repo summary
  over the last N days. `GET /api/screenshots/{captures,summary}`, `archeto screenshots
  list|stats` and the `screenshot_captures_list` / `screenshot_captures_summary` MCP tools all
  return these maps unchanged.

    * `repo` is the ticket's repo (`nil` for a ticket without one);
    * `stage` is the failure stage, `nil` until captures record one;
    * a skip's kind is the `reason` text before its first `:` (`"plan_skip: ..."`);
    * a captured record is `delivered` when the ticket holds at least one `arbiter-capture`
      attachment for that head (pruned ones count: they were delivered).

  `running` and `superseded` records are listed but not summarized.
  """

  import Ecto.Query

  alias Archeto.Attachments.Attachment
  alias Archeto.Params
  alias Archeto.Repo
  alias Archeto.Screenshots.CaptureRecord
  alias Archeto.Tasks.Issue

  @default_days 7
  @max_days 365
  @default_limit 100
  @max_limit 1000
  @summarized ~w(captured failed skipped)

  @type opts :: keyword()

  @doc """
  Coerce the string-keyed params of a request (`days`, `limit`, `repo`, `task_id`, `state`) into
  options. The workspace is each surface's own to resolve and add as `:workspace_id`.
  """
  @spec parse(map()) :: {:ok, opts()} | {:error, {:invalid, String.t()}}
  def parse(args) when is_map(args) do
    with {:ok, days} <- days(args["days"]),
         {:ok, limit} <- Params.limit(args["limit"], @default_limit, @max_limit),
         {:ok, repo} <- Params.fetch_string(args, "repo"),
         {:ok, task_id} <- Params.fetch_string(args, "task_id"),
         {:ok, state} <- state(args["state"]) do
      {:ok, [days: days, limit: limit, repo: repo, task_id: task_id, state: state]}
    end
  end

  @doc "Capture records, newest first."
  @spec list(opts()) :: map()
  def list(opts) do
    {days, since} = window(opts)

    rows =
      since
      |> base(opts)
      |> filter_state(opts[:state])
      |> order_by([c], desc: c.inserted_at, desc: c.id)
      |> limit(^Keyword.get(opts, :limit, @default_limit))
      |> Repo.all()

    attached = attachment_counts(rows)

    captures = Enum.map(rows, &record(&1, attached))

    envelope(opts, days, since, %{captures: captures, count: length(captures)})
  end

  @doc "Per-repo counts: captured, delivered, failed by code and stage, skipped by kind."
  @spec summary(opts()) :: map()
  def summary(opts) do
    {days, since} = window(opts)

    rows =
      since
      |> base(Keyword.delete(opts, :task_id))
      |> where([c], c.state in @summarized)
      |> Repo.all()

    attached = attachment_counts(rows)

    repos =
      rows
      |> Enum.group_by(fn {_record, repo} -> repo end)
      |> Enum.sort_by(fn {repo, _} -> repo || "" end)
      |> Enum.map(fn {repo, group} -> repo_summary(repo, group, attached) end)

    envelope(opts, days, since, %{repos: repos})
  end

  defp repo_summary(repo, rows, attached) do
    by_state = Enum.group_by(rows, fn {c, _} -> c.state end, fn {c, _} -> c end)
    captured = Map.get(by_state, "captured", [])
    failed = Map.get(by_state, "failed", [])
    skipped = Map.get(by_state, "skipped", [])

    %{
      repo: repo,
      captured: length(captured),
      delivered: Enum.count(captured, &(attachments(&1, attached) > 0)),
      failed: length(failed),
      failures:
        failed
        |> Enum.frequencies_by(&{&1.failure_code, stage(&1)})
        |> Enum.sort_by(fn {{code, stage}, _} -> {code || "", stage || ""} end)
        |> Enum.map(fn {{code, stage}, n} -> %{code: code, stage: stage, count: n} end),
      skipped: length(skipped),
      skipped_by_kind: Enum.frequencies_by(skipped, &skip_kind/1)
    }
  end

  defp record({c, repo}, attached) do
    count = attachments(c, attached)

    %{
      id: c.id,
      task_id: c.task_id,
      workspace_id: c.workspace_id,
      repo: repo,
      state: c.state,
      failure_code: c.failure_code,
      stage: stage(c),
      skip_kind: if(c.state == "skipped", do: skip_kind(c)),
      reason: c.reason,
      head_sha: c.head_sha,
      base_sha: c.base_sha,
      pair_count: c.pair_count,
      attachments: count,
      delivered: c.state == "captured" and count > 0,
      inserted_at: c.inserted_at,
      finished_at: c.finished_at
    }
  end

  # `screenshot_captures` has no stage column yet; once it does, the schema field is read here.
  defp stage(record), do: Map.get(record, :stage)

  defp skip_kind(%{reason: reason}) when is_binary(reason),
    do: reason |> String.split(":", parts: 2) |> hd()

  defp skip_kind(_record), do: "unknown"

  # `{record, repo}` pairs in the window.
  defp base(since, opts) do
    from(c in CaptureRecord,
      left_join: i in Issue,
      on: i.id == c.task_id,
      where: c.inserted_at >= ^since,
      select: {c, i.repo}
    )
    |> filter_workspace(opts[:workspace_id])
    |> filter_repo(opts[:repo])
    |> filter_task(opts[:task_id])
  end

  defp filter_workspace(query, nil), do: query
  defp filter_workspace(query, id), do: where(query, [c], c.workspace_id == ^id)
  defp filter_repo(query, nil), do: query
  defp filter_repo(query, repo), do: where(query, [_c, i], i.repo == ^repo)
  defp filter_task(query, nil), do: query
  defp filter_task(query, id), do: where(query, [c], c.task_id == ^id)
  defp filter_state(query, nil), do: query
  defp filter_state(query, state), do: where(query, [c], c.state == ^state)

  defp attachment_counts(rows) do
    task_ids = rows |> Enum.map(fn {c, _} -> c.task_id end) |> Enum.uniq()

    from(a in Attachment,
      where: a.source == "arbiter-capture" and a.task_id in ^task_ids,
      group_by: [a.task_id, a.head_sha],
      select: {{a.task_id, a.head_sha}, count(a.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  # Only a captured record produced images; a later skip of the same head has none of its own.
  defp attachments(%{state: "captured"} = c, attached),
    do: Map.get(attached, {c.task_id, c.head_sha}, 0)

  defp attachments(_record, _attached), do: 0

  defp window(opts) do
    days = Keyword.get(opts, :days, @default_days)
    {days, DateTime.add(DateTime.utc_now(), -days * 86_400, :second)}
  end

  defp envelope(opts, days, since, body),
    do: Map.merge(body, %{days: days, since: since, workspace_id: opts[:workspace_id]})

  defp days(raw) when raw in [nil, ""], do: {:ok, @default_days}

  defp days(raw) do
    case Params.integer(raw) do
      {:ok, n} when n in 1..@max_days -> {:ok, n}
      _ -> {:error, {:invalid, "days must be an integer from 1 to #{@max_days}"}}
    end
  end

  defp state(raw) when raw in [nil, ""], do: {:ok, nil}

  defp state(raw) do
    if raw in CaptureRecord.states(),
      do: {:ok, raw},
      else:
        {:error, {:invalid, "state must be one of: #{Enum.join(CaptureRecord.states(), ", ")}"}}
  end
end
