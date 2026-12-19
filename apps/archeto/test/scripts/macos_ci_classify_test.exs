defmodule Archeto.Scripts.MacosCiClassifyTest do
  # Classifier behind macos.yml's gate and macos-retry.yml's one-shot retry
  # (bd-2mccm6, #1921). Fixtures are job JSON in the shape of the Actions jobs API.
  use ExUnit.Case, async: true

  System.put_env("MACOS_CI_CLASSIFY_NO_MAIN", "1")
  Code.require_file("../../../../scripts/macos_ci_classify.exs", __DIR__)

  @dir Path.expand("../fixtures/macos_ci", __DIR__)

  defp summary(name, exclude \\ []) do
    @dir
    |> Path.join(name <> ".json")
    |> File.read!()
    |> MacosCiClassify.decode_jobs()
    |> MacosCiClassify.summarize(exclude)
  end

  test "never-acquired job (no runner, no steps) is neutral and retried" do
    assert %{verdict: "neutral", retry: true, never_acquired: 1, real_failures: 0} =
             summary("never_acquired")
  end

  test "cancelled job that ran is neutral and not retried" do
    assert %{verdict: "neutral", retry: false, never_acquired: 0, cancelled: 1} =
             summary("cancelled")
  end

  test "a real failure is red and never retried, even beside a never-acquired job" do
    assert %{verdict: "fail", retry: false, real_failures: 1, never_acquired: 1} =
             summary("real_failure")
  end

  test "success is ok; in-progress aggregate job is ignored" do
    assert %{verdict: "ok", retry: false} = summary("success", ["macOS smoke"])
    assert %{verdict: "ok", retry: false} = summary("success")
  end

  test "two never-acquired jobs retry, with their ids" do
    assert %{verdict: "neutral", retry: true, never_acquired: 2, never_acquired_ids: "2 3"} =
             summary("mixed_never_acquired")
  end

  test "CLI prints key=value lines" do
    {out, 0} =
      System.cmd(
        "elixir",
        ["scripts/macos_ci_classify.exs", Path.join(@dir, "never_acquired.json")],
        cd: Path.expand("../../../..", __DIR__),
        env: [{"MACOS_CI_CLASSIFY_NO_MAIN", "0"}, {"ELIXIR_ERL_OPTIONS", "+fnu"}]
      )

    assert out =~ "verdict=neutral"
    assert out =~ "retry=true"
  end
end
