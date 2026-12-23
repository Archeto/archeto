defmodule Archeto.Sessions.PromotionGrants do
  @moduledoc """
  The operator's confirmations that an epic pair session may promote one child
  out of Backlog (bd-3u5jb2, operator ruling on design §9 question 5).

  A grant is for one session and one ticket, is consumed by the promotion it
  allows, and expires. It is only ever made by an operator surface
  (`Archeto.Sessions.EpicPair.confirm_promotion/2`); no MCP tool and no session
  token can make one.

  Held in memory: after a server restart the operator confirms again, which is
  the safe way round.
  """

  use Agent

  @ttl_ms :timer.minutes(30)

  @doc false
  def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  @doc "Allow `session_id` to promote `ticket_id` once. `:ttl_ms` defaults to 30 minutes."
  @spec grant(String.t(), String.t(), keyword()) :: :ok
  def grant(session_id, ticket_id, opts \\ [])
      when is_binary(session_id) and is_binary(ticket_id) do
    expires_at = now() + Keyword.get(opts, :ttl_ms, @ttl_ms)
    Agent.update(__MODULE__, &Map.put(&1, {session_id, ticket_id}, expires_at))
  end

  @doc "Whether an unexpired grant is waiting."
  @spec granted?(String.t(), String.t()) :: boolean()
  def granted?(session_id, ticket_id) do
    now = now()

    Agent.get(__MODULE__, fn grants ->
      case grants[{session_id, ticket_id}] do
        nil -> false
        expires_at -> expires_at > now
      end
    end)
  end

  @doc "Consume the grant: `:ok` once, `:error` when there is none or it expired."
  @spec take(String.t(), String.t()) :: :ok | :error
  def take(session_id, ticket_id) do
    now = now()

    Agent.get_and_update(__MODULE__, fn grants ->
      case Map.pop(grants, {session_id, ticket_id}) do
        {expires_at, rest} when is_integer(expires_at) and expires_at > now -> {:ok, rest}
        {_, rest} -> {:error, rest}
      end
    end)
  end

  @doc "Drop every grant of `session_id` (the session ended)."
  @spec drop(String.t()) :: :ok
  def drop(session_id) do
    Agent.update(__MODULE__, fn grants ->
      Map.reject(grants, fn {{id, _}, _} -> id == session_id end)
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
