defmodule Archeto.Nodes.Salvage do
  @moduledoc """
  Whose upload the primary takes for a **cluster** run its session holds no stream for
  (bd-zeyh6x).

  `Archeto.Nodes.Session.checkout_context/2` accepts a node's checkpoint and transcript
  uploads for a run only while the session holds the run's stream or a recovery for it is
  `:pulling`. A cluster node (the k8s backend) breaks both: after a primary restart the new
  session holds no stream for the run until a new Worker adopts it (bd-671hxe: the run is
  held meanwhile, or `unknown` to a primary with no live row for it), the backend reports
  `inventory.retained: []`, and a cluster run's collect waits for its pod's `exit`
  (`:settling`), never `:pulling`. The pod's snapshotter, which is the only copy of the work
  off the pod's `emptyDir`, would then get 404 for its periodic and its SIGTERM salvage
  upload, and the run would fall back to an older checkpoint (or to none).

  `context/3` answers with the same context `Nodes.Recovery.context/1` builds for a
  recovery (the ticket's home clone, branch and base) when all of this holds:

    * the session's node is a cluster node (`caps.backend == "k8s"`);
    * the run's persisted `worker_runs` row is **live** and names **this** node (the same
      test the `hold` verdict uses): a node cannot upload into a run another node holds, nor
      into a finished one;
    * the home clone exists (or can be rebuilt from its mirror).

  A `:review` run's context carries `read_only?: true`, as its session context does, so its
  checkout upload is refused (403) rather than ingested into the implementer's home clone.

  A machine node (podman) is not affected: it reports `retained` and is recovered by the
  recovery path, whose context only the session hands out.

  `opts[:context_fun]` (`Run.t() -> {:ok, ctx} | {:error, term()}`, default
  `Nodes.Recovery.context/1`) is for tests; so is `config :archeto, :nodes_salvage,
  context_fun: fun`.
  """

  alias Archeto.Nodes.Recovery
  alias Archeto.Nodes.Session
  alias Archeto.Workers.Run
  alias Archeto.Workers.RunState

  @spec context(pid(), String.t(), keyword()) :: {:ok, map()} | :error
  def context(session, run_id, opts \\ []) when is_pid(session) and is_binary(run_id) do
    with %{node_id: node_id, caps: caps} <- Session.snapshot(session),
         true <- cluster?(caps),
         {:ok, %Run{} = run} <- live_row_on(run_id, node_id),
         {:ok, ctx} <- context_fun(opts).(run) do
      # A ReviewGate pod's clone is read-only (bd-cgdhlu), but `Recovery.context/1` names the
      # implementer's home clone for it: the upload endpoint refuses its checkout (403).
      {:ok, if(run.kind == :review, do: Map.put(ctx, :read_only?, true), else: ctx)}
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  defp cluster?(%{"backend" => "k8s"}), do: true
  defp cluster?(_caps), do: false

  defp live_row_on(run_id, node_id) do
    case Ash.get(Run, run_id) do
      {:ok, %Run{node_id: ^node_id, state: state} = run} when is_binary(node_id) ->
        if RunState.live?(state), do: {:ok, run}, else: :error

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp context_fun(opts) do
    Keyword.get_lazy(opts, :context_fun, fn ->
      :archeto
      |> Application.get_env(:nodes_salvage, [])
      |> Keyword.get(:context_fun, &Recovery.context/1)
    end)
  end
end
