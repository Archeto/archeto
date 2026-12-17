defmodule Wardmast.Release.DbImport.Convert do
  @moduledoc """
  Value conversion for the SQLite -> Postgres import (PG-8, bd-88j3e1), and the
  canonical text each value is checksummed as.

  SQLite stores every Ash type loosely: a uuid is 36 characters of text, a
  timestamp ISO 8601 text, a boolean 0/1, a map or array JSON text. The Postgres
  column decides what it becomes, so conversion is driven by the *target* type
  (`type_from_udt/1`), never by SQLite's declared type, which is `TEXT` almost
  everywhere.

  `cast/2` turns a SQLite value into the term Postgrex binds for a column of
  `type`. It is strict: anything it cannot convert without guessing is an
  `{:error, reason}` and the import stops, naming the table, column and row.

  ## Two canonical forms

  Verification (`Wardmast.Release.DbImport.Verify`) checksums each table on both
  sides and compares. The checksum of a row is built from `canon_source/2` for
  the SQLite side and `canon_target/2` for the Postgres side. They are written
  independently on purpose: `canon_source/2` reads the *raw SQLite value*, not
  the term `cast/2` produced, so a conversion that mangles a value (a timestamp
  parsed into the wrong instant, a uuid with its case or bytes changed) shows up
  as a checksum mismatch instead of agreeing with itself.
  """

  @type type ::
          :uuid
          | :timestamp
          | :timestamptz
          | :boolean
          | :json
          | :text
          | :bytea
          | :integer
          | :float
          | :numeric
          | {:array, type()}

  @doc """
  The `type/0` for a Postgres base type name (`pg_type.typname`, `"_text"` for
  `text[]`), or `:error` for a type the importer does not know.
  """
  @spec type_from_udt(String.t()) :: {:ok, type()} | :error
  def type_from_udt("_" <> element) do
    with {:ok, type} <- type_from_udt(element), do: {:ok, {:array, type}}
  end

  def type_from_udt("uuid"), do: {:ok, :uuid}
  def type_from_udt("timestamp"), do: {:ok, :timestamp}
  def type_from_udt("timestamptz"), do: {:ok, :timestamptz}
  def type_from_udt("bool"), do: {:ok, :boolean}
  def type_from_udt(json) when json in ["jsonb", "json"], do: {:ok, :json}
  def type_from_udt(text) when text in ["text", "varchar", "bpchar"], do: {:ok, :text}
  def type_from_udt("bytea"), do: {:ok, :bytea}
  def type_from_udt(int) when int in ["int2", "int4", "int8"], do: {:ok, :integer}
  def type_from_udt(float) when float in ["float4", "float8"], do: {:ok, :float}
  def type_from_udt("numeric"), do: {:ok, :numeric}
  def type_from_udt(_other), do: :error

  # ---- cast ---------------------------------------------------------------

  @doc "Convert one SQLite value to the term bound for a `type` column. `nil` stays `nil`."
  @spec cast(term(), type()) :: {:ok, term()} | {:error, term()}
  def cast(nil, _type), do: {:ok, nil}

  def cast(raw, :uuid) when is_binary(raw), do: cast_uuid(raw)

  def cast(raw, :timestamp) when is_binary(raw) do
    with {:ok, naive} <- parse_naive(raw), do: {:ok, with_usec(naive)}
  end

  def cast(raw, :timestamptz) when is_binary(raw) do
    with {:ok, naive} <- parse_naive(raw),
         do: {:ok, DateTime.from_naive!(with_usec(naive), "Etc/UTC")}
  end

  def cast(raw, :boolean) when raw in [0, 1], do: {:ok, raw == 1}
  def cast(raw, :boolean) when raw in ["0", "1"], do: {:ok, raw == "1"}
  def cast(raw, :boolean) when is_boolean(raw), do: {:ok, raw}

  def cast(raw, :json) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, nil} -> {:error, :json_null}
      {:ok, term} -> {:ok, term}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  def cast(raw, :text) when is_binary(raw), do: cast_text(raw)
  def cast(raw, :text) when is_integer(raw) or is_float(raw), do: {:ok, to_string(raw)}

  def cast(raw, :bytea) when is_binary(raw), do: {:ok, raw}

  def cast(raw, :integer) when is_integer(raw), do: {:ok, raw}

  def cast(raw, :integer) when is_float(raw) do
    if raw == Float.round(raw), do: {:ok, trunc(raw)}, else: {:error, {:not_an_integer, raw}}
  end

  def cast(raw, :integer) when is_binary(raw) do
    case Integer.parse(raw) do
      {int, ""} -> {:ok, int}
      _ -> {:error, {:not_an_integer, raw}}
    end
  end

  def cast(raw, :float) when is_float(raw), do: {:ok, raw}
  def cast(raw, :float) when is_integer(raw), do: {:ok, raw * 1.0}

  def cast(raw, :float) when is_binary(raw) do
    case Float.parse(raw) do
      {float, ""} -> {:ok, float}
      _ -> {:error, {:not_a_float, raw}}
    end
  end

  def cast(raw, :numeric) when is_integer(raw), do: {:ok, Decimal.new(raw)}
  def cast(raw, :numeric) when is_float(raw), do: {:ok, Decimal.from_float(raw)}

  def cast(raw, :numeric) when is_binary(raw) do
    case Decimal.parse(raw) do
      {%Decimal{} = decimal, ""} -> {:ok, decimal}
      _ -> {:error, {:not_a_number, raw}}
    end
  end

  def cast(raw, {:array, element}) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, list} when is_list(list) -> cast_elements(list, element)
      _ -> {:error, :invalid_json_array}
    end
  end

  def cast(raw, type), do: {:error, {:unconvertible, type, describe(raw)}}

  defp cast_uuid(raw) do
    case Ecto.UUID.dump(raw) do
      {:ok, bytes} -> {:ok, bytes}
      :error when byte_size(raw) == 16 -> {:ok, raw}
      :error -> {:error, {:invalid_uuid, raw}}
    end
  end

  defp cast_text(raw) do
    cond do
      not String.valid?(raw) -> {:error, :invalid_utf8}
      String.contains?(raw, <<0>>) -> {:error, :nul_byte}
      true -> {:ok, raw}
    end
  end

  defp cast_elements(list, element) do
    list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case cast_element(item, element) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  # An element of a JSON array already has a JSON type: a `jsonb[]` keeps its
  # elements as they are, the scalar element types accept the JSON scalar.
  defp cast_element(item, :json), do: {:ok, item}
  defp cast_element(nil, _type), do: {:ok, nil}
  defp cast_element(item, :boolean) when is_boolean(item), do: {:ok, item}
  defp cast_element(item, type), do: cast(item, type)

  defp parse_naive(raw) do
    text = String.replace(raw, " ", "T", global: false)

    case DateTime.from_iso8601(text) do
      {:ok, datetime, _offset} -> {:ok, datetime |> DateTime.to_naive()}
      {:error, :missing_offset} -> parse_naive_no_offset(text)
      {:error, _} -> {:error, {:invalid_timestamp, raw}}
    end
  end

  defp parse_naive_no_offset(text) do
    case NaiveDateTime.from_iso8601(text) do
      {:ok, naive} -> {:ok, naive}
      {:error, _} -> {:error, {:invalid_timestamp, text}}
    end
  end

  # Always microsecond precision: that is what the columns hold.
  defp with_usec(%NaiveDateTime{microsecond: {us, _}} = naive),
    do: %{naive | microsecond: {us, 6}}

  defp describe(raw) when is_binary(raw), do: {:binary, byte_size(raw)}
  defp describe(raw), do: raw

  # ---- canonical forms ----------------------------------------------------

  @doc """
  The canonical text of a *SQLite* value as a `type` column. Reads `raw` itself,
  not a converted term (see the moduledoc), and returns `nil` for SQL NULL.

  A value that cannot be read as `type` returns `{:error, reason}`.
  """
  @spec canon_source(term(), type()) :: {:ok, String.t() | nil} | {:error, term()}
  def canon_source(nil, _type), do: {:ok, nil}

  def canon_source(raw, :uuid) when is_binary(raw) and byte_size(raw) == 36 do
    if String.match?(raw, ~r/\A[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}\z/),
      do: {:ok, String.downcase(raw)},
      else: {:error, {:invalid_uuid, raw}}
  end

  def canon_source(raw, type) when type in [:timestamp, :timestamptz] and is_binary(raw) do
    case Regex.run(
           ~r/\A(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.(\d+))?(?:Z|[+-]00:?00)?\z/,
           raw
         ) do
      [_, date, time] ->
        {:ok, "#{date}T#{time}.000000"}

      [_, date, time, fraction] ->
        {:ok, "#{date}T#{time}.#{fraction |> String.slice(0, 6) |> String.pad_trailing(6, "0")}"}

      nil ->
        canon_via_cast(raw, type)
    end
  end

  def canon_source(raw, :boolean) when raw in [0, 1], do: {:ok, if(raw == 1, do: "t", else: "f")}

  def canon_source(raw, :json) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, term} when not is_nil(term) -> {:ok, canon_json(term)}
      _ -> {:error, :invalid_json}
    end
  end

  def canon_source(raw, :bytea) when is_binary(raw), do: {:ok, Base.encode16(raw, case: :lower)}

  def canon_source(raw, :integer) when is_integer(raw), do: {:ok, Integer.to_string(raw)}
  def canon_source(raw, :float) when is_float(raw), do: {:ok, Float.to_string(raw)}
  def canon_source(raw, :float) when is_integer(raw), do: {:ok, Float.to_string(raw * 1.0)}

  def canon_source(raw, :text) when is_binary(raw) do
    if String.valid?(raw), do: {:ok, raw}, else: {:error, :invalid_utf8}
  end

  def canon_source(raw, type), do: canon_via_cast(raw, type)

  # Types whose canonical form is not worth a second parser (arrays, numeric,
  # the odd spellings of the types above): convert, then canonicalise the term.
  defp canon_via_cast(raw, type) do
    with {:ok, term} <- cast(raw, type), do: {:ok, canon_target(term, type)}
  end

  @doc "The canonical text of a *Postgres* value (as Postgrex returned it) of `type`."
  @spec canon_target(term(), type()) :: String.t() | nil
  def canon_target(nil, _type), do: nil

  def canon_target(bytes, :uuid) when is_binary(bytes) and byte_size(bytes) == 16,
    do: Ecto.UUID.load!(bytes)

  def canon_target(%NaiveDateTime{} = naive, type) when type in [:timestamp, :timestamptz],
    do: naive |> with_usec() |> NaiveDateTime.to_iso8601()

  def canon_target(%DateTime{} = datetime, type) when type in [:timestamp, :timestamptz],
    do: datetime |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive() |> canon_target(type)

  def canon_target(bool, :boolean) when is_boolean(bool), do: if(bool, do: "t", else: "f")
  def canon_target(term, :json), do: canon_json(term)
  def canon_target(bytes, :bytea) when is_binary(bytes), do: Base.encode16(bytes, case: :lower)
  def canon_target(int, :integer) when is_integer(int), do: Integer.to_string(int)
  def canon_target(float, :float) when is_float(float), do: Float.to_string(float)

  def canon_target(%Decimal{} = decimal, :numeric),
    do: decimal |> Decimal.normalize() |> Decimal.to_string(:normal)

  def canon_target(text, :text) when is_binary(text), do: text

  def canon_target(list, {:array, element}) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &(canon_target(&1, element) || "\u0000null")) <> "]"

  def canon_target(other, type), do: "\u0000unexpected:#{inspect(type)}:#{inspect(other)}"

  # JSON, key-sorted, numbers normalised so `1`, `1.0` and `1e0` agree (jsonb
  # keeps arbitrary-precision numerals; Jason reads each back as an integer or
  # a float depending on how it was spelled).
  defp canon_json(map) when is_map(map) do
    body =
      map
      |> Enum.sort_by(fn {key, _} -> key end)
      |> Enum.map_join(",", fn {key, value} -> Jason.encode!(key) <> ":" <> canon_json(value) end)

    "{" <> body <> "}"
  end

  defp canon_json(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &canon_json/1) <> "]"

  defp canon_json(nil), do: "null"
  defp canon_json(bool) when is_boolean(bool), do: Atom.to_string(bool)
  defp canon_json(int) when is_integer(int), do: Integer.to_string(int)

  defp canon_json(float) when is_float(float) do
    if float == Float.round(float) and abs(float) < 1.0e15,
      do: Integer.to_string(trunc(float)),
      else: Float.to_string(float)
  end

  defp canon_json(text) when is_binary(text), do: Jason.encode!(text)
end
