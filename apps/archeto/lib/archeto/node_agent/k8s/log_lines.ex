defmodule Archeto.NodeAgent.K8s.LogLines do
  @moduledoc """
  The pure half of the `pods/log` follower (`docs/design/remote-workers.md` K§3.4): bytes
  of `GET …/log?timestamps=true` in, `{cursor, bytes}` pairs out: one per line, or several
  for a line longer than the reader's `max`.

  Every log line is `"<RFC 3339 nano timestamp> <text>"`. The timestamp is stripped; the line
  is re-terminated with `\\n` (the primary's `Archeto.Nodes.LineSplitter` cuts the stream into
  `{:line, 65_536}` pieces itself). The **cursor** after a line is `"<timestamp> <n>"`, where
  `n` counts the lines that carry exactly that timestamp, from the first one in the log. It
  is opaque to the primary (`ARB2` frames, A4) and:

    * is **unique per line**, which the primary's replay filter needs (it drops a frame whose
      cursor equals the last one it took), even when many lines share a timestamp;
    * resumes **exactly**: `sinceTime` is truncated to the second by the API machinery
      (K1-A6), so a replay re-sends up to a second of lines, and `new/1` drops every line at
      or before the cursor (earlier timestamps, and the first `n` lines of an equal one)
      instead of keeping a window of line hashes that a controller restart would lose.

  A line longer than `max` bytes (bd-z516ip: a whole line in one frame could be over the
  node socket's frame limit) is cut into pieces of at most `max`. A piece that ends `k`
  bytes into the line (the newline counts) has the cursor `"<timestamp> <n> <k>"`, and the
  last one the line's own `"<timestamp> <n>"`, so every piece is unique and a reader
  started on any of them sends the rest of the line and no byte twice.
  """

  # RFC 3339: `Z`, or a `±HH:MM` offset (a kubelet in a local zone, e.g. my-cluster's `-04:00`).
  @ts ~r/\A(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?(Z|[+-]\d\d:\d\d)\z/
  @epoch "0001-01-01T00:00:00Z"

  # The container runtime cuts a line longer than its read buffer (16 KiB for containerd and
  # docker, 8 KiB for CRI-O) into partial records, and a kubelet that stamps every record
  # (older ones do; newer ones stamp only the first) writes `<timestamp> ` into the middle of
  # the line, where the record ended: a multiple of the buffer size from the line's start.
  # `unsplice/4` removes those, and only those: a fixed-width kubelet timestamp plus the
  # delimiter, at a 4 KiB boundary, not earlier than the line's own timestamp.
  @chunk 4096
  @stamp_sizes [30, 35]
  @stamp ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{9}(?:Z|[+-]\d\d:\d\d)\z/

  @type cursor :: String.t()
  @type line :: {cursor(), binary()}
  @type t :: %{
          partial: binary(),
          skip: nil | {{integer(), non_neg_integer()}, pos_integer(), pos_integer() | :all},
          ts: String.t() | nil,
          at: {integer(), non_neg_integer()} | nil,
          n: non_neg_integer(),
          max: pos_integer() | :infinity
        }

  @doc """
  A fresh line reader that resumes after `cursor` (`nil`: from the start), cutting a line
  longer than `max` bytes into pieces.
  """
  @spec new(cursor() | nil, pos_integer() | :infinity) :: t()
  def new(cursor, max \\ :infinity),
    do: %{partial: "", skip: parse_cursor(cursor), ts: nil, at: nil, n: 0, max: max}

  @doc "The `sinceTime` to ask the API for when resuming from `cursor`."
  @spec since_time(cursor() | nil) :: String.t() | nil
  def since_time(nil), do: nil

  def since_time(cursor) do
    case String.split(cursor, " ", parts: 2) do
      [ts, _n] -> ts
      _ -> nil
    end
  end

  @doc "Feed a chunk of the response body: `{reader, lines}` for the lines it completed."
  @spec feed(t(), binary()) :: {t(), [line()]}
  def feed(%{partial: partial} = reader, chunk) do
    parts = String.split(partial <> chunk, "\n")
    {complete, [rest]} = Enum.split(parts, -1)
    reader = %{reader | partial: rest}

    {reader, lines} =
      Enum.reduce(complete, {reader, []}, fn raw, {r, acc} ->
        {r, pieces} = take(r, raw)
        {r, Enum.reverse(pieces, acc)}
      end)

    {reader, Enum.reverse(lines)}
  end

  @doc "The held partial line, as a last line (the stream ended without a newline)."
  @spec flush(t()) :: [line()]
  def flush(%{partial: ""}), do: []

  def flush(%{partial: partial} = reader) do
    {_reader, pieces} = take(%{reader | partial: ""}, partial)
    pieces
  end

  # -- internals ----------------------------------------------------------------

  defp take(reader, raw) do
    {ts, at, text} = split(reader, raw)
    text = unsplice(text, @chunk, at, [])
    n = if at == reader.at, do: reader.n + 1, else: 1
    reader = %{reader | ts: ts, at: at, n: n}

    case taken_bytes(reader.skip, at, n) do
      :all ->
        {reader, []}

      from ->
        cursor = ts <> " " <> Integer.to_string(n)
        {%{reader | skip: nil}, cut(cursor, text <> "\n", from, reader.max)}
    end
  end

  # The pieces of `line` after its first `from` bytes.
  defp cut(_cursor, line, from, _max) when from >= byte_size(line), do: []

  defp cut(cursor, line, from, max) when max == :infinity or byte_size(line) - from <= max,
    do: [{cursor, binary_part(line, from, byte_size(line) - from)}]

  defp cut(cursor, line, from, max) do
    upto = from + max
    piece = {cursor <> " " <> Integer.to_string(upto), binary_part(line, from, max)}
    [piece | cut(cursor, line, upto, max)]
  end

  # A line with no timestamp (the API always sends one) counts as one more line at the
  # previous timestamp, so its cursor still differs from the line before it.
  defp split(reader, raw) do
    with [ts, text] <- String.split(raw, " ", parts: 2),
         {:ok, at} <- parse_ts(ts) do
      {ts, at, text}
    else
      _ -> {reader.ts || @epoch, reader.at || {0, 0}, raw}
    end
  end

  defp unsplice(rest, off, _at, acc) when byte_size(rest) < off + 30 + 1,
    do: IO.iodata_to_binary([acc, rest])

  defp unsplice(rest, off, at, acc) do
    case Enum.find(@stamp_sizes, &splice_at?(rest, off, &1, at)) do
      nil ->
        unsplice(rest, off + @chunk, at, acc)

      size ->
        <<head::binary-size(^off), _stamp::binary-size(^size), _delim, tail::binary>> = rest
        unsplice(tail, @chunk, at, [acc, head])
    end
  end

  # A stamp of `size` bytes (`…Z` is 30, `…±HH:MM` is 35) plus the delimiter at `off`.
  defp splice_at?(rest, off, size, at) do
    case rest do
      <<_::binary-size(^off), stamp::binary-size(^size), ?\s, _::binary>> ->
        spliced_stamp?(stamp, at)

      _ ->
        false
    end
  end

  # The kubelet's fixed `2006-01-02T15:04:05.000000000Z` form, at or after the line's own.
  defp spliced_stamp?(stamp, {secs, _} = at) do
    with true <- Regex.match?(@stamp, stamp),
         {:ok, {s, _} = stamped} <- parse_ts(stamp) do
      stamped >= at and s - secs < 3600
    else
      _ -> false
    end
  end

  # How much of line `n` at `at` the cursor says was already taken: all of it, or its
  # first so-many bytes.
  defp taken_bytes(nil, _at, _n), do: 0
  defp taken_bytes({since, _, _}, at, _n) when at < since, do: :all
  defp taken_bytes({since, taken, _}, since, n) when n < taken, do: :all
  defp taken_bytes({since, taken, bytes}, since, taken), do: bytes
  defp taken_bytes(_, _at, _n), do: 0

  defp parse_cursor(nil), do: nil

  defp parse_cursor(cursor) do
    with [ts | numbers] <- String.split(cursor, " "),
         {:ok, at} <- parse_ts(ts),
         {:ok, taken, bytes} <- parse_taken(numbers) do
      {at, taken, bytes}
    else
      _ -> nil
    end
  end

  # `<n>`: line `n` was taken whole. `<n> <k>`: its first `k` bytes.
  defp parse_taken([n]) do
    with {:ok, taken} <- positive(n), do: {:ok, taken, :all}
  end

  defp parse_taken([n, k]) do
    with {:ok, taken} <- positive(n), {:ok, bytes} <- positive(k), do: {:ok, taken, bytes}
  end

  defp parse_taken(_), do: :error

  defp positive(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> :error
    end
  end

  @doc false
  @spec parse_ts(String.t()) :: {:ok, {integer(), non_neg_integer()}} | :error
  def parse_ts(text) do
    with [_, base, frac, zone] <- Regex.run(@ts, text),
         {:ok, naive} <- NaiveDateTime.from_iso8601(base) do
      secs = naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()
      nanos = frac |> String.pad_trailing(9, "0") |> String.to_integer()
      {:ok, {secs - zone_offset(zone), nanos}}
    else
      _ -> :error
    end
  end

  defp zone_offset("Z"), do: 0

  defp zone_offset(<<sign, h::binary-size(2), ?:, m::binary-size(2)>>) do
    secs = String.to_integer(h) * 3600 + String.to_integer(m) * 60
    if sign == ?-, do: -secs, else: secs
  end
end
