defmodule Archeto.PodModeSinglePredicateTest do
  @moduledoc """
  K8S-7 (bd-d7mksj): one detection path. Every pod/host decision in the deploy, self-update,
  dashboard update and doctor branches reads the K8S-14 pod-mode profile
  (`Archeto.PodMode.enabled?/0` on the server, which is `Archeto.Env.pod_mode?/1` unless a
  test pins it; `Archeto.Env.pod_mode?/0` in the `arb` escript, which has no `:archeto`).
  No second probe (`KUBERNETES_SERVICE_HOST`, the service-account token) may appear.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  # The predicate, either spelling.
  @predicate ~r/Archeto\.Env\.pod_mode\?|PodMode\.enabled\?/

  # Every call site with a host branch and a pod branch.
  @deciders %{
    "apps/archeto_cli/lib/archeto_cli/cmd/release_deploy.ex" => "arb server deploy",
    "apps/archeto_cli/lib/archeto_cli/cmd/self_update.ex" => "arb self-update",
    "apps/archeto_cli/lib/archeto_cli/cmd/doctor/checks.ex" => "arb doctor (host-only checks)",
    "apps/archeto/lib/archeto/release/self_deploy.ex" =>
      "server self-deploy / POST /api/release/deploy",
    "apps/archeto/lib/archeto/release/install_kind.ex" => "update instructions",
    "apps/archeto/lib/archeto/doctor/pod_mode.ex" => "doctor's pod rows",
    "apps/archeto_web/lib/archeto_web/components/layouts.ex" => "the dashboard's Update button"
  }

  # The node controller is a different process with its own, legitimate use of the in-cluster
  # environment (it talks to the Kubernetes API); it is not a pod/host decision.
  @excluded_dir "apps/archeto/lib/archeto/node_agent/k8s/"

  for {file, what} <- @deciders do
    test "#{what} (#{file}) reads the pod-mode predicate" do
      assert File.read!(Path.join(@root, unquote(file))) =~ @predicate
    end
  end

  test "no source file outside the node controller probes the cluster environment itself" do
    offenders =
      for path <- Path.wildcard(Path.join(@root, "apps/*/lib/**/*.ex")),
          rel = Path.relative_to(path, @root),
          not String.starts_with?(rel, @excluded_dir),
          body = File.read!(path),
          body =~ "KUBERNETES_SERVICE_HOST" or body =~ "serviceaccount/token" or
            body =~ "/var/run/secrets/kubernetes.io",
          do: rel

    assert offenders == []
  end

  test "the ways to ask are the profile's own: Archeto.PodMode.enabled? is Env.pod_mode? underneath" do
    prior = Application.get_env(:archeto, Archeto.PodMode)
    on_exit(fn -> restore(prior) end)

    for flag <- ["1", "true", "yes", "on", "0", "", "no"] do
      Application.put_env(:archeto, Archeto.PodMode, env: %{"WARDMAST_POD_MODE" => flag})

      assert Archeto.PodMode.enabled?() ==
               Archeto.Env.pod_mode?(%{"WARDMAST_POD_MODE" => flag})
    end
  end

  defp restore(nil), do: Application.delete_env(:archeto, Archeto.PodMode)
  defp restore(prior), do: Application.put_env(:archeto, Archeto.PodMode, prior)
end
