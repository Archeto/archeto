defmodule Archeto.Screenshots.Tenant do
  @moduledoc """
  Renders `login.tenant_url` (bd-pewd4l) for one shot. The shot's tenant is its plan `tenant`,
  else `login.default_tenant`; with no tenant or no `tenant_url`, nothing changes. The template
  takes one of two forms:

    * **with `{{path}}`** (`/c/{{tenant}}{{path}}`): the URL form of an app path. It rewrites the
      shot's path, its `goto` steps and the in-session fixture marker path (`path/3`,
      `steps/2`), so redirect and marker checks compare against the rewritten path;
    * **without `{{path}}`** (`/switch-tenant/{{tenant}}?return_to={{return_to}}`): a path the
      browser visits once after login (`visit_path/3`); app paths stay as written.

  `{{tenant}}` is the slug `Archeto.Screenshots.Config` validated, `{{return_to}}` the shot's (or
  step's) path, URL-encoded. Only paths the operator configured are built: no header and no
  credential is ever added.
  """

  alias Archeto.Screenshots.Config

  @doc "The path to request for `path` under the shot's tenant."
  @spec path(Config.t(), map(), String.t()) :: String.t()
  def path(%Config{} = config, entry, path) do
    case template(config, entry) do
      {url, tenant} -> if rewrite?(url), do: rewrite(url, tenant, path), else: path
      nil -> path
    end
  end

  @doc "The shot's steps with each `goto` path run through `path/3`."
  @spec steps(Config.t(), map()) :: [map()]
  def steps(%Config{} = config, entry) do
    Enum.map(entry.steps, fn
      %{"action" => "goto", "path" => to} = step when is_binary(to) ->
        %{step | "path" => path(config, entry, to)}

      step ->
        step
    end)
  end

  @doc "The path to visit once after login for a shot of `path`, or `nil` when there is none."
  @spec visit_path(Config.t(), map(), String.t()) :: String.t() | nil
  def visit_path(%Config{} = config, entry, path) do
    with {url, tenant} <- template(config, entry),
         false <- rewrite?(url) do
      fill(url, tenant, path)
    else
      _ -> nil
    end
  end

  defp template(%Config{login: login}, entry) do
    url = login["tenant_url"]
    tenant = Map.get(entry, :tenant) || login["default_tenant"]
    if is_binary(url) and is_binary(tenant), do: {url, tenant}
  end

  defp rewrite?(url), do: String.contains?(url, "{{path}}")

  defp fill(url, tenant, path) do
    url
    |> String.replace("{{tenant}}", tenant)
    |> String.replace("{{return_to}}", URI.encode_www_form(path))
  end

  # `{{path}}` takes the path alone; its query and fragment go after the template's own, so
  # `{{path}}?tenant={{tenant}}` never ends up with two `?`. `{{path}}` is filled last: what a
  # path contains is never read as a placeholder.
  defp rewrite(url, tenant, path) do
    {rest, fragment} = split_at(path, "#")
    {bare, query} = split_at(rest, "?")
    filled = url |> fill(tenant, path) |> String.replace("{{path}}", bare)

    filled =
      case query do
        "?" <> params -> filled <> if(String.contains?(filled, "?"), do: "&", else: "?") <> params
        "" -> filled
      end

    filled <> fragment
  end

  # `{before, from the separator on}`.
  defp split_at(text, separator) do
    case String.split(text, separator, parts: 2) do
      [before, rest] -> {before, separator <> rest}
      [before] -> {before, ""}
    end
  end
end
