defmodule Archeto.Tasks.AcceptanceItems do
  @moduledoc """
  The acceptance check item (bd-mag0uy, `docs/design/story-planning-support.md`
  §3.1), from a ticket's `acceptance_checks` or from the JSON file at its
  `acceptance_checks_path`.

      {"id": "chk-1",
       "text": "POST /auth/refresh rotates the token",
       "verify": {"command": "mix test test/refresh_test.exs:42", "cwd": "apps/api",
                  "expect": {"exit": 0, "contains": null}, "timeout_s": 120},
       "human": false}

  An item has a `verify` command, or `human: true`, or neither (prose for the
  reviewer). The canonical form has string keys and every optional key present,
  so two items are compared with `==`.

  A ticket's items are strict: an unknown key is refused, so a misspelt `verify`
  never turns a check into prose. A file's items ignore unknown keys (status
  fields among them): only a live run decides.
  """

  @max_timeout_s 600
  @max_items 200
  @max_text 4_000

  @item_keys ~w(id text verify human)
  @verify_keys ~w(command cwd expect timeout_s)
  @expect_keys ~w(exit contains)

  @type item :: %{String.t() => term()}

  @doc "The most one command may run for, in seconds."
  @spec max_timeout_s() :: pos_integer()
  def max_timeout_s, do: @max_timeout_s

  @doc "A ticket's items in canonical form; `nil` for none."
  @spec normalize(term()) :: {:ok, [item()] | nil} | {:error, String.t()}
  def normalize(value) when value in [nil, []], do: {:ok, nil}

  def normalize(items) when is_list(items) do
    with {:ok, items} <- normalize_all(items, :strict),
         [] <- duplicate_ids(items) do
      {:ok, items}
    else
      {:error, _} = error -> error
      ids -> {:error, "duplicate id: #{Enum.join(ids, ", ")}"}
    end
  end

  def normalize(_), do: {:error, "must be a list of items"}

  @doc """
  The items of a checks file: a JSON array, or `{"checks": [...]}`. The third
  element names the ids that occur more than once.
  """
  @spec parse_file(String.t()) :: {:ok, [item()], [String.t()]} | {:error, String.t()}
  def parse_file(json) when is_binary(json) do
    with {:ok, decoded} <- decode(json),
         {:ok, items} <- file_items(decoded),
         {:ok, items} <- normalize_all(items, :lenient) do
      {:ok, items, duplicate_ids(items)}
    end
  end

  @doc "A checks file path: repo-relative, without `..`; blank is `nil`."
  @spec normalize_path(term()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def normalize_path(nil), do: {:ok, nil}

  def normalize_path(path) when is_binary(path) do
    case String.trim(path) do
      "" -> {:ok, nil}
      trimmed -> safe_path(trimmed)
    end
  end

  def normalize_path(_), do: {:error, "must be a repo-relative path"}

  @doc "Whether `items` (canonical) hold a command."
  @spec commands?([item()] | nil) :: boolean()
  def commands?(items), do: Enum.any?(items || [], &is_map(&1["verify"]))

  defp safe_path(path) do
    segments = path |> Path.split() |> Enum.reject(&(&1 == "."))

    cond do
      Path.type(path) != :relative or String.starts_with?(path, "-") ->
        {:error, "must be a repo-relative path, got #{inspect(path)}"}

      String.match?(path, ~r/[[:cntrl:]:]/u) ->
        {:error, "must not contain `:` or control characters"}

      segments == [] or Enum.any?(segments, &(&1 in ["..", ".git"])) ->
        {:error, "must name a file inside the repository, got #{inspect(path)}"}

      true ->
        {:ok, Path.join(segments)}
    end
  end

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, error} -> {:error, "not valid JSON: #{Exception.message(error)}"}
    end
  end

  defp file_items(items) when is_list(items), do: {:ok, items}
  defp file_items(%{"checks" => items}) when is_list(items), do: {:ok, items}
  defp file_items(_), do: {:error, "the JSON must be an array of items or {\"checks\": [...]}"}

  defp normalize_all(items, _mode) when length(items) > @max_items,
    do: {:error, "too many items (at most #{@max_items})"}

  defp normalize_all(items, mode) do
    items
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {item, n}, {:ok, acc} ->
      case item(item, mode) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        {:error, message} -> {:halt, {:error, "item #{n}: #{message}"}}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  defp item(%{} = raw, mode) do
    raw = stringify(raw)

    with :ok <- known_keys(raw, @item_keys, mode, "item"),
         {:ok, id} <- required(raw, "id", 200),
         {:ok, text} <- required(raw, "text", @max_text),
         {:ok, human} <- human(raw["human"]),
         {:ok, verify} <- verify(raw["verify"], mode),
         :ok <- not_both(verify, human) do
      {:ok, %{"id" => id, "text" => text, "verify" => verify, "human" => human}}
    end
  end

  defp item(_, _), do: {:error, "must be an object"}

  defp stringify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp known_keys(_map, _keys, :lenient, _what), do: :ok

  defp known_keys(map, keys, :strict, what) do
    case Map.keys(map) -- keys do
      [] -> :ok
      unknown -> {:error, "unknown #{what} key: #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp required(map, key, max) do
    with value when is_binary(value) <- map[key],
         trimmed when trimmed != "" <- String.trim(value),
         true <- String.length(trimmed) <= max do
      {:ok, trimmed}
    else
      false -> {:error, "`#{key}` is longer than #{max} characters"}
      _ -> {:error, "`#{key}` is required"}
    end
  end

  defp human(nil), do: {:ok, false}
  defp human(value) when is_boolean(value), do: {:ok, value}
  defp human(_), do: {:error, "`human` must be true or false"}

  defp not_both(nil, _human), do: :ok
  defp not_both(_verify, false), do: :ok
  defp not_both(_, true), do: {:error, "has both a `verify` command and `human: true`"}

  defp verify(nil, _mode), do: {:ok, nil}

  defp verify(%{} = raw, mode) do
    raw = stringify(raw)

    with :ok <- known_keys(raw, @verify_keys, mode, "verify"),
         {:ok, command} <- command(raw["command"]),
         {:ok, cwd} <- cwd(raw["cwd"]),
         {:ok, expect} <- expect(raw["expect"], mode),
         {:ok, timeout} <- timeout(raw["timeout_s"]) do
      {:ok, %{"command" => command, "cwd" => cwd, "expect" => expect, "timeout_s" => timeout}}
    end
  end

  defp verify(_, _), do: {:error, "`verify` must be an object"}

  defp command(command) when is_binary(command) do
    if String.trim(command) != "" and not String.contains?(command, "\0") and
         String.length(command) <= @max_text,
       do: {:ok, String.trim(command)},
       else: {:error, "`verify.command` must be a non-blank command line"}
  end

  defp command(_), do: {:error, "`verify.command` is required"}

  defp cwd(nil), do: {:ok, "."}

  defp cwd(cwd) when is_binary(cwd) do
    if Path.type(cwd) == :relative and ".." not in Path.split(cwd) and
         not String.contains?(cwd, "\0"),
       do: {:ok, if(String.trim(cwd) == "", do: ".", else: cwd)},
       else: {:error, "`verify.cwd` must be a directory inside the repository"}
  end

  defp cwd(_), do: {:error, "`verify.cwd` must be a string"}

  defp expect(nil, _mode), do: {:ok, %{"exit" => 0, "contains" => nil}}

  defp expect(%{} = raw, mode) do
    raw = stringify(raw)
    exit = Map.get(raw, "exit") || 0
    contains = raw["contains"]

    with :ok <- known_keys(raw, @expect_keys, mode, "expect") do
      cond do
        not (is_integer(exit) and exit in 0..255) ->
          {:error, "`verify.expect.exit` must be 0..255"}

        not (is_nil(contains) or is_binary(contains)) ->
          {:error, "`verify.expect.contains` must be a string"}

        true ->
          {:ok, %{"exit" => exit, "contains" => contains}}
      end
    end
  end

  defp expect(_, _), do: {:error, "`verify.expect` must be an object"}

  defp timeout(nil), do: {:ok, nil}
  defp timeout(s) when is_integer(s) and s in 1..@max_timeout_s, do: {:ok, s}
  defp timeout(_), do: {:error, "`verify.timeout_s` must be 1..#{@max_timeout_s}"}

  defp duplicate_ids(items) do
    items
    |> Enum.frequencies_by(& &1["id"])
    |> Enum.filter(fn {_, n} -> n > 1 end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end
end
