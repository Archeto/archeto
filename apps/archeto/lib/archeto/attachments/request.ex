defmodule Archeto.Attachments.Request do
  @moduledoc """
  The shared body of an attach call, for the REST controller and the MCP tool
  (bd-0vq96f): string-keyed params in, `Archeto.Attachments` calls out, so the two
  surfaces accept exactly the same thing.

  A call is **either** one file (`data` plus optional `filename`, `caption`,
  `path`, and for images `role` / `shot_id` / `viewport` / `theme`) **or** a
  batch (`files`: a list of such objects, each with its own `data` and `path`).
  Never both. A batch is all-or-nothing and its errors name the entry
  (`files[2]: ...`). The response is `%{attachment: map}` for one file and
  `%{attachments: [map]}` for a batch.
  """

  alias Archeto.Attachments
  alias Archeto.Tasks.Issue

  @fields ~w(filename caption path role shot_id viewport theme)

  @doc "Attach what `params` describes to `issue`, as `source`."
  @spec attach(Issue.t(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def attach(%Issue{} = issue, params, source) when is_map(params) do
    case {Map.has_key?(params, "data"), Map.has_key?(params, "files")} do
      {true, true} ->
        {:error, {:invalid, "give either `data` (one file) or `files` (a batch), not both"}}

      {false, true} ->
        attach_many(issue, params["files"], source)

      _ ->
        attach_one(issue, params, source)
    end
  end

  defp attach_one(issue, params, source) do
    with {:ok, attrs} <- entry_attrs(params),
         {:ok, att} <- Attachments.create(issue, attrs, source: source) do
      {:ok, %{attachment: Attachments.serialize(att)}}
    end
  end

  defp attach_many(issue, files, source) when is_list(files) do
    max = Attachments.limits().max_ticket_files

    cond do
      files == [] ->
        {:error, {:invalid, "`files` must hold at least one file"}}

      length(files) > max ->
        {:error,
         {:conflict, "a ticket holds at most #{max} attachments; `files` has #{length(files)}",
          %{reason: "ticket_file_limit", limit: max}}}

      true ->
        with {:ok, entries} <- entries(files),
             {:ok, atts} <- Attachments.create_many(issue, entries, source: source) do
          {:ok, %{attachments: Enum.map(atts, &Attachments.serialize/1)}}
        end
    end
  end

  defp attach_many(_issue, _files, _source),
    do: {:error, {:invalid, "`files` must be a list of {data, path, ...} objects"}}

  defp entries(files) do
    files
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {file, index}, {:ok, acc} ->
      with true <- is_map(file),
           {:ok, attrs} <- entry_attrs(file) do
        {:cont, {:ok, [attrs | acc]}}
      else
        false -> {:halt, {:error, {:invalid, "files[#{index}] must be an object"}}}
        {:error, error} -> {:halt, {:error, prefix(error, "files[#{index}]")}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp prefix({kind, message}, label), do: {kind, "#{label}: #{message}"}
  defp prefix({kind, message, meta}, label), do: {kind, "#{label}: #{message}", meta}

  defp entry_attrs(params) do
    with {:ok, data} <- Attachments.decode_base64(params["data"]) do
      attrs =
        for key <- @fields, Map.has_key?(params, key), into: %{data: data} do
          {String.to_existing_atom(key), params[key]}
        end

      {:ok, attrs}
    end
  end
end
