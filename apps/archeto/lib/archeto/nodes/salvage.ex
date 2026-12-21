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
      into a finished one (but see the `node_lost` stamp below);
    * the home clone exists (or can be rebuilt from its mirror).

  A `:review` run's context carries `read_only?: true`, as its session context does, so its
  checkout upload is refused (403) rather than ingested into the implementer's home clone.

  A cluster node with **no session at all** is answered too (`context_for_node/3`, bd-19pjjy): after
  a primary restart (or a fence) a pod's snapshotter can upload its final checkpoint before the
  node's controller has reconnected, and it authenticates with the node's own credential, not
  through the session. The same live-row-on-this-node test applies, with cluster-ness read from
  the persisted node's `kind`.

  A run `Nodes.Recovery` stamped `node_lost` at its settle deadline (the controller reconnected
  after the stamp, so its `hello` got `unknown`) is taken as well, until a resume of the task
  has started (bd-19pjjy; `abandoned_unresumed?/1`). Any other finished run is refused.

  A machine node (podman) is not affected: it reports `retained` and is recovered by the
  recovery path, whose context only the session hands out.

  `opts[:context_fun]` (`Run.t() -> {:ok, ctx} | {:error, term()}`, default
  `Nodes.Recovery.context/1`) is for tests; so is `config :archeto, :nodes_salvage,
  context_fun: fun`.
  """

  alias Archeto.Nodes.Node
  alias Archeto.Nodes.Recovery
  alias Archeto.Nodes.Session
  alias Archeto.Workers.Run
  alias Archeto.Workers.RunState

  require Ash.Query

  @spec context(pid(), String.t(), keyword()) :: {:ok, map()} | :error
  def context(session, run_id, opts \\ []) when is_pid(session) and is_binary(run_id) do
    with %{node_id: node_id, caps: caps} <- Session.snapshot(session),
         true <- cluster?(caps) do
      salvage(run_id, node_id, opts)
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  @doc """
  The same answer for a node that has **no session** (bd-19pjjy): its controller has not
  reconnected since the primary restarted, but a pod's snapshotter uploads on its own, with the
  node's own credential, and its SIGTERM salvage is the only copy of the work. Cluster-ness is
  then the persisted node's `kind` (what its last `hello` said), and the run's live row must name
  that node exactly as above.
  """
  @spec context_for_node(Node.t() | nil, String.t(), keyword()) :: {:ok, map()} | :error
  def context_for_node(node, run_id, opts \\ [])

  def context_for_node(%Node{id: node_id, kind: "cluster"}, run_id, opts) when is_binary(run_id),
    do: salvage(run_id, node_id, opts)

  def context_for_node(_node, _run_id, _opts), do: :error

  defp salvage(run_id, node_id, opts) do
    with {:ok, %Run{} = run} <- live_row_on(run_id, node_id),
         {:ok, ctx} <- context_fun(opts).(run) do
      # A ReviewGate pod's clone is read-only (bd-cgdhlu), but `Recovery.context/1` names the
      # implementer's home clone for it: the upload endpoint refuses its checkout (403).
      {:ok, if(run.kind == :review, do: Map.put(ctx, :read_only?, true), else: ctx)}
    else
      _ -> :error
    end
  end

  defp cluster?(%{"backend" => "k8s"}), do: true
  defp cluster?(_caps), do: false

  defp live_row_on(run_id, node_id) do
    case Ash.get(Run, run_id) do
      {:ok, %Run{node_id: ^node_id, state: state} = run} when is_binary(node_id) ->
        if RunState.live?(state) or abandoned_unresumed?(run),
          do: {:ok, run},
          else: :error

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  # bd-19pjjy: `Nodes.Recovery` stamps a run it could not reach at its settle deadline
  # (`stamp_node_lost/2`: `finished` / `interrupted` / `stop_category: "node_lost"`) while the
  # fenced pod is still alive on the node: the controller reconnects after the stamp, its hello
  # gets `unknown`, and the pod's SIGTERM salvage is the only copy of the work past the periodic
  # checkpoint. Such a row still takes the node's final upload until a resume has begun: no
  # later run of the task exists. A run that ended any other way, or one a resume followed, is
  # not taken.
  defp abandoned_unresumed?(%Run{state: :finished, outcome: :interrupted} = run)
       when run.stop_category == "node_lost" do
    inserted_at = run.inserted_at

    later =
      Run
      |> Ash.Query.filter(
        task_id == ^run.task_id and id != ^run.id and inserted_at > ^inserted_at
      )
      |> Ash.Query.limit(1)
      |> Ash.read!()

    later == []
  end

  defp abandoned_unresumed?(_run), do: false

  defp context_fun(opts) do
    Keyword.get_lazy(opts, :context_fun, fn ->
      :archeto
      |> Application.get_env(:nodes_salvage, [])
      |> Keyword.get(:context_fun, &Recovery.context/1)
    end)
  end
end
