defmodule Archeto.Nodes.Recovery do
  @moduledoc """
  Restart recovery for runs on nodes (`docs/design/remote-workers.md` §10.4–10.5).

  Since bd-4p1vui a remote run survives a primary restart by **Worker adoption**
  (§10.4.3): for each run, `await/1` first asks `Archeto.Nodes.Adoption.attempt/3`, and a
  new Worker takes the run the node held over (same row, same container). Only a run
  that is not adopted is collected as below, in the same task: adopted or collected,
  never both.

  When the primary comes back, every node reconnects with a new `boot_epoch`; the agent
  quiesces the runs the new primary does not know (`Archeto.NodeAgent.Run.quiesce/1`),
  keeping their snapshot, bundle and transcripts locally, and reports them
  `retained`. `await/1` is what makes the primary take that work **before**
  anything acts on the stale rows. It is the first step of the boot sweep
  (`Archeto.Boot.ReconcileSweep`), ahead of `Workers.Reconciler`'s orphan sweep
  and of `Boot.ResumeGate` opening; otherwise a resume provisions from a home
  clone that lacks the work and can race a container that is still running
  (bd-aowisc §6.3).

  A node's hello can arrive before this has run. The session answers it from the
  persisted row (`hold`, see `Archeto.Nodes.Session`): the agent keeps the container
  running until it is adopted or `recover` below quiesces it, so it is never told
  "unknown run" for a run with a live row on it.

  For every run in a live state with a `node_id` (and no live Worker) it waits, in
  parallel across nodes and (bd-5wehpj) across one node's runs, for the node's session to be connected, then asks the
  session to `recover` the run (`Archeto.Nodes.Session.recover/4`): the agent uploads
  the transcripts, then the checkout bundle, through the ordinary upload endpoints,
  which accept them for the run because the recovery context says so. The
  checkout lands in the run's home clone through the §9 quarantine, so the run
  then resumes like a local interrupted run.

  ## Budget (U17)

  Per node `:node_timeout_ms` (default 60 s), all nodes `:total_timeout_ms`
  (default 90 s). `Boot.ResumeGate` holds the scheduler closed for 10 minutes, far
  above that, and the sweep Task is a supervised child that runs while the web
  endpoint starts, so nodes can connect while it waits. Nothing here blocks past
  the budget: a run that was not recovered is `{:unreachable, reason}` and the
  sweep goes on.

  ## What an unreachable run becomes

    * the node never reconnected (`:timeout`, `:not_connected`, no session): the
      run is stamped `interrupted` / `stop_category: "node_lost"`, "node lost:
      <name>" (§10.3): not `failed`, no resume attempt consumed. It degrades to
      the last checkpoint in the home clone, and the node's own reaper removes
      leftovers later.
    * the node is reachable but has nothing for the run (`:not_on_node`), an upload
      was refused, or the home clone is gone: the row is left to
      `Workers.Reconciler` ("server restarted"), which also resumes it.

  ## Options

  `:primary?` (default `SingleInstance.primary?/0`; `false` skips), `:node_timeout_ms`,
  `:total_timeout_ms`, `:context_fun` (`run -> {:ok, ctx} | {:error, reason}`,
  default `context/1`), and for adoption `:adopt?` (default
  `Archeto.Nodes.Adoption.enabled?/0`) and `:adopt_fun` (default
  `Archeto.Worker.Dispatch.adopt/2`).
  """

  alias Archeto.Nodes
  alias Archeto.Nodes.{Adoption, HomeBundles, Node, Registry, Session}
  alias Archeto.Tasks.{Issue, Workspace}
  alias Archeto.Worker.{BranchNamer, PrivateClone, Worktree}
  alias Archeto.Workers.{Run, RunState}

  require Ash.Query
  require Logger

  @default_node_timeout_ms 60_000
  @default_total_timeout_ms 90_000
  @default_adopt_timeout_ms 30_000
  # How many of one node's runs are recovered at once (`:recover_concurrency`).
  @default_recover_concurrency 8
  # bd-zeyh6x: a cluster node's quiesced pod keeps uploading its salvage checkpoint for the pod's
  # grace period (`grace_s` 120 s, minus the snapshotter's margin). Its run is settled when the
  # pod's `exit` arrives, not at the machine-node budget, or the row would be stamped `node_lost`
  # (and the upload refused) while the work is still on its way.
  @default_cluster_settle_ms 150_000

  @type outcome :: :adopted | :collected | {:unreachable, term()}

  @doc "Recover the runs nodes hold. See the moduledoc. Returns `{:ok, %{run_id => outcome}}`."
  @spec await(keyword()) :: {:ok, %{String.t() => outcome()} | :skipped}
  def await(opts \\ []) do
    if Keyword.get_lazy(opts, :primary?, &Archeto.SingleInstance.primary?/0) do
      {:ok, recover_all(opts)}
    else
      {:ok, :skipped}
    end
  rescue
    e ->
      # The sweep must go on: whatever is not recovered degrades to the last checkpoint.
      Logger.warning("Nodes.Recovery: await failed: #{Exception.message(e)}")
      {:ok, %{}}
  end

  # ---- the runs and their nodes -----------------------------------------------------

  defp recover_all(opts) do
    case remote_runs() do
      [] ->
        %{}

      runs ->
        started = now()
        total_ms = Keyword.get(opts, :total_timeout_ms, @default_total_timeout_ms)
        node_ms = Keyword.get(opts, :node_timeout_ms, @default_node_timeout_ms)
        cluster_ms = Keyword.get(opts, :cluster_settle_ms, @default_cluster_settle_ms)
        by_node = Enum.group_by(runs, & &1.node_id)

        # A cluster node's budget is its own (the pod's grace period); machine nodes keep
        # theirs, and the backstop is the latest of them.
        node_deadlines =
          Map.new(by_node, fn {node_id, _} ->
            budget = if cluster_node?(node_id), do: cluster_ms, else: min(total_ms, node_ms)
            {node_id, started + budget}
          end)

        deadline = Enum.max([started + total_ms | Map.values(node_deadlines)])

        by_node
        |> Enum.map(fn {node_id, node_runs} ->
          node_deadline = Map.fetch!(node_deadlines, node_id)

          task =
            Task.Supervisor.async_nolink(Archeto.TaskSupervisor, fn ->
              recover_node(node_id, node_runs, node_deadline, opts)
            end)

          {task, node_id, node_runs}
        end)
        |> collect(deadline)
        |> Enum.reduce(%{}, &Map.merge/2)
    end
  end

  defp cluster_node?(node_id) do
    match?(%Node{kind: "cluster"}, Nodes.get_node(node_id))
  rescue
    _ -> false
  end

  defp remote_runs do
    live = Enum.filter(RunState.states(), &RunState.live?/1)

    Run
    |> Ash.Query.filter(state in ^live and not is_nil(node_id))
    |> Ash.read!()
    |> Enum.reject(&(not is_nil(Archeto.Worker.whereis(&1.task_id))))
  end

  @doc """
  The runs of `task_id` a node still has and the primary has not taken back
  (bd-4ic681): live `worker_runs` rows with a `node_id` that a connected node's
  session claims (`Archeto.Nodes.Session.claims/1`: running, told `hold`, retained,
  being recovered), and, while the boot sweep is still running (`Boot.ResumeGate`
  closed, `:gate_open?` overrides), every such row, connected node or not: until
  `await/1` has settled it, it is Recovery's. A session that does not answer is
  taken to still have every live row on its node.

  A resume of the ticket waits for these to be collected (`Archeto.Worker.Dispatch`):
  started now, it would provision from a home clone that lacks their work and could
  race a container that is still running (§10.5). Each is `%{run, node_id, node,
  state}`, `state` one of `:running | :held | :retained | :recovering |
  :unanswered | :awaiting_recovery`.
  """
  @spec pending_collect(String.t(), keyword()) :: [map()]
  def pending_collect(task_id, opts \\ []) when is_binary(task_id) do
    case live_remote_rows(task_id) do
      [] ->
        []

      rows ->
        claims = session_claims(rows)
        gate_open? = Keyword.get_lazy(opts, :gate_open?, &Archeto.Boot.ResumeGate.open?/0)

        for row <- rows,
            {node_id, state} = claim(claims, row, gate_open?),
            state != nil do
          %{run: row.id, node_id: node_id, node: node_name(node_id), state: state}
        end
    end
  end

  defp claim(claims, row, gate_open?) do
    case Map.fetch(claims, row.id) do
      {:ok, claim} -> claim
      :error when gate_open? -> {row.node_id, nil}
      :error -> {row.node_id, :awaiting_recovery}
    end
  end

  defp live_remote_rows(task_id) do
    live = Enum.filter(RunState.states(), &RunState.live?/1)

    Run
    |> Ash.Query.filter(task_id == ^task_id and state in ^live and not is_nil(node_id))
    |> Ash.read!()
  end

  # `run => {node_id, state}` across every connected node.
  defp session_claims(rows) do
    Enum.reduce(Registry.list(), %{}, fn {pid, node_id}, acc ->
      claims =
        try do
          Session.claims(pid)
        catch
          :exit, _ -> for %{node_id: ^node_id, id: id} <- rows, into: %{}, do: {id, :unanswered}
        end

      Map.merge(acc, Map.new(claims, fn {run, state} -> {run, {node_id, state}} end))
    end)
  end

  @doc """
  The runs on a node that `report` (what `await/1` returned) did not account for:
  still live, still without a Worker, and with no outcome here. They belong to
  Recovery, so the Reconciler leaves them (and their tickets) alone and the next
  boot's `await/1` takes them again. A run with any outcome is settled: collected,
  stamped `node_lost`, or (`:not_on_node` and the like) left to the Reconciler, as
  the moduledoc says.
  """
  @spec unsettled(%{String.t() => outcome()}) :: [Run.t()]
  def unsettled(report) when is_map(report),
    do: Enum.reject(remote_runs(), &Map.has_key?(report, &1.id))

  # A node task that overruns the total budget (its own deadline is the earlier of the
  # two, so this is the backstop) is killed and its runs treated as a node that did not
  # come back: stamped `node_lost`, rather than left unaccounted for.
  defp collect(entries, deadline) do
    wait = max(deadline - now(), 0) + 500
    by_task = Map.new(entries, fn {task, node_id, runs} -> {task.ref, {node_id, runs}} end)

    entries
    |> Enum.map(&elem(&1, 0))
    |> Task.yield_many(wait)
    |> Enum.map(fn
      {_task, {:ok, result}} ->
        result

      {task, _} ->
        Task.shutdown(task, :brutal_kill)
        {node_id, runs} = Map.fetch!(by_task, task.ref)
        results = Map.new(runs, &{&1.id, after_kill(&1)})
        mark_lost(node_id, runs, results)
        results
    end)
  end

  # bd-4p1vui (§10.4.6 F12): a run the killed task had handed to a new Worker stays adopted.
  # One it was still handing over (its Worker's session had not attached it) goes back to its
  # node's hold first, so no Worker is left adopting a run stamped `node_lost` here.
  defp after_kill(run) do
    if Adoption.abandon_unattached(run) == :ok do
      Logger.warning(
        "Nodes.Recovery: the budget ran out while run #{run.id} (#{run.task_id}) was being " <>
          "adopted; the adoption is undone"
      )
    end

    if Adoption.adopted?(run), do: :adopted, else: {:unreachable, :timeout}
  end

  # ---- one node ---------------------------------------------------------------------

  defp recover_node(node_id, runs, deadline, opts) do
    case wait_for_session(node_id, deadline) do
      {:ok, pid} ->
        results = recover_runs(pid, runs, deadline, opts)
        mark_lost(node_id, runs, results)
        results

      {:error, reason} ->
        results = Map.new(runs, &{&1.id, {:unreachable, reason}})
        mark_lost(node_id, runs, results)
        results
    end
  end

  # bd-5wehpj: a node's runs are recovered together, not one after another. Run one at a
  # time, the first run's adopt (up to `@default_adopt_timeout_ms`, longer than the node's
  # budget allows a second one) used up the time the others needed, and a run adopted last
  # was collected instead. Each run gets its own adopt deadline from the same start. The
  # budget backstop (`collect/2`) kills this task and the linked ones with it; the runs it
  # cut off are settled by `after_kill/1`.
  defp recover_runs(pid, runs, deadline, opts) do
    max_concurrency =
      max(Keyword.get(opts, :recover_concurrency, @default_recover_concurrency), 1)

    # Linked to this task, so the backstop's kill takes them down with it; a crash in one
    # takes this task down, as it did when the runs were taken one by one.
    runs
    |> Task.async_stream(&{&1.id, recover_run(pid, &1, deadline, opts)},
      max_concurrency: max_concurrency,
      timeout: :infinity
    )
    |> Map.new(fn {:ok, {id, outcome}} -> {id, outcome} end)
  end

  # The session exists once the node has connected; a quiet node is waited for on the
  # `nodes` topic rather than polled.
  defp wait_for_session(node_id, deadline) do
    Phoenix.PubSub.subscribe(Archeto.PubSub, Nodes.topic())

    try do
      await_connected(node_id, deadline)
    after
      Phoenix.PubSub.unsubscribe(Archeto.PubSub, Nodes.topic())
    end
  end

  defp await_connected(node_id, deadline) do
    case connected_session(node_id) do
      {:ok, pid} ->
        {:ok, pid}

      :error ->
        remaining = deadline - now()

        if remaining <= 0 do
          {:error, :timeout}
        else
          receive do
            {:node_connection, ^node_id, :up} -> await_connected(node_id, deadline)
          after
            remaining -> {:error, :timeout}
          end
        end
    end
  end

  defp connected_session(node_id) do
    with pid when is_pid(pid) <- Registry.lookup(node_id),
         %{connected?: true} <- Session.snapshot(pid) do
      {:ok, pid}
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  # bd-4p1vui (§10.4.3): a new Worker adopts the run if it can; only a run that is not
  # adopted is collected, here, in the same task: adopted or collected, never both. The
  # adoption, all of it (`Adoption.attempt/3`'s deadline), gets at most half of what is left
  # of the node's budget, so the collect it may fall back to still has time.
  defp recover_run(pid, run, deadline, opts) do
    adopt_ms = min(@default_adopt_timeout_ms, max(div(deadline - now(), 2), 1))

    adoption_opts =
      [adopt_timeout_ms: adopt_ms] ++ Keyword.take(opts, [:adopt?, :adopt_fun])

    case Adoption.attempt(pid, run, adoption_opts) do
      :adopted ->
        Logger.info("Nodes.Recovery: run #{run.id} (#{run.task_id}) adopted by a new Worker")
        :adopted

      {:not_adopted, reason} ->
        log_not_adopted(run, reason)
        collect_run(pid, run, deadline, opts)
    end
  end

  # A run that was never a candidate (adoption off, not the ticket's own run, an older
  # agent, not held) is ordinary; one that was tried and failed is worth a warning.
  defp log_not_adopted(run, reason) do
    if quiet_refusal?(reason),
      do: Logger.debug("Nodes.Recovery: run #{run.id} not adopted (#{inspect(reason)})"),
      else:
        Logger.warning(
          "Nodes.Recovery: adopting run #{run.id} (#{run.task_id}) failed " <>
            "(#{inspect(reason, limit: 10)}); collecting it instead"
        )
  end

  defp quiet_refusal?(:disabled), do: true
  defp quiet_refusal?({:ineligible, _}), do: true
  # bd-671hxe: `:fenced` is a cluster run whose primary was away past the agent's
  # `restart_grace`: collecting it is the expected outcome, not a failed adoption.
  defp quiet_refusal?(reason), do: reason in [:no_adopt_cap, :not_held, :not_running, :fenced]

  defp collect_run(pid, run, deadline, opts) do
    context_fun = Keyword.get(opts, :context_fun, &context/1)

    case context_fun.(run) do
      {:ok, ctx} ->
        case Session.recover(pid, run.id, ctx, max(deadline - now(), 1)) do
          {:ok, _result} -> :collected
          {:error, reason} -> {:unreachable, reason}
        end

      {:error, reason} ->
        {:unreachable, {:no_context, reason}}
    end
  end

  # ---- the run's checkout context -----------------------------------------------------

  @doc """
  The checkout context a run's recovery is authorized against: the home clone the run
  was placed from (the ticket's preserved worktree), its branch and base, the paths
  seeded into it, the run's config dir, and the ticket and repo the ingest mirrors the
  clone under (`Archeto.Nodes.HomeBundles`, K8S-12). A clone the cache root lost, or
  one a rebuild left half built, is rebuilt from its mirror first
  (`HomeBundles.rehydrate/2`). `{:error, reason}` when
  there is no home clone to take the work into: `:no_home_clone` (none, and nothing
  mirrored to rebuild it from), or `{:rehydrate_failed, reason}`.
  """
  @spec context(Run.t()) :: {:ok, map()} | {:error, term()}
  def context(%Run{} = run) do
    with {:ok, %Issue{} = issue} <- Ash.get(Issue, ticket_id(run)),
         {:ok, home} <- home_clone(issue, run),
         branch when is_binary(branch) <- PrivateClone.branch(home) || {:error, :no_branch} do
      {:ok,
       %{
         home: home,
         branch: branch,
         base: base_branch(run) || "main",
         seeded_paths: Worktree.seeded_paths(home),
         config_dir: run.config_dir,
         ticket: issue.id,
         repo: run.repo || issue.repo
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :no_home_clone}
    end
  rescue
    e -> {:error, {:context_failed, Exception.message(e)}}
  end

  # The ticket's home clone, rebuilt from the object store when the cache root lost it
  # (K8S-12), or when a rebuild left it half built. Mirroring off, or nothing mirrored:
  # there is none.
  defp home_clone(%Issue{} = issue, %Run{repo: repo}) do
    home = Worktree.worktree_path(BranchNamer.derive(issue))

    cond do
      PrivateClone.clone?(home) and not half_built?(home) ->
        {:ok, home}

      not HomeBundles.enabled?() ->
        {:error, :no_home_clone}

      true ->
        case HomeBundles.rehydrate(issue, repo: repo) do
          {:ok, path} -> {:ok, path}
          {:error, :no_bundle} -> {:error, :no_home_clone}
          {:error, reason} -> {:error, {:rehydrate_failed, reason}}
        end
    end
  end

  # A rebuild cut short (the server died mid-build, or the boot step's per-ticket
  # timeout killed it) leaves the clone without the run's checkpoint and uncommitted
  # work, and its marker in the main repo the clone names. With mirroring on it is
  # rebuilt, not taken. With mirroring off nothing can rebuild it.
  defp half_built?(home) do
    HomeBundles.enabled?() and
      HomeBundles.Rehydrate.marker_present?(home, PrivateClone.main_repo(home))
  end

  # A ReviewGate run's `task_id` is synthetic (`<ticket>#review`, `<ticket>#review#impl<N>`);
  # the ticket and its checkout are the base's. The run keeps its own id for run identity.
  defp ticket_id(%Run{task_id: task_id}), do: Archeto.Worker.ReviewGate.base_task_id(task_id)

  defp base_branch(%Run{workspace_id: ws_id, repo: repo}) do
    case ws_id && Ash.get(Workspace, ws_id) do
      {:ok, workspace} -> Archeto.Mergers.base_branch(workspace, repo)
      _ -> nil
    end
  end

  # ---- a node that did not come back ------------------------------------------------

  @lost_reasons [:timeout, :not_connected, :no_session, :node_lost]

  defp mark_lost(node_id, runs, results) do
    name = node_name(node_id)

    for run <- runs, {:unreachable, reason} <- [results[run.id]], reason in @lost_reasons do
      stamp_node_lost(run, name)
    end

    :ok
  end

  @doc """
  Stamp `run` `finished` / `interrupted`, classification `node_lost`: the §10.3 policy
  (interrupted, **not** failed; no resume attempt is consumed, because the attempt
  counter lives in the Worker and is only ever advanced by an in-place resume).
  """
  @spec stamp_node_lost(Run.t(), String.t()) :: :ok | {:error, term()}
  def stamp_node_lost(%Run{} = run, node_name) do
    attrs = %{
      state: :finished,
      outcome: :interrupted,
      completed_at: DateTime.utc_now(),
      failure_reason: "node lost: #{node_name}",
      stop_category: "node_lost"
    }

    case Ash.update(run, attrs, action: :update) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Nodes.Recovery: could not stamp run #{run.id} node_lost: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp node_name(node_id) do
    case Nodes.get_node(node_id) do
      %Node{name: name} -> name
      _ -> node_id
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
