defmodule Archeto.Worker.ModelUnavailableRetry do
  @moduledoc """
  Retry once on the next healthy provider in the pool when a run stops with
  `:model_unavailable` before doing any work.

  Called by `Archeto.Worker.Driver` after `Archeto.Worker.AuthDeath` returns
  `:not_auth`. If the stopped run was a fresh authoring run that produced no
  tool calls or repository changes, at most one `:model_unavailable` stop has
  occurred for the task, and another healthy provider exists in the workspace
  pool, this module:

    1. Reclaims any empty worktree/branch debris.
    2. Stops the failed worker process.
    3. Clears any failed implementer pin and requeues the task (`:active` →
       `:queued`, resolving the `:worker_stopped` escalation).
    4. Dispatches the task once more with the failed provider excluded.

  If no other healthy provider is available (or work was already performed, or
  the task already retried once), it returns `:park` and leaves the ticket
  `:active` with its escalation open, preserving today's behavior.
  """

  require Ash.Query
  require Logger

  alias Archeto.Agents
  alias Archeto.Agents.{AuthHold, ProviderConstraint, ProviderPool, ProviderRouting}
  alias Archeto.Guardrails
  alias Archeto.Guardrails.Gate, as: GuardrailGate
  alias Archeto.Messages.Escalation
  alias Archeto.Providers.Pause
  alias Archeto.Tasks.{Attention, Issue, Workspace}
  alias Archeto.Worker.{AuthDeath, Dispatch, ReviewGate}
  alias Archeto.Workers.Run

  @type outcome ::
          :not_model_unavailable
          | :not_eligible
          | :already_retried
          | :has_work
          | :no_other_provider
          | {:retried, atom()}

  @doc """
  Handle a `:failed` worker whose stop category may be `:model_unavailable`.
  """
  @spec handle(String.t(), pid(), map(), [String.t()], keyword()) :: outcome()
  def handle(task_id, worker_pid, worker_state, blocking, retry_opts \\ [])
      when is_binary(task_id) and is_map(worker_state) and is_list(retry_opts) do
    if model_unavailable?(worker_state) do
      do_handle(task_id, worker_pid, worker_state, blocking, retry_opts)
    else
      :not_model_unavailable
    end
  end

  @doc "Did this worker stop with the `:model_unavailable` category?"
  @spec model_unavailable?(map()) :: boolean()
  def model_unavailable?(%{meta: %{stop_reason: %{category: category}}}),
    do: category in [:model_unavailable, "model_unavailable"]

  def model_unavailable?(_), do: false

  defp do_handle(task_id, worker_pid, worker_state, blocking, retry_opts) do
    meta = Map.get(worker_state, :meta) || %{}

    with :ok <- check_eligibility(task_id, meta, blocking, retry_opts),
         {:ok, %Issue{state: state} = task} when state in [:active, :merging] <-
           Ash.get(Issue, task_id),
         ws = load_workspace(task.workspace_id),
         {:ok, failed, exclude} <- exclusion_list(meta, retry_opts),
         {:ok, next_provider} <- next_healthy_provider(ws, task, exclude, retry_opts) do
      retry_on_next(task, worker_pid, meta, blocking, failed, next_provider, exclude, retry_opts)
    else
      {:skip, reason} ->
        reason

      {:ok, %Issue{}} ->
        :not_eligible

      {:error, _} ->
        :not_eligible
    end
  end

  defp check_eligibility(task_id, meta, blocking, retry_opts) do
    cond do
      not fresh_authoring_run?(task_id, meta, retry_opts) ->
        {:skip, :not_eligible}

      not before_any_work?(meta, blocking) ->
        {:skip, :has_work}

      model_unavailable_count(task_id) > 1 ->
        {:skip, :already_retried}

      true ->
        :ok
    end
  end

  defp fresh_authoring_run?(task_id, meta, retry_opts) do
    not truthy(meta, :review_only) and
      not truthy(meta, :resume) and
      ReviewGate.base_task_id(task_id) == task_id and
      not caller_pinned_provider?(retry_opts)
  end

  defp before_any_work?(meta, blocking) do
    blocking == [] and
      Map.get(meta, :tool_call_count, 0) == 0 and
      AuthDeath.worktree_clean?(meta)
  end

  defp caller_pinned_provider?(retry_opts) do
    not is_nil(Keyword.get(Dispatch.unroute(retry_opts), :agent_type))
  end

  defp model_unavailable_count(task_id) do
    Run
    |> Ash.Query.filter(task_id == ^task_id and stop_category == "model_unavailable")
    |> Ash.count!()
  end

  defp exclusion_list(meta, retry_opts) do
    failed = failed_provider(meta)
    prior = Keyword.get(retry_opts, :exclude_providers, [])
    exclude = [failed | prior] |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if exclude == [] do
      {:skip, :no_other_provider}
    else
      {:ok, failed, exclude}
    end
  end

  defp failed_provider(meta) do
    raw =
      get_in(meta, [:routing_config, :provider]) ||
        Map.get(meta, :provider)

    if is_binary(raw) and raw != "" do
      String.to_existing_atom(raw)
    end
  rescue
    ArgumentError -> nil
  end

  defp next_healthy_provider(ws, task, exclude, retry_opts) do
    if ProviderRouting.enabled?(ws) do
      routed_next_provider(ws, task, exclude, retry_opts)
    else
      pool_next_provider(ws, task, exclude, retry_opts)
    end
  end

  defp routed_next_provider(%Workspace{} = ws, task, exclude, retry_opts) do
    repo = Keyword.get(retry_opts, :repo) || task.repo

    %{available: available} =
      ProviderRouting.availability(ws, task,
        role: :main,
        repo: repo,
        exclude_providers: exclude
      )

    case available do
      [%{agent_type: type} | _] when is_binary(type) ->
        {:ok, String.to_existing_atom(type)}

      _ ->
        {:skip, :no_other_provider}
    end
  rescue
    ArgumentError -> {:skip, :no_other_provider}
  end

  defp pool_next_provider(ws, task, exclude, retry_opts) do
    constraint = ProviderConstraint.from(task)

    ws
    |> Agents.agent_pool()
    |> then(&ProviderConstraint.filter(constraint, &1))
    |> Enum.reject(&(&1 in exclude))
    |> Enum.find(&healthy_provider?(&1, ws, task, retry_opts))
    |> case do
      nil -> {:skip, :no_other_provider}
      provider -> {:ok, provider}
    end
  end

  defp healthy_provider?(provider, ws, task, retry_opts) do
    adapter = Map.get(Agents.adapters(), provider)

    not is_nil(adapter) and
      ProviderPool.healthy?(provider) and
      Agents.provider_available?(provider) and
      not AuthHold.open?(adapter) and
      is_nil(Pause.blocking(provider, ws && ws.id)) and
      is_nil(backend_refusal(provider, ws, task, retry_opts)) and
      guardrail_ok?(provider, ws, task, retry_opts)
  end

  defp backend_refusal(provider, ws, task, retry_opts) do
    repo = Keyword.get(retry_opts, :repo) || task.repo

    policy =
      if ws do
        Archeto.Agents.SecurityPolicy.resolve(ws, %{}, repo)
      else
        Archeto.Agents.SecurityPolicy.default()
      end

    scoped = Archeto.Agents.SecurityPolicy.for_subject(policy, provider, nil)

    case ProviderRouting.backend_refusal(scoped, provider, ws) do
      nil ->
        nil

      detail ->
        if ProviderRouting.auto_local_bwrap?(scoped, provider, ws), do: nil, else: detail
    end
  rescue
    _ -> nil
  end

  defp guardrail_ok?(provider, ws, task, retry_opts) do
    if Guardrails.guarded?() do
      repo = Keyword.get(retry_opts, :repo) || task.repo
      GuardrailGate.check(task, ws, provider, nil, role: :implementer, repo: repo) == :ok
    else
      true
    end
  rescue
    _ -> true
  end

  defp retry_on_next(task, worker_pid, meta, blocking, failed, next_provider, exclude, retry_opts) do
    debris = AuthDeath.reclaim_debris(task.id, meta, blocking)
    AuthDeath.stop_failed_worker(worker_pid)
    clear_pin(task)

    case Ash.update(task, %{}, action: :requeue) do
      {:ok, _requeued} ->
        next_opts =
          retry_opts
          |> Dispatch.unroute()
          |> maybe_drop_model(failed, next_provider)
          |> Keyword.put(:agent_type, next_provider)
          |> Keyword.put(:routed_agent_type, next_provider)
          |> Keyword.put(:exclude_providers, exclude)
          |> Keyword.put(
            :provider_fallback,
            "retried on #{next_provider} after #{failed} stopped: model unavailable for this account"
          )

        Logger.warning(
          "ModelUnavailableRetry: task=#{task.id} #{failed} stopped as model_unavailable " <>
            "before any work (debris=#{debris}); retrying once on #{next_provider}"
        )

        {:ok, _} =
          Task.Supervisor.start_child(Archeto.TaskSupervisor, fn ->
            case Dispatch.dispatch(task.id, next_opts) do
              {:ok, _} ->
                :ok

              {:error, reason} ->
                handle_retry_dispatch_error(task, next_provider, reason)
            end
          end)

        {:retried, next_provider}

      {:error, reason} ->
        Logger.warning(
          "ModelUnavailableRetry: task=#{task.id} requeue failed: #{inspect(reason)}"
        )

        :not_eligible
    end
  end

  defp maybe_drop_model(opts, failed, next_provider) when next_provider != failed,
    do: Keyword.delete(opts, :model)

  defp maybe_drop_model(opts, _failed, _next_provider), do: opts

  defp handle_retry_dispatch_error(task, next_provider, reason) do
    if deliberate_hold?(reason) do
      Logger.info(
        "ModelUnavailableRetry: task=#{task.id} retry dispatch on #{next_provider} held: #{inspect(reason)}"
      )
    else
      Logger.warning(
        "ModelUnavailableRetry: task=#{task.id} retry dispatch on #{next_provider} failed: #{inspect(reason)}"
      )

      restore_parked_state(task, next_provider, reason)
    end
  end

  defp deliberate_hold?({:quota_held, _}), do: true
  defp deliberate_hold?({:account_at_capacity, _}), do: true
  defp deliberate_hold?({:repo_at_capacity, _}), do: true
  defp deliberate_hold?({:no_node_capacity, _}), do: true
  defp deliberate_hold?({:slot_cap_full, _}), do: true
  defp deliberate_hold?(_), do: false

  defp restore_parked_state(task, next_provider, reason) do
    case Ash.get(Issue, task.id) do
      {:ok, %Issue{state: state} = current} when state in [:queued, :backlog] ->
        case Issue.start_work(current) do
          {:ok, active} ->
            repark_attention(active, next_provider, reason)

          {:error, err} ->
            Logger.warning(
              "ModelUnavailableRetry: task=#{task.id} could not restore :active state: #{inspect(err)}"
            )
        end

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning(
        "ModelUnavailableRetry: task=#{task.id} failed to restore parked state: #{Exception.message(e)}"
      )
  end

  defp repark_attention(%Issue{id: task_id, workspace_id: ws_id}, next_provider, reason) do
    summary = "retry dispatch on #{next_provider} failed: #{inspect(reason)}"

    if is_binary(ws_id) do
      Escalation.post(%{
        kind: :worker_stopped,
        workspace_id: ws_id,
        task_ref: task_id,
        subject: "Worker retry failed for #{task_id} (#{next_provider})",
        body: summary,
        detail: summary
      })
    else
      Attention.raise_cause(task_id, :run_crashed, summary)
    end
  end

  defp clear_pin(%Issue{implementer_account_id: nil, implementer_family: nil}), do: :ok

  defp clear_pin(%Issue{} = task) do
    _ =
      task
      |> Ash.Changeset.for_update(:pin_implementer, %{
        implementer_account_id: nil,
        implementer_family: nil
      })
      |> Ash.update()

    :ok
  rescue
    _ -> :ok
  end

  defp load_workspace(ws_id) when is_binary(ws_id) do
    case Ash.get(Workspace, ws_id) do
      {:ok, ws} -> ws
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp load_workspace(_), do: nil

  defp truthy(meta, key), do: Map.get(meta, key) == true or Map.get(meta, to_string(key)) == true
end
