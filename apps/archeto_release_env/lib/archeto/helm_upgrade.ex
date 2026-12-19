defmodule Archeto.HelmUpgrade do
  @moduledoc """
  The `helm upgrade` command that moves a Kubernetes (pod-mode) server to a new version
  (K8S-7, bd-d7mksj). In a pod the image is the release: the server never swaps itself,
  so `archeto server deploy`, the dashboard's Update button and `POST /api/release/deploy`
  show this command instead of acting.

  The chart sets what the command needs on the server container (`charts/archeto`):

    * `ARCHETO_HELM_RELEASE` — the Helm release name;
    * `ARCHETO_HELM_NAMESPACE` — the release namespace (the downward API);
    * `ARCHETO_CHART_REF` — where `helm upgrade` finds the chart (`chartRef`);
    * `ARCHETO_IMAGE` — the image the pod runs (a digest-pinned one needs its digest cleared,
      or the digest would win over the new tag).

  Anything unset becomes an `<angle-bracket>` placeholder, so the text is always a command
  the operator can finish by hand rather than a wrong one. Dependency-free (lives in
  `:archeto_release_env`) so the server and the `arb` escript print the same command.
  """

  alias Archeto.Env

  @default_chart "oci://ghcr.io/archeto/charts/archeto"
  @version_re ~r/\Av?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)\z/
  @safe_re ~r/\A[A-Za-z0-9._\/:@=+,-]+\z/

  @type env :: %{optional(String.t()) => String.t()} | nil

  @doc """
  The command for `version` (`"v1.2.3"` or `"1.2.3"`; anything else becomes `<version>`).
  `env` is an explicit map for tests; the default is the OS environment.
  """
  @spec command(String.t() | nil, env()) :: String.t()
  def command(version, env \\ nil) do
    bare = bare_version(version)
    chart = value(env, "WARDMAST_CHART_REF") || @default_chart

    [
      "helm upgrade",
      quote_arg(value(env, "WARDMAST_HELM_RELEASE") || "<release>"),
      quote_arg(chart),
      "--version",
      bare,
      "-n",
      quote_arg(value(env, "WARDMAST_HELM_NAMESPACE") || "<namespace>"),
      "--reuse-values",
      "--set",
      "image.tag=v" <> bare
    ]
    |> Enum.join(" ")
    |> Kernel.<>(digest_clause(env))
  end

  @doc """
  Why there is no in-place update here, and the command that does it. One paragraph, shared
  by the CLI, the REST route and the dashboard.
  """
  @spec instructions(String.t() | nil, env()) :: String.t()
  def instructions(version, env \\ nil) do
    "this server runs in pod mode (Kubernetes): the image is the release, so it does not " <>
      "deploy or update itself. Upgrade it with Helm: " <> command(version, env)
  end

  @doc "The configured release and namespace (nil when the pod's env does not name them)."
  @spec details(env()) :: %{release: String.t() | nil, namespace: String.t() | nil}
  def details(env \\ nil) do
    %{
      release: value(env, "WARDMAST_HELM_RELEASE"),
      namespace: value(env, "WARDMAST_HELM_NAMESPACE")
    }
  end

  defp bare_version(version) when is_binary(version) do
    case Regex.run(@version_re, version) do
      [_, bare] -> bare
      _ -> "<version>"
    end
  end

  defp bare_version(_), do: "<version>"

  # `image.digest` wins over `image.tag` in the chart, and `--reuse-values` keeps it: clear it
  # when the running image is pinned by one, or the upgrade would change nothing.
  defp digest_clause(env) do
    if String.contains?(value(env, "WARDMAST_IMAGE") || "", "@sha256:"),
      do: " --set image.digest=\"\"",
      else: ""
  end

  defp quote_arg(arg) do
    if Regex.match?(@safe_re, arg) or Regex.match?(~r/\A<[a-z]+>\z/, arg),
      do: arg,
      else: "'" <> String.replace(arg, "'", "'\\''") <> "'"
  end

  defp value(env, name) do
    case if(is_map(env), do: Env.get_from(env, name), else: Env.get(name)) do
      v when is_binary(v) and v != "" -> v
      _ -> nil
    end
  end
end
