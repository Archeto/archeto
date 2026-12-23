defmodule Archeto.Worker.BranchProtection do
  @moduledoc """
  Whether a branch may be pushed to without review (bd-3u5jb2,
  `docs/design/story-planning-support.md` §6.3): what an epic pair session's
  Done asks the forge before the server pushes a story branch.

  `check/4` answers `:unprotected`, `{:protected, why}` or `{:unknown, why}`, and
  **only `:unprotected` may push**. No token, a failed or denied request, an
  answer that is not about the branch asked for, and a remote that is neither
  GitHub nor GitLab are all `:unknown`. There is no override.

  The forge's own refusal of the push is not relied on: an App or an admin can
  be on a bypass list, and a GitLab deploy key can be allowed to push to a
  protected branch.

  The token that reads the protection follows the repo's push credential:

  | Push credential | Token |
  |---|---|
  | `github_app` | the App's installation token |
  | `token`, `gitlab_project_token`, `gitlab_bot_token` | the credential's own token |
  | `deploy_key`, `legacy_operator` | the merger's `credentials_ref` |

  A token is sent only to the host it is for: a credential entry's `host`, and
  for the merger's token the merger's own forge, must match the remote's.
  """

  alias Archeto.Agents.CredentialsRef
  alias Archeto.Mergers
  alias Archeto.Mergers.Gitlab.Endpoint
  alias Archeto.Tasks.RepoConfig
  alias Archeto.Tasks.Workspace
  alias Archeto.Worker.GitCredential
  alias Archeto.Worker.HostCredential

  @type verdict :: :unprotected | {:protected, String.t()} | {:unknown, String.t()}

  # Rules that do not restrict an ordinary push to an existing branch.
  @harmless_rules ~w(creation deletion non_fast_forward)

  @rules_per_page 100
  @max_rule_pages 10

  # Kinds whose own token reads the protection; the rest use the merger's.
  @own_token_kinds [:github_app, :token, :gitlab_project_token, :gitlab_bot_token]

  @doc """
  The protection of `branch` in `repo`.

  Options: `:remote_url` (the URL pushes go to; default: the `origin` of the
  repo's `repo_paths` checkout), `:req_options` (forge requests; default
  `config :archeto, :branch_protection_req_options`) and
  `:credential_req_options` (token mints).
  """
  @spec check(Workspace.t(), String.t(), String.t(), keyword()) :: verdict()
  def check(%Workspace{} = workspace, repo, branch, opts \\ [])
      when is_binary(repo) and is_binary(branch) do
    with {:ok, url} <- remote_url(workspace, repo, opts),
         {:ok, remote} <- parse_remote(url),
         {:ok, forge} <- forge(workspace, repo, remote),
         {:ok, token} <- token(workspace, repo, forge, remote, opts) do
      ask(forge, remote, branch, token, opts)
    end
  rescue
    e -> {:unknown, "the check raised #{inspect(e.__struct__)}"}
  end

  @doc """
  The host and `owner/repo` path a git remote URL names, or `{:unknown, why}`
  for one that names no forge repository (a local path, another scheme).
  """
  @spec parse_remote(String.t()) ::
          {:ok, %{host: String.t(), path: String.t()}} | {:unknown, String.t()}
  def parse_remote(url) when is_binary(url) do
    {host, path} =
      case URI.parse(url) do
        %URI{scheme: scheme, host: host, path: path}
        when scheme in ["http", "https", "ssh", "git"] ->
          {host, path}

        _ ->
          case Regex.run(~r/\A(?:[^\/@:]+@)?([A-Za-z0-9.-]{2,}):(?!\/\/)(.+)\z/, url) do
            [_, host, path] -> {host, path}
            _ -> {nil, nil}
          end
      end

    path = path && path |> String.trim("/") |> String.replace_suffix(".git", "")

    if is_binary(host) and host != "" and valid_path?(path) do
      {:ok, %{host: String.downcase(host), path: path}}
    else
      {:unknown, "the remote is not a GitHub or GitLab repository URL"}
    end
  end

  defp valid_path?(path) when is_binary(path) do
    segments = String.split(path, "/")

    length(segments) >= 2 and
      Enum.all?(segments, &(&1 =~ ~r/\A[A-Za-z0-9_.-]+\z/ and &1 not in [".", ".."]))
  end

  defp valid_path?(_), do: false

  # ---- where to ask ----------------------------------------------------------

  defp remote_url(workspace, repo, opts) do
    case Keyword.get_lazy(opts, :remote_url, fn -> checkout_origin(workspace, repo) end) do
      url when is_binary(url) and url != "" -> {:ok, url}
      _ -> {:unknown, "the repo has no origin remote"}
    end
  end

  defp checkout_origin(%Workspace{config: %{"repo_paths" => %{} = paths}}, repo) do
    with path when is_binary(path) <-
           paths |> RepoConfig.find_entry(repo) |> RepoConfig.repo_path_from_config(),
         {url, 0} <-
           System.cmd("git", ["-C", path, "config", "--get", "remote.origin.url"],
             stderr_to_stdout: true
           ) do
      String.trim(url)
    else
      _ -> nil
    end
  end

  defp checkout_origin(_workspace, _repo), do: nil

  # `%{kind: :github | :gitlab, api: url, tls: req options}`
  defp forge(_workspace, _repo, %{host: "github.com"}),
    do: {:ok, %{kind: :github, api: "https://api.github.com", tls: []}}

  defp forge(workspace, repo, %{host: "gitlab.com"}) do
    {_strategy, config} = merger(workspace, repo)
    {:ok, gitlab_forge("https://gitlab.com/api/v4", config)}
  end

  # A self-hosted forge is one the operator's configuration names.
  defp forge(workspace, repo, %{host: host}) do
    {strategy, config} = merger(workspace, repo)

    cond do
      strategy == "github" and url_host(config["base_url"]) == host ->
        {:ok, %{kind: :github, api: trim(config["base_url"]), tls: []}}

      strategy == "gitlab" and url_host(gitlab_base(config)) == host ->
        {:ok, gitlab_forge(gitlab_base(config) <> "/api/v4", config)}

      true ->
        entry_forge(workspace, repo, host)
    end
  end

  defp entry_forge(workspace, repo, host) do
    case GitCredential.plan(workspace, repo) do
      {:ok, %GitCredential{mode: :scoped, entry: %{kind: kind, host: entry_host} = entry}} ->
        cond do
          String.downcase(entry_host) != host ->
            unsupported(host)

          kind in [:gitlab_project_token, :gitlab_bot_token] ->
            {:ok, gitlab_forge(entry.api_url || "https://#{host}/api/v4", stringify(entry))}

          kind == :github_app ->
            {:ok,
             %{kind: :github, api: trim(entry.api_url || "https://#{host}/api/v3"), tls: []}}

          true ->
            unsupported(host)
        end

      _ ->
        unsupported(host)
    end
  end

  defp unsupported(host),
    do: {:unknown, "#{host} is not a configured GitHub or GitLab instance"}

  defp gitlab_forge(api, config) do
    tls = Endpoint.req_options(%{ca_cacertfile: Endpoint.ca_from_raw(config)})
    %{kind: :gitlab, api: trim(api), tls: tls}
  end

  defp stringify(%{ca_cacertfile: path}), do: %{"ca_cacertfile" => path}

  defp gitlab_base(config) do
    Endpoint.from_raw(config) || "https://#{config["host"] || "gitlab.com"}"
  end

  defp merger(workspace, repo) do
    merge = Mergers.merge_config(workspace, repo)
    config = Map.get(merge, "config")

    {Map.get(merge, "strategy"), if(is_map(config), do: config, else: %{})}
  end

  defp url_host(url) when is_binary(url) do
    case URI.parse(url).host do
      "api.github.com" -> "github.com"
      host when is_binary(host) -> String.downcase(host)
      nil -> nil
    end
  end

  defp url_host(_), do: nil

  defp trim(url), do: String.trim_trailing(url, "/")

  # ---- the token -------------------------------------------------------------

  defp token(workspace, repo, forge, remote, opts) do
    case GitCredential.plan(workspace, repo) do
      {:ok, %GitCredential{mode: :scoped, entry: %{kind: kind} = entry}}
      when kind in @own_token_kinds ->
        with :ok <- check_host(entry, remote),
             do: own_token(workspace, repo, kind, remote, opts)

      {:ok, %GitCredential{mode: mode}} when mode in [:scoped, :legacy] ->
        merger_token(workspace, repo, forge, remote)

      _ ->
        {:unknown, "no push credential is configured for the repo, so there is no token"}
    end
  end

  defp check_host(%{host: host}, %{host: remote_host}) do
    if String.downcase(host) == remote_host,
      do: :ok,
      else:
        {:unknown,
         "no token: the repo's credential is for #{host}, and the remote is on #{remote_host}"}
  end
  defp mint_req([]), do: []
  defp mint_req(req), do: [req_options: req]


  defp own_token(workspace, repo, kind, remote, opts) do
    mint_opts =
      [remote: remote.path] ++
        case Keyword.fetch(opts, :credential_req_options) do
          {:ok, req} -> [req_options: req]
          :error -> Application.get_env(:archeto, :host_credential_req_options, []) |> mint_req()
        end

    result =
      if kind == :github_app do
        HostCredential.forge_token(workspace, repo, mint_opts)
      else
        with {:ok, credential} <- HostCredential.for_repo(workspace, repo, mint_opts),
             do: {:ok, HostCredential.token(credential)}
      end

    case result do
      {:ok, token} when is_binary(token) and token != "" ->
        {:ok, token}

      {:ok, _} ->
        {:unknown, "the repo's credential yields no API token"}

      {:error, reason} ->
        {:unknown, "no token: " <> HostCredential.format_error(reason)}
    end
  end

  # The merger's `credentials_ref`, only for the forge and host the merger is for.
  defp merger_token(workspace, repo, %{kind: kind}, %{host: host}) do
    {strategy, config} = merger(workspace, repo)

    cond do
      strategy != Atom.to_string(kind) ->
        {:unknown, "no token: the workspace's merger is not configured for #{kind}"}

      merger_host(kind, config) != host ->
        {:unknown, "no token: the workspace's merger is not for #{host}"}

      true ->
        raw = CredentialsRef.embed_secrets(config, Workspace.secrets_map(workspace))

        case CredentialsRef.resolve(config["credentials_ref"], raw) do
          {:ok, token} -> {:ok, token}
          _ -> {:unknown, "no token: the merger's credentials_ref does not resolve"}
        end
    end
  end

  defp merger_host(:github, config), do: url_host(config["base_url"]) || "github.com"
  defp merger_host(:gitlab, config), do: url_host(gitlab_base(config))

  # ---- the questions ---------------------------------------------------------

  defp ask(%{kind: :github} = forge, %{path: path}, branch, token, opts) do
    with [owner, repo] <- String.split(path, "/"),
         base = "#{forge.api}/repos/#{owner}/#{repo}",
         encoded = URI.encode(branch, &(URI.char_unreserved?(&1) or &1 == ?/)),
         headers = [
           {"authorization", "Bearer " <> token},
           {"accept", "application/vnd.github+json"}
         ],
         :unprotected <- ask_branch(forge, "#{base}/branches/#{encoded}", headers, branch, opts) do
      ask_rules(forge, "#{base}/rules/branches/#{encoded}", headers, opts, 1, [])
    else
      segments when is_list(segments) -> {:unknown, "#{path} is not an owner/repo"}
      verdict -> verdict
    end
  end

  defp ask(%{kind: :gitlab} = forge, %{path: path}, branch, token, opts) do
    encode = &URI.encode(&1, fn char -> URI.char_unreserved?(char) end)
    url = "#{forge.api}/projects/#{encode.(path)}/repository/branches/#{encode.(branch)}"

    ask_branch(forge, url, [{"private-token", token}], branch, opts)
  end

  defp ask_branch(forge, url, headers, branch, opts) do
    case get(forge, url, headers, [], opts) do
      {:ok, %{"name" => ^branch, "protected" => false}} -> :unprotected
      {:ok, %{"name" => ^branch, "protected" => true}} -> {:protected, "the branch is protected"}
      {:ok, _} -> {:unknown, "the forge did not say whether #{branch} is protected"}
      {:unknown, _} = unknown -> unknown
    end
  end

  defp ask_rules(_forge, _url, _headers, _opts, page, _acc) when page > @max_rule_pages,
    do: {:unknown, "more branch rules than can be read"}

  defp ask_rules(forge, url, headers, opts, page, acc) do
    case get(forge, url, headers, [per_page: @rules_per_page, page: page], opts) do
      {:ok, rules} when is_list(rules) ->
        acc = acc ++ rules

        if length(rules) < @rules_per_page,
          do: judge_rules(acc),
          else: ask_rules(forge, url, headers, opts, page + 1, acc)

      {:ok, _} ->
        {:unknown, "the forge's branch rules could not be read"}

      {:unknown, _} = unknown ->
        unknown
    end
  end

  defp judge_rules(rules) do
    restricting =
      for rule <- rules, type = rule_type(rule), type not in @harmless_rules, uniq: true, do: type

    case restricting do
      [] -> :unprotected
      types -> {:protected, "ruleset rules apply: #{Enum.join(Enum.sort(types), ", ")}"}
    end
  end

  defp rule_type(%{"type" => type}) when is_binary(type), do: type
  defp rule_type(_), do: "unreadable rule"

  defp get(forge, url, headers, params, opts) do
    request =
      [
        url: url,
        headers: headers,
        params: params,
        retry: false,
        # A renamed branch answers with a redirect, which is not an answer.
        redirect: false,
        receive_timeout: 10_000
      ]
      |> Keyword.merge(Archeto.Forge.Trust.req_options())
      |> Keyword.merge(forge.tls)
      |> Keyword.merge(req_options(opts))

    case Req.get(request) do
      {:ok, %Req.Response{status: 200, body: body}} -> {:ok, body}
      {:ok, %Req.Response{status: status}} -> {:unknown, "the forge answered HTTP #{status}"}
      {:error, _} -> {:unknown, "the forge could not be reached"}
    end
  end

  defp req_options(opts) do
    Keyword.get_lazy(opts, :req_options, fn ->
      Application.get_env(:archeto, :branch_protection_req_options, [])
    end)
  end
end
