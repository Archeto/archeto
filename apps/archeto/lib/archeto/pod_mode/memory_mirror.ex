defmodule Archeto.PodMode.MemoryMirror do
  @moduledoc """
  Pod mode's memory root (`Archeto.Config.Paths.memory_root/0`) lives on a pod-local
  volume, so it is mirrored in the `Archeto.ObjectStore` under `memory/` (K8S-14,
  bd-7n30mb; design bd-1ox9yn §2): a replacement pod on an empty volume gets its
  memory back.

    * **Pull at start.** Every object under `memory/` that is missing locally, or
      differs in size and is newer than the local file, is downloaded (and the local
      mtime set to the object's). Nothing local is overwritten when newer or deleted.
    * **Write-through.** Writers call `changed/0` after they change the root; the
      change is pushed after a short debounce (default 1 s). A periodic sweep
      (default 60 s) catches writers that did not call it. A push uploads files that
      are missing remotely, differ in size or are newer than the object, and deletes
      objects whose file is gone.
    * **No push before a successful pull.** If the store could not be read at start,
      an empty local root must not be pushed over the store's contents (the delete
      half would wipe it). The pull is retried on every sweep until it succeeds.

  In-flight `*.tmp` / `*.tmp-<n>` files (the writers' temp-then-rename) are never mirrored.
  Failures are logged and retried; the memory root stays usable.

  Options: `:name`, `:root`, `:config` (an `Archeto.ObjectStore.Config`),
  `:object_store` (module, default `Archeto.ObjectStore`; a test seam),
  `:interval_ms`, `:debounce_ms`.
  """

  use GenServer

  require Logger

  alias Archeto.Config.Paths
  alias Archeto.ObjectStore

  @prefix "memory/"
  @default_interval_ms 60_000
  @default_debounce_ms 1_000

  # ---- API -------------------------------------------------------------------------

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Tell the mirror the memory root changed. A no-op when the mirror is not running."
  @spec changed(GenServer.server()) :: :ok
  def changed(server \\ __MODULE__), do: GenServer.cast(server, :changed)

  @doc "The mirror's state (`:pulled?`, `:pushes`); synchronous, so the start-up pull has run."
  @spec state(GenServer.server()) :: %{pulled?: boolean(), pushes: non_neg_integer()}
  def state(server \\ __MODULE__), do: GenServer.call(server, :state, 30_000)

  @doc "Push now (pulling first when the start-up pull failed); returns `state/1`."
  @spec flush(GenServer.server()) :: %{pulled?: boolean(), pushes: non_neg_integer()}
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush, 60_000)

  @doc """
  Download what `root` lacks. `{:ok, %{pulled: n}}` or `{:error, reason}`.
  Options: `:config`, `:object_store`.
  """
  @spec pull(Path.t(), keyword()) :: {:ok, %{pulled: non_neg_integer()}} | {:error, term()}
  def pull(root, opts \\ []) do
    store = store(opts)

    with {:ok, objects} <- store.list(@prefix, store_opts(opts)) do
      # Any object that cannot be fetched or written fails the whole pull: a root that is
      # missing a file the store has must never count as pulled, or the next push would
      # delete that object.
      Enum.reduce_while(objects, {:ok, %{pulled: 0}}, fn object, {:ok, %{pulled: n}} ->
        case pull_one(store, root, object, opts) do
          :pulled -> {:cont, {:ok, %{pulled: n + 1}}}
          :skipped -> {:cont, {:ok, %{pulled: n}}}
          {:error, reason} -> {:halt, {:error, {object.key, reason}}}
        end
      end)
    end
  end

  @doc """
  Upload what the store lacks or has older, delete what is gone locally.
  `{:ok, %{pushed: n, deleted: m}}` or `{:error, reason}`.
  """
  @spec push(Path.t(), keyword()) ::
          {:ok, %{pushed: non_neg_integer(), deleted: non_neg_integer()}} | {:error, term()}
  def push(root, opts \\ []) do
    store = store(opts)
    local = local_files(root)

    with {:ok, objects} <- store.list(@prefix, store_opts(opts)) do
      remote = Map.new(objects, &{&1.key, &1})

      pushed =
        Enum.count(local, fn {rel, stat} ->
          needs_push?(remote[@prefix <> rel], stat) and
            push_one(store, root, rel, opts) == :ok
        end)

      deleted =
        remote
        |> Map.keys()
        |> Enum.map(&{&1, String.replace_prefix(&1, @prefix, "")})
        # A key pull skipped as unsafe is kept, never deleted silently.
        |> Enum.filter(fn {_key, rel} -> safe_rel?(rel) and not Map.has_key?(local, rel) end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.count(&(store.delete(&1, store_opts(opts)) == :ok))

      {:ok, %{pushed: pushed, deleted: deleted}}
    end
  end

  # ---- server ----------------------------------------------------------------------

  @impl true
  def init(opts) do
    state = %{
      root: Keyword.get_lazy(opts, :root, &Paths.memory_root/0),
      opts: Keyword.take(opts, [:config, :object_store]),
      interval_ms: Keyword.get(opts, :interval_ms, @default_interval_ms),
      debounce_ms: Keyword.get(opts, :debounce_ms, @default_debounce_ms),
      pulled?: false,
      pushes: 0,
      timer: nil
    }

    File.mkdir_p(state.root)
    {:ok, state, {:continue, :pull}}
  end

  @impl true
  def handle_continue(:pull, state) do
    state = ensure_pulled(state)
    Process.send_after(self(), :sweep, state.interval_ms)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:changed, %{timer: nil} = state),
    do: {:noreply, %{state | timer: Process.send_after(self(), :push, state.debounce_ms)}}

  def handle_cast(:changed, state), do: {:noreply, state}

  @impl true
  def handle_call(:state, _from, state), do: {:reply, view(state), state}

  def handle_call(:flush, _from, state) do
    state = do_push(ensure_pulled(state))
    {:reply, view(state), state}
  end

  @impl true
  def handle_info(:push, state), do: {:noreply, do_push(%{state | timer: nil})}

  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, state.interval_ms)
    {:noreply, state |> ensure_pulled() |> do_push()}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp view(state), do: Map.take(state, [:pulled?, :pushes])

  defp ensure_pulled(%{pulled?: true} = state), do: state

  defp ensure_pulled(state) do
    case pull(state.root, state.opts) do
      {:ok, %{pulled: n}} ->
        if n > 0, do: Logger.info("pod mode: restored #{n} memory file(s) from the object store")
        %{state | pulled?: true}

      {:error, reason} ->
        Logger.warning(
          "pod mode: memory root not restored from the object store (#{inspect(reason)}); " <>
            "write-through is held until it is"
        )

        state
    end
  end

  defp do_push(%{pulled?: false} = state), do: state

  defp do_push(state) do
    case push(state.root, state.opts) do
      {:ok, %{pushed: 0, deleted: 0}} ->
        state

      {:ok, _changed} ->
        %{state | pushes: state.pushes + 1}

      {:error, reason} ->
        Logger.warning("pod mode: memory write-through failed (#{inspect(reason)}); will retry")
        state
    end
  end

  # ---- file/object comparison ------------------------------------------------------

  defp store(opts), do: Keyword.get(opts, :object_store, ObjectStore)
  defp store_opts(opts), do: Keyword.take(opts, [:config])

  defp pull_one(store, root, object, opts) do
    rel = String.replace_prefix(object.key, @prefix, "")
    path = Path.join(root, rel)

    if safe_rel?(rel) and needs_pull?(path, object) do
      with {:ok, body} <- store.get(object.key, store_opts(opts)),
           :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- write_atomic(path, body) do
        if object.last_modified, do: File.touch(path, DateTime.to_unix(object.last_modified))
        :pulled
      else
        {:error, reason} -> {:error, reason}
      end
    else
      :skipped
    end
  end

  defp needs_pull?(path, object) do
    case File.stat(path, time: :posix) do
      {:error, _} ->
        true

      {:ok, %{size: size}} when size == object.size ->
        false

      {:ok, %{mtime: mtime}} ->
        object.last_modified != nil and DateTime.to_unix(object.last_modified) > mtime
    end
  end

  defp needs_push?(nil, _stat), do: true
  defp needs_push?(%{size: size}, %{size: local_size}) when size != local_size, do: true
  defp needs_push?(%{last_modified: nil}, _stat), do: false
  defp needs_push?(%{last_modified: at}, %{mtime: mtime}), do: mtime > DateTime.to_unix(at)

  defp push_one(store, root, rel, opts) do
    with {:ok, body} <- File.read(Path.join(root, rel)),
         :ok <- store.put(@prefix <> rel, body, store_opts(opts)) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("pod mode: could not mirror memory file #{rel}: #{inspect(reason)}")
        :error
    end
  end

  # The writers' temp-then-rename files are never mirrored.
  defp local_files(root) do
    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.flat_map(fn path ->
      rel = Path.relative_to(path, root)

      case File.stat(path, time: :posix) do
        {:ok, %{type: :regular} = stat} ->
          if tmp?(rel) or not ObjectStore.valid_key?(@prefix <> rel),
            do: [],
            else: [{rel, stat}]

        _ ->
          []
      end
    end)
    |> Map.new()
  end

  defp tmp?(rel), do: Regex.match?(~r/\.tmp(-\d+)?\z/, rel)

  defp safe_rel?(rel), do: ObjectStore.valid_key?(@prefix <> rel)

  defp write_atomic(path, body) do
    tmp = path <> ".#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.write(tmp, body),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error ->
        File.rm(tmp)
        error
    end
  end
end
