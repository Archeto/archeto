defmodule Archeto.Worker.RunLogStore.FlusherTest do
  # K8S-10 (bd-6847w4): the live-flush loop. async: false — application env.
  use ExUnit.Case, async: false

  alias Archeto.ObjectStore
  alias Archeto.ObjectStore.Config
  alias Archeto.Worker.{OutputLog, PromptLog, RunLogStore}
  alias Archeto.Worker.RunLogStore.Flusher

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {:ok, config} =
      Config.from_env(%{"WARDMAST_OBJECT_STORE_PATH" => Path.join(dir, "store")})

    prev_root = Application.get_env(:archeto, :output_log_root)
    prev_store = Application.get_env(:archeto, RunLogStore)
    Application.put_env(:archeto, :output_log_root, Path.join(dir, "logs"))
    Application.put_env(:archeto, RunLogStore, enabled: true, object_store: config)

    on_exit(fn ->
      if prev_root,
        do: Application.put_env(:archeto, :output_log_root, prev_root),
        else: Application.delete_env(:archeto, :output_log_root)

      if prev_store,
        do: Application.put_env(:archeto, RunLogStore, prev_store),
        else: Application.delete_env(:archeto, RunLogStore)
    end)

    name = :"flusher_#{System.unique_integer([:positive])}"

    %{
      run_id: "run-#{System.unique_integer([:positive])}",
      opts: [config: config],
      name: name
    }
  end

  test "a live run's segments appear in the store within the flush interval", ctx do
    start_supervised!({Flusher, name: ctx.name, interval_ms: 20, notify: self()})
    {:ok, h} = OutputLog.open(ctx.run_id)
    :ok = Flusher.register(ctx.run_id, ctx.name)

    OutputLog.append(h, "first")
    assert_receive {:run_log_flushed, run_id, key1}, 2_000
    assert run_id == ctx.run_id
    assert {:ok, "first\n"} = ObjectStore.get(key1, ctx.opts)

    OutputLog.append(h, "second")
    assert_receive {:run_log_flushed, _, key2}, 2_000
    assert key2 != key1
    assert {:ok, "second\n"} = ObjectStore.get(key2, ctx.opts)
    OutputLog.close(h)
  end

  test "a prompt written during the run is synced", ctx do
    start_supervised!({Flusher, name: ctx.name, interval_ms: 60_000, notify: self()})
    :ok = Flusher.register(ctx.run_id, ctx.name)
    :ok = PromptLog.write(ctx.run_id, "hello agent")

    :ok = Flusher.flush_all(ctx.name)

    assert {:ok, "hello agent"} = ObjectStore.get(RunLogStore.prompt_key(ctx.run_id), ctx.opts)
  end

  test "a registering process that dies gets a final flush", ctx do
    start_supervised!({Flusher, name: ctx.name, interval_ms: 60_000, notify: self()})
    {:ok, h} = OutputLog.open(ctx.run_id)
    OutputLog.append(h, "last words")
    test = self()

    pid =
      spawn(fn ->
        :ok = Flusher.register(ctx.run_id, ctx.name)
        send(test, :registered)

        receive do
          :die -> :ok
        end
      end)

    assert_receive :registered
    ref = Process.monitor(pid)
    send(pid, :die)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    assert_receive {:run_log_flushed, _, key}, 2_000
    assert {:ok, "last words\n"} = ObjectStore.get(key, ctx.opts)
  end

  test "an unregistered run is no longer flushed", ctx do
    start_supervised!({Flusher, name: ctx.name, interval_ms: 60_000, notify: self()})
    {:ok, h} = OutputLog.open(ctx.run_id)
    :ok = Flusher.register(ctx.run_id, ctx.name)
    :ok = Flusher.unregister(ctx.run_id, ctx.name)
    OutputLog.append(h, "x")

    :ok = Flusher.flush_all(ctx.name)

    refute_received {:run_log_flushed, _, _}
  end

  test "register/unregister are no-ops when no Flusher is running", ctx do
    assert :ok = Flusher.register(ctx.run_id, :no_such_flusher)
    assert :ok = Flusher.unregister(ctx.run_id, :no_such_flusher)
  end
end
