defmodule Archeto.NodeAgent.PushGuard do
  @moduledoc """
  What the agent's connection checks every push against (bd-z516ip). The primary closes the
  node socket (1009) on a frame over its limit, and whatever the agent holds it sends again
  on the next connection: one such frame closed the socket for every run on the node, about
  once a second, until the run was stopped by hand.

  Output is already cut small where it is read (`K8s.LogFollower`, `Run`), so this is the
  second barrier, for a payload nobody bounded or a primary that takes less than expected:

    * a push over the primary's limit (1 MiB, `ArchetoWeb.Endpoint`) is **never sent** as
      it is;
    * a large push the socket was closed for with 1009 is sent at most #{3} times, and then
      replaced too. Only a push over 64 KiB can be blamed, so ordinary output never is.

  "Replaced" means: an `ARB2` `stdout` frame keeps its cursor and carries a marker line
  saying how much was dropped; an `ARB1` frame (byte offsets, so nothing may go missing) is
  split into small frames; a JSON payload keeps the tail of each long string (`hello` and
  `hb` nothing else; another message that is still too big, only its scalar fields). The
  run id and size are logged. Every other push goes as before.

  Pure apart from logging. `Archeto.NodeAgent.Bridge`'s frames do not come through here:
  the multiplexer bounds them at 16 KiB (`Archeto.Nodes.Bridge.Limits`).
  """

  alias Archeto.Nodes.StdoutFrame
  alias Archeto.Text

  require Logger

  # `max_frame_size` of the primary's `/node/socket`, and the room the Phoenix header of a
  # push takes of it.
  @max_bytes 1_048_576
  @envelope_bytes 512
  @suspect_bytes 64 * 1024
  @max_sends 3
  # What a replacement keeps of a long string (JSON may make six bytes of one) and how a
  # byte-offset frame is split.
  @kept_bytes 8 * 1024
  @piece_bytes 16 * 1024
  # Dropping a list from these would tell the primary its runs are gone.
  @keeps_shape ~w(hello hb)

  defstruct suspect: nil, strikes: %{}, condemned: MapSet.new()

  @type payload :: map() | {:binary, binary()}
  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "What to push instead of `payload` of `run` (usually `[payload]`)."
  @spec check(t(), String.t() | nil, String.t(), payload()) :: {t(), [payload()]}
  def check(%__MODULE__{} = guard, run, event, payload) do
    size = size(payload)

    cond do
      size <= @suspect_bytes ->
        {guard, [payload]}

      size + @envelope_bytes > @max_bytes ->
        {guard, replace(run, event, payload, size)}

      true ->
        key = :erlang.phash2({run, event, payload}, 4_294_967_296)

        if MapSet.member?(guard.condemned, key),
          do: {guard, replace(run, event, payload, size)},
          else: {suspect(guard, %{key: key, run: run, event: event, size: size}), [payload]}
    end
  end

  @doc "The connection is gone, for `reason` (`WsClient`'s `:closed`)."
  @spec closed(t(), term()) :: t()
  def closed(%__MODULE__{suspect: %{} = sent} = guard, {:server_close, 1009, _}) do
    count = Map.get(guard.strikes, sent.key, 0) + 1

    Logger.warning(
      "node agent: the primary closed the socket (1009, frame too large) after run " <>
        "#{sent.run || "-"} sent #{sent.event}, #{sent.size} bytes (#{count} of #{@max_sends})"
    )

    condemned =
      if count >= @max_sends,
        do: MapSet.put(guard.condemned, sent.key),
        else: guard.condemned

    %{
      guard
      | suspect: nil,
        strikes: Map.put(guard.strikes, sent.key, count),
        condemned: condemned
    }
  end

  def closed(%__MODULE__{} = guard, _reason), do: %{guard | suspect: nil}

  # The largest push of this connection: under a limit `L`, every push the primary took is
  # at most `L`, and the one it refused is over it.
  defp suspect(%{suspect: %{size: largest}} = guard, %{size: size}) when size <= largest,
    do: guard

  defp suspect(guard, sent), do: %{guard | suspect: sent}

  defp size({:binary, bytes}), do: byte_size(bytes)

  # A payload that does not encode is left for the socket client to answer for, as before.
  defp size(payload) do
    case Jason.encode_to_iodata(payload) do
      {:ok, json} -> IO.iodata_length(json)
      {:error, _} -> 0
    end
  end

  defp replace(run, event, payload, size) do
    Logger.warning(
      "node agent: not sending #{event} of run #{run || "-"} as it is: #{size} bytes is more " <>
        "than the primary takes"
    )

    replacement(event, payload)
  end

  defp replacement(_event, {:binary, frame}) do
    case StdoutFrame.decode(frame) do
      {:ok, run, {:cursor, cursor}, bytes} ->
        [{:binary, StdoutFrame.encode_cursor(run, cursor, marker(byte_size(bytes)))}]

      {:ok, run, offset, bytes} ->
        split(run, offset, bytes)

      {:error, :bad_frame} ->
        []
    end
  end

  defp replacement(event, payload) do
    trimmed = trim(payload)

    if event in @keeps_shape or size(trimmed) <= @suspect_bytes do
      [trimmed]
    else
      scalars = for {k, v} <- trimmed, not (is_map(v) or is_list(v)), into: %{}, do: {k, v}
      [Map.put(scalars, "arbiter_dropped", "the rest was too large for the primary")]
    end
  end

  defp marker(bytes),
    do: "\n[arbiter: dropped #{bytes} bytes of output here: too large a frame for the primary]\n"

  defp split(run, offset, bytes) when byte_size(bytes) <= @piece_bytes,
    do: [{:binary, StdoutFrame.encode(run, offset, bytes)}]

  defp split(run, offset, <<piece::binary-size(@piece_bytes), rest::binary>>),
    do: [
      {:binary, StdoutFrame.encode(run, offset, piece)}
      | split(run, offset + @piece_bytes, rest)
    ]

  defp trim(text) when is_binary(text) and byte_size(text) > @kept_bytes do
    "[arbiter: #{byte_size(text) - @kept_bytes} bytes dropped] " <>
      Text.tail_bytes(text, @kept_bytes)
  end

  defp trim(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, trim(v)} end)

  defp trim(list) when is_list(list), do: Enum.map(list, &trim/1)
  defp trim(other), do: other
end
