defmodule Archeto.NodeAgent.K8s.LogFollowerLongLineTest do
  # bd-z516ip: one stdout line over the node socket's frame limit (1 MiB) closed the socket
  # with 1009. The follower cuts such a line into frames with a cursor each, exact across a
  # resume in the middle of the line, for the pod log and for the event feed.
  use ExUnit.Case, async: true

  alias Archeto.NodeAgent.K8s.LogFollower
  alias Archeto.Nodes.StdoutFrame
  alias Archeto.Test.FakeK8sApi

  @run "run-1"
  @pod "pod-1"
  @frame_bytes 16 * 1024
  @line_bytes 3 * 1024 * 1024

  setup do
    env = FakeK8sApi.start!(namespace: "arb")
    FakeK8sApi.put_pod(env.api, %{"metadata" => %{"name" => @pod, "labels" => %{}}})
    {:ok, env}
  end

  # Distinct all the way through, so a lost, repeated or reordered piece shows.
  defp long_line do
    1..600_000
    |> Enum.map_join(",", &Integer.to_string/1)
    |> binary_part(0, @line_bytes)
  end

  defp follower(env, opts) do
    me = self()

    {:ok, pid} =
      LogFollower.start(
        [
          run: @run,
          pod: @pod,
          client: env.client,
          owner: me,
          emit: fn frame -> send(me, {:frame, self(), frame}) end,
          retry_ms: 10
        ] ++ opts
      )

    on_exit(fn -> if Process.alive?(pid), do: LogFollower.stop(pid) end)
    pid
  end

  defp frame!(pid) do
    assert_receive {:frame, ^pid, frame}, 5_000
    assert byte_size(frame) < 1_048_576
    assert {:ok, @run, {:cursor, cursor}, bytes} = StdoutFrame.decode(frame)
    assert byte_size(bytes) <= @frame_bytes
    {cursor, bytes}
  end

  # Takes and acknowledges frames until the one that ends a line.
  defp through_newline(pid, acc \\ []) do
    {cursor, bytes} = frame!(pid)
    LogFollower.ack(pid, cursor)
    acc = [{cursor, bytes} | acc]

    if :binary.last(bytes) == ?\n,
      do: Enum.reverse(acc),
      else: through_newline(pid, acc)
  end

  # `n` frames, acknowledged.
  defp take(pid, n) do
    for _ <- 1..n do
      {cursor, bytes} = frame!(pid)
      LogFollower.ack(pid, cursor)
      {cursor, bytes}
    end
  end

  defp joined(frames), do: frames |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()

  # `==` on megabytes would have ExUnit diff them on a failure.
  defp assert_same!(got, want) do
    assert got == want,
           "got #{byte_size(got)} bytes, want #{byte_size(want)}; " <>
             "they agree on the first #{:binary.longest_common_prefix([got, want])}"
  end

  defp unique_cursors!(frames) do
    cursors = Enum.map(frames, &elem(&1, 0))
    assert cursors == Enum.uniq(cursors)
  end

  describe "the pod log" do
    test "a 3 MiB line goes out in order, once, in frames under the limit", %{api: api} = env do
      line = long_line()
      FakeK8sApi.push_log(api, @pod, line)
      pid = follower(env, [])

      frames = through_newline(pid)
      assert_same!(joined(frames), line <> "\n")
      unique_cursors!(frames)
      refute_receive {:frame, ^pid, _}, 100
    end

    test "a follower started on a cursor in the middle of a line sends only the rest",
         %{api: api} = env do
      line = long_line()
      FakeK8sApi.push_log(api, @pod, "first")
      FakeK8sApi.push_log(api, @pod, line)
      FakeK8sApi.push_log(api, @pod, "after")
      pid = follower(env, window_bytes: 4 * @frame_bytes)

      head = take(pid, 5)
      {cursor, _} = List.last(head)
      LogFollower.stop(pid)

      # a restarted controller knows only the cursor the primary holds
      pid = follower(env, cursor: cursor)
      tail = through_newline(pid)

      # the line's last piece and "after\n" may have been packed into one frame
      rest = if String.ends_with?(joined(tail), "after\n"), do: [], else: through_newline(pid)

      assert_same!(joined(head ++ tail ++ rest), "first\n" <> line <> "\nafter\n")
      unique_cursors!(head ++ tail ++ rest)
    end

    test "frames lost in the middle of a line are sent again from where the primary stands",
         %{api: api} = env do
      line = long_line()
      FakeK8sApi.push_log(api, @pod, line)
      pid = follower(env, window_bytes: 8 * @frame_bytes)

      taken = take(pid, 3)
      {held, _} = List.last(taken)

      # the next frames are on the wire when the connection drops
      for _ <- 1..3, do: frame!(pid)
      flush_frames(pid)
      LogFollower.attach(pid, held)

      rest = through_newline(pid)
      assert_same!(joined(taken ++ rest), line <> "\n")
    end

    test "the worker ending in the middle of a line loses and repeats nothing",
         %{api: api} = env do
      line = long_line()
      FakeK8sApi.push_log(api, @pod, line)
      pid = follower(env, window_bytes: 4 * @frame_bytes)

      head = take(pid, 2)
      # cuts the reader with pieces still held; the tail is read again from the position
      LogFollower.finish(pid)
      tail = through_newline(pid)

      assert_same!(joined(head ++ tail), line <> "\n")
      assert_receive {:log_drained, @run, final}, 5_000
      assert final == tail |> List.last() |> elem(0)
    end
  end

  describe "the event feed" do
    defp ship(pid, bytes, from \\ 0) do
      chunk_size = 64 * 1024

      from
      |> Stream.iterate(&(&1 + chunk_size))
      |> Enum.take_while(&(&1 < byte_size(bytes)))
      |> Enum.each(fn at ->
        chunk = binary_part(bytes, at, min(chunk_size, byte_size(bytes) - at))
        assert {:ok, _} = LogFollower.push_events(pid, at, chunk, false)
      end)
    end

    test "a 3 MiB line goes out in order, once, in frames under the limit", env do
      line = long_line()
      pid = follower(env, source: :events)
      shipper = Task.async(fn -> ship(pid, line <> "\n") end)

      frames = through_newline(pid)
      Task.await(shipper, 30_000)
      assert_same!(joined(frames), line <> "\n")
      unique_cursors!(frames)
      refute_receive {:frame, ^pid, _}, 100
    end

    test "a follower started on a cursor in the middle of a line sends only the rest", env do
      bytes = "first\n" <> long_line() <> "\nafter\n"
      pid = follower(env, source: :events, window_bytes: 4 * @frame_bytes)

      spawn(fn -> ship(pid, bytes) end)
      head = take(pid, 5)
      {cursor, _} = List.last(head)
      LogFollower.stop(pid)

      pid = follower(env, source: :events, cursor: cursor)
      # the pod's next chunk is past what this follower holds: it is told where to resume
      assert {:gap, next} = LogFollower.push_events(pid, byte_size(bytes), "x", false)
      shipper = Task.async(fn -> ship(pid, bytes, next) end)

      tail = through_newline(pid)

      after_frames =
        if String.ends_with?(joined(tail), "after\n"), do: [], else: through_newline(pid)

      Task.await(shipper, 30_000)

      assert_same!(joined(head ++ tail ++ after_frames), bytes)
      unique_cursors!(head ++ tail ++ after_frames)
    end

    test "frames lost in the middle of a line are sent again from where the primary stands",
         env do
      line = long_line()
      pid = follower(env, source: :events, window_bytes: 8 * @frame_bytes)
      shipper = Task.async(fn -> ship(pid, line <> "\n") end)

      taken = take(pid, 3)
      {held, _} = List.last(taken)
      for _ <- 1..3, do: frame!(pid)
      flush_frames(pid)
      LogFollower.attach(pid, held)

      rest = through_newline(pid)
      Task.await(shipper, 30_000)
      assert_same!(joined(taken ++ rest), line <> "\n")
    end
  end

  # Drops what is already on the wire.
  defp flush_frames(pid) do
    receive do
      {:frame, ^pid, _} -> flush_frames(pid)
    after
      100 -> :ok
    end
  end
end
