defmodule Archeto.NodeAgent.PushGuardTest do
  # bd-z516ip: no message the agent sends may be one the primary's socket refuses, and one
  # it has been closed for is not sent forever.
  use ExUnit.Case, async: true

  alias Archeto.NodeAgent.PushGuard
  alias Archeto.Nodes.StdoutFrame

  @limit 1_048_576
  @too_big {:server_close, 1009, ""}

  defp check(guard, run, event, payload) do
    ExUnit.CaptureLog.with_log(fn -> PushGuard.check(guard, run, event, payload) end) |> elem(0)
  end

  defp closed(guard, reason) do
    ExUnit.CaptureLog.with_log(fn -> PushGuard.closed(guard, reason) end) |> elem(0)
  end

  defp encoded(payload), do: byte_size(Jason.encode!(payload))

  test "an ordinary push goes as it is" do
    payload = %{"run" => "r1", "status" => 0}
    assert {_, [^payload]} = check(PushGuard.new(), "r1", "exit", payload)
  end

  test "a command's output over the limit keeps its tail" do
    # NULs grow six-fold in JSON, so a bounded output can still be over the limit
    output = :binary.copy(<<0>>, 256 * 1024) <> "the last words\n"
    payload = %{"run" => "r1", "id" => "x1", "status" => 1, "output" => output}
    assert encoded(payload) > @limit

    assert {_, [sent]} = check(PushGuard.new(), "r1", "exec.result", payload)
    assert encoded(sent) < 64 * 1024
    assert %{"run" => "r1", "id" => "x1", "status" => 1} = sent
    assert sent["output"] =~ "bytes dropped"
    assert String.ends_with?(sent["output"], "the last words\n")
  end

  test "a message still too big without its long strings keeps its scalar fields" do
    payload = %{"run" => "r1", "containers" => List.duplicate("arb-container", 100_000)}

    assert {_, [sent]} = check(PushGuard.new(), "r1", "reaped", payload)
    assert %{"run" => "r1"} = sent
    refute Map.has_key?(sent, "containers")
    assert encoded(sent) < 1_000
  end

  test "hello keeps its lists: the primary ends the runs a hello does not name" do
    runs = [%{"id" => "r1", "state" => "running"}]

    payload = %{
      "inventory" => %{"runs" => runs},
      "readiness" => %{"checks" => [%{"detail" => :binary.copy("d", 2_000_000)}]}
    }

    assert {_, [sent]} = check(PushGuard.new(), nil, "hello", payload)
    assert sent["inventory"]["runs"] == runs
    assert encoded(sent) < 64 * 1024
  end

  test "an offset frame over the limit is split, keeping every byte where it was" do
    bytes = :binary.copy("0123456789", 150_000)
    frame = StdoutFrame.encode("r1", 40, bytes)

    assert {_, frames} = check(PushGuard.new(), "r1", "stdout", {:binary, frame})

    {end_at, parts} =
      Enum.reduce(frames, {40, []}, fn {:binary, f}, {at, parts} ->
        assert {:ok, "r1", ^at, part} = StdoutFrame.decode(f)
        assert byte_size(part) <= 16 * 1024
        {at + byte_size(part), [parts, part]}
      end)

    assert end_at == 40 + byte_size(bytes)
    assert IO.iodata_to_binary(parts) == bytes
  end

  test "closed with 1009 three times, the frame it sent is replaced; others are not" do
    big = {:binary, StdoutFrame.encode_cursor("r1", "c1", :binary.copy("x", 300_000))}
    small = {:binary, StdoutFrame.encode_cursor("r2", "c1", "fine\n")}

    guard =
      Enum.reduce(1..3, PushGuard.new(), fn _, guard ->
        {guard, [^big]} = check(guard, "r1", "stdout", big)
        {guard, [^small]} = check(guard, "r2", "stdout", small)
        closed(guard, @too_big)
      end)

    assert {guard, [{:binary, marker}]} = check(guard, "r1", "stdout", big)
    assert {:ok, "r1", {:cursor, "c1"}, text} = StdoutFrame.decode(marker)
    assert text =~ "dropped 300000 bytes"
    assert {_, [^small]} = check(guard, "r2", "stdout", small)
  end

  test "a close for another reason is not held against a frame" do
    big = {:binary, StdoutFrame.encode_cursor("r1", "c1", :binary.copy("x", 300_000))}

    guard =
      Enum.reduce(1..5, PushGuard.new(), fn _, guard ->
        {guard, [^big]} = check(guard, "r1", "stdout", big)
        closed(guard, {:server_close, 1001, ""})
      end)

    assert {_, [^big]} = check(guard, "r1", "stdout", big)
  end
end
