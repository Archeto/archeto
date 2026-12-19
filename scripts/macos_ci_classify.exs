# Classifies the jobs of a "macOS smoke" workflow run (bd-2mccm6, #1921).
#
#   elixir scripts/macos_ci_classify.exs jobs.json [--exclude "macOS smoke"]
#
# `jobs.json` is the body of `GET /repos/{repo}/actions/runs/{id}/attempts/{n}/jobs`
# (`{"jobs": [...]}`) or a bare array of jobs. Prints `key=value` lines:
#
#   verdict=ok|neutral|fail   fail only when a job REALLY failed
#   retry=true|false          true only when something was never acquired AND nothing really failed
#   never_acquired=N  real_failures=N  cancelled=N
#
# A job is "runner not acquired" when it completed unsuccessfully with no runner
# (runner_id 0 / runner_name "" or null) and no steps, whatever the conclusion.
# Observed on real runs (48 jobs): conclusion `cancelled`, runner_name "",
# runner_id 0, steps [], after the ~15-30 min queue timeout. Real failures have
# conclusion `failure` and a named runner. A cancelled job WITH a runner (user or
# concurrency cancel) is `cancelled`, a separate neutral class that is not retried.
# Also prints `never_acquired_ids=<job ids>` (space separated) for per-job re-runs.
defmodule MacosCiClassify do
  @moduledoc false

  def class(job) do
    conclusion = job["conclusion"]

    cond do
      conclusion in [nil, "success", "skipped", "neutral"] ->
        :ok

      no_runner?(job) and no_steps?(job) ->
        :never_acquired

      conclusion == "cancelled" ->
        :cancelled

      true ->
        :real_failure
    end
  end

  defp no_runner?(job), do: job["runner_name"] in [nil, ""] or job["runner_id"] == 0
  defp no_steps?(job), do: job["steps"] in [nil, []]

  def summarize(jobs, exclude \\ []) do
    jobs = Enum.reject(jobs, &(&1["name"] in exclude))
    counts = Enum.frequencies_by(jobs, &class/1)
    never = Map.get(counts, :never_acquired, 0)
    real = Map.get(counts, :real_failure, 0)
    cancelled = Map.get(counts, :cancelled, 0)

    verdict =
      cond do
        real > 0 -> "fail"
        never > 0 or cancelled > 0 -> "neutral"
        true -> "ok"
      end

    %{
      verdict: verdict,
      retry: never > 0 and real == 0,
      never_acquired: never,
      real_failures: real,
      cancelled: cancelled,
      never_acquired_ids:
        jobs |> Enum.filter(&(class(&1) == :never_acquired)) |> Enum.map_join(" ", & &1["id"])
    }
  end

  def decode_jobs(json) do
    case JSON.decode!(json) do
      %{"jobs" => jobs} -> jobs
      jobs when is_list(jobs) -> jobs
    end
  end

  def main(args) do
    {opts, [file]} = OptionParser.parse!(args, strict: [exclude: :keep])
    exclude = Keyword.get_values(opts, :exclude)
    s = summarize(decode_jobs(File.read!(file)), exclude)

    for {k, v} <- s, k != :never_acquired_ids, do: IO.puts("#{k}=#{v}")
    IO.puts("never_acquired_ids=\"#{s.never_acquired_ids}\"")
  end
end

if System.get_env("MACOS_CI_CLASSIFY_NO_MAIN") != "1", do: MacosCiClassify.main(System.argv())
