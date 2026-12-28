defmodule Archeto.NodeAgent.K8s.HelmChartTest do
  @moduledoc """
  KH5 (bd-2u4lpp): the hand-written `charts/archeto-node` Helm chart
  (`docs/design/remote-workers.md` §20.5-§20.7, OD5 / OD9).

  The static tests read the chart's files and need nothing installed. The `:helm`
  tests render it with the `helm` binary and are skipped where it is absent (CI's
  `helm-chart` job installs it and runs `scripts/helm-chart-check.sh`, which is the
  lint + kubeconform half). The full chart-vs-`InstallManifest` document diff is `helm_chart_parity_test.exs`
  (KH6); here the two renderers are only held to the same kinds and names.
  """
  use ExUnit.Case, async: true

  alias Archeto.NodeAgent.K8s.{ControllerConfig, InstallManifest}

  @chart Path.expand("../../../../../../charts/archeto-node", __DIR__)
  @helm System.find_executable("helm")

  @direct [
    "primary.url=https://arbiter.example.test",
    "networkPolicy.controllerEgress.primaryCIDRs={100.64.0.10/32,100.64.0.11/32}"
  ]

  describe "chart files" do
    # bd-xm2kvv: these hold without a helm binary; the rendered half is under :helm below.
    test "the CA bundle and egress-port values exist in values, schema and templates" do
      values = YamlElixir.read_from_file!(Path.join(@chart, "values.yaml"))
      schema = Jason.decode!(File.read!(Path.join(@chart, "values.schema.json")))

      assert values["primary"]["caBundle"] == %{
               "pem" => "",
               "secretName" => "",
               "configMapName" => "",
               "key" => "ca.crt"
             }

      assert values["networkPolicy"]["apiServerPorts"] == [6443, 443]
      assert values["networkPolicy"]["controllerEgress"]["primaryPorts"] == []

      props = schema["properties"]
      assert props["primary"]["properties"]["caBundle"]["additionalProperties"] == false
      assert props["networkPolicy"]["properties"]["apiServerPorts"]

      assert props["networkPolicy"]["properties"]["controllerEgress"]["properties"][
               "primaryPorts"
             ]

      deployment = File.read!(Path.join(@chart, "templates/node/deployment.yaml"))
      assert deployment =~ "ARB_PRIMARY_CA_FILE"
      assert deployment =~ "/etc/arb/ca"

      policies = File.read!(Path.join(@chart, "templates/bootstrap/networkpolicies.yaml"))
      assert policies =~ ".Values.networkPolicy.apiServerPorts"
      assert policies =~ "controllerEgress.primaryPorts"
    end

    test "Chart.yaml names the chart and pins a minimum Kubernetes version" do
      chart = YamlElixir.read_from_file!(Path.join(@chart, "Chart.yaml"))
      assert chart["name"] == "archeto-node"
      assert chart["apiVersion"] == "v2"
      assert chart["kubeVersion"] =~ ">="
    end

    # bd-4jzgwa: the chart and the controller image are `wardmast-*`. The only `arbiter` left
    # is the tailnet ACL tag (it lives in the operator's tailnet policy, not here), an
    # example hostname/registry in values, and the worker image's runtime-contract label.
    test "no object, label, image or helper still carries the pre-rename arbiter name" do
      allowed = [
        "tag:arbiter-node",
        "arbiter.example",
        "example.test/arbiter",
        "arbiter.containerfile"
      ]

      leftovers =
        @chart
        |> Path.join("**/*")
        |> Path.wildcard(match_dot: true)
        |> Enum.filter(&File.regular?/1)
        |> Enum.flat_map(fn file ->
          file
          |> File.read!()
          |> String.split("\n")
          |> Enum.with_index(1)
          |> Enum.reject(fn {line, _} -> not (line =~ ~r/arbiter/i) end)
          |> Enum.reject(fn {line, _} -> Enum.any?(allowed, &String.contains?(line, &1)) end)
          |> Enum.map(fn {line, n} -> "#{Path.relative_to(file, @chart)}:#{n}: #{line}" end)
        end)

      assert leftovers == []

      values = YamlElixir.read_from_file!(Path.join(@chart, "values.yaml"))
      assert values["image"]["repository"] == "ghcr.io/archeto/archeto-controller"
      assert values["chartRef"] == "oci://ghcr.io/archeto/charts/archeto-node"
    end

    test "values.schema.json rejects unknown keys at every object level" do
      schema = @chart |> Path.join("values.schema.json") |> File.read!() |> Jason.decode!()
      assert open_objects(schema, "$") == []
    end

    test "mode is a closed enum of all, bootstrap, node and defaults to all" do
      schema = @chart |> Path.join("values.schema.json") |> File.read!() |> Jason.decode!()
      assert schema["properties"]["mode"]["enum"] == ["all", "bootstrap", "node"]

      values = YamlElixir.read_from_file!(Path.join(@chart, "values.yaml"))
      assert values["mode"] == "all"
    end

    test "the controller config template renders runtime_handler from runtimeClass.handler" do
      text = File.read!(Path.join(@chart, "templates/node/configmaps.yaml"))
      assert text =~ ~s("runtime_handler" (.Values.runtimeClass.handler)
    end

    # bd-db8ez4: the event feed had a ConfigMap key but no chart value, so an operator could
    # not turn it off without a hand edit the next `helm upgrade` overwrote.
    test "workers.eventFeed is a value, a schema property and a controller.yaml key" do
      values = YamlElixir.read_from_file!(Path.join(@chart, "values.yaml"))
      assert Map.has_key?(values["workers"], "eventFeed")
      assert values["workers"]["eventFeed"] == nil, "the default must stay the controller's"

      schema = @chart |> Path.join("values.schema.json") |> File.read!() |> Jason.decode!()

      assert schema["properties"]["workers"]["properties"]["eventFeed"]["type"] == [
               "boolean",
               "null"
             ]

      text = File.read!(Path.join(@chart, "templates/node/configmaps.yaml"))
      assert text =~ ~s(kindIs "bool" $w.eventFeed)
      assert text =~ ~s("event_feed")
    end

    # bd-bmecet: the controller must not share the workers' -100 class.

    test "the controller defaults to its own PriorityClass, above the workers'" do
      values = YamlElixir.read_from_file!(Path.join(@chart, "values.yaml"))

      assert values["controller"]["priorityClassName"] == "wardmast-controller"

      assert values["controller"]["priorityClassName"] !=
               values["placement"]["priorityClass"]["name"]

      assert values["controller"]["priorityClass"]["value"] >
               values["placement"]["priorityClass"]["value"]

      assert values["controller"]["priorityClass"]["value"] > 0
      assert values["controller"]["priorityClass"]["preemptionPolicy"] == "PreemptLowerPriority"

      deployment = File.read!(Path.join(@chart, "templates/node/deployment.yaml"))
      assert deployment =~ ".Values.controller.priorityClassName"
      refute deployment =~ "placement.priorityClass"

      schema = @chart |> Path.join("values.schema.json") |> File.read!() |> Jason.decode!()
      controller = schema["properties"]["controller"]["properties"]
      assert Map.has_key?(controller, "priorityClassName")

      assert controller["priorityClass"]["properties"]["preemptionPolicy"]["enum"] ==
               ["PreemptLowerPriority", "Never"]
    end

    test "no template renders a Namespace or grants the patch verb" do
      for file <- Path.wildcard(Path.join(@chart, "templates/**/*.{yaml,tpl,txt}")) do
        text = File.read!(file)
        refute text =~ ~r/^kind:\s*Namespace\b/m, "#{file} templates a Namespace"
        refute text =~ ~r/\bpatch\b/, "#{file} mentions the patch verb"
      end
    end
  end

  describe "rendered (needs helm)" do
    @describetag :helm
    @describetag skip: is_nil(@helm) && "helm is not installed"

    test "mode all renders the same kinds and names as the raw manifests" do
      {:ok, spec} =
        InstallManifest.parse(%{
          "name" => "mesaana",
          "primary_cidrs" => "100.64.0.10/32,100.64.0.11/32",
          "self_upgrade" => "off"
        })

      {:ok, raw} =
        InstallManifest.render(spec,
          image: "x/controller:1",
          primary_url: "https://p",
          registry: "x"
        )

      # The chart does not template the Namespace (§20.6), and the join Secret only
      # appears for `--set-file`.
      expected =
        raw |> Enum.map(&identity/1) |> Enum.reject(&match?({"Namespace", _}, &1)) |> Enum.sort()

      assert render!(@direct, release: "mesaana") |> Enum.map(&identity/1) |> Enum.sort() ==
               expected
    end

    test "gvisor via the chart renders runtime_class and runtime_handler into controller.yaml" do
      docs =
        render!(@direct ++ ["placement.runtimeClassName=gvisor", "runtimeClass.handler=runsc"])

      config = find!(docs, "ConfigMap", "wardmast-controller-config")
      assert {:ok, parsed} = ControllerConfig.parse(config["data"]["controller.yaml"])
      assert parsed.placement["runtime_class"] == "gvisor"
      assert parsed.placement["runtime_handler"] == "runsc"
    end

    test "workers.eventFeed=false reaches controller.yaml, and the default leaves the key out" do
      config =
        find!(
          render!(@direct ++ ["workers.eventFeed=false"]),
          "ConfigMap",
          "wardmast-controller-config"
        )

      assert config["data"]["controller.yaml"] =~ ~r/^event_feed: false$/m

      assert {:ok, %{event_feed: false}} =
               ControllerConfig.parse(config["data"]["controller.yaml"])

      config =
        find!(
          render!(@direct ++ ["workers.eventFeed=true"]),
          "ConfigMap",
          "wardmast-controller-config"
        )

      assert {:ok, %{event_feed: true}} =
               ControllerConfig.parse(config["data"]["controller.yaml"])

      config = find!(render!(@direct), "ConfigMap", "wardmast-controller-config")
      refute config["data"]["controller.yaml"] =~ "event_feed"
      assert {:ok, parsed} = ControllerConfig.parse(config["data"]["controller.yaml"])
      refute Map.has_key?(parsed, :event_feed)
    end

    test "workers.eventFeed refuses a non-boolean" do
      assert {:error, out} = helm_template(@direct ++ ["workers.eventFeed=maybe"])
      assert out =~ "eventFeed"
    end

    test "the controller gets its own PriorityClass by default, the Deployment uses it" do
      docs = render!(@direct)
      worker = find!(docs, "PriorityClass", "wardmast-worker")
      controller = find!(docs, "PriorityClass", "wardmast-controller")

      assert controller["value"] > worker["value"]
      assert controller["value"] == 1000
      assert controller["preemptionPolicy"] == "PreemptLowerPriority"
      assert worker["preemptionPolicy"] == "Never"

      deployment = find!(docs, "Deployment", "wardmast-controller")
      assert deployment["spec"]["template"]["spec"]["priorityClassName"] == "wardmast-controller"
    end

    test "controller.priorityClass* values override the name, value and policy" do
      docs =
        render!(
          @direct ++
            [
              "controller.priorityClassName=arbiter-ctl",
              "controller.priorityClass.value=5000",
              "controller.priorityClass.preemptionPolicy=Never"
            ]
        )

      controller = find!(docs, "PriorityClass", "arbiter-ctl")
      assert controller["value"] == 5000
      assert controller["preemptionPolicy"] == "Never"
      refute Enum.any?(docs, &(identity(&1) == {"PriorityClass", "wardmast-controller"}))

      deployment = find!(docs, "Deployment", "wardmast-controller")
      assert deployment["spec"]["template"]["spec"]["priorityClassName"] == "arbiter-ctl"
    end

    test "create=false names the class without rendering it; an empty name sets none" do
      docs = render!(@direct ++ ["controller.priorityClass.create=false"])
      refute Enum.any?(docs, &(identity(&1) == {"PriorityClass", "wardmast-controller"}))

      deployment = find!(docs, "Deployment", "wardmast-controller")
      assert deployment["spec"]["template"]["spec"]["priorityClassName"] == "wardmast-controller"

      docs = render!(@direct ++ ["controller.priorityClassName="])
      deployment = find!(docs, "Deployment", "wardmast-controller")
      refute Map.has_key?(deployment["spec"]["template"]["spec"], "priorityClassName")
      assert length(Enum.filter(docs, &(&1["kind"] == "PriorityClass"))) == 1
    end

    test "a controller class that does not outrank the workers' is refused" do
      assert {:error, out} = helm_template(@direct ++ ["controller.priorityClass.value=-100"])
      assert out =~ "must be greater than placement.priorityClass.value"
    end

    test "mode node renders no PriorityClass, mode bootstrap both" do
      refute "PriorityClass" in kinds(render!(@direct ++ ["mode=node"]))

      names =
        for %{"kind" => "PriorityClass"} = doc <- render!(@direct ++ ["mode=bootstrap"]),
            do: doc["metadata"]["name"]

      assert Enum.sort(names) == ["wardmast-controller", "wardmast-worker"]
    end

    test "mode node holds no guardrail and mode bootstrap no controller" do
      node_kinds = render!(@direct ++ ["mode=node"]) |> kinds()
      bootstrap_kinds = render!(@direct ++ ["mode=bootstrap"]) |> kinds()

      for kind <- ~w(PriorityClass ResourceQuota LimitRange NetworkPolicy) do
        refute kind in node_kinds
        assert kind in bootstrap_kinds
      end

      for kind <- ~w(Deployment Role RoleBinding Service Lease ServiceAccount) do
        assert kind in node_kinds
        refute kind in bootstrap_kinds
      end
    end

    test "the Role never grants patch and the Deployment says Helm owns the upgrade" do
      docs = render!(@direct, release: "mesaana")
      role = find!(docs, "Role", "wardmast-controller")
      verbs = role["rules"] |> Enum.flat_map(& &1["verbs"])
      refute "patch" in verbs

      env = controller_env(find!(docs, "Deployment", "wardmast-controller"))
      assert env["ARB_K8S_SELF_UPGRADE"] == "false"
      assert env["ARB_INSTALL_METHOD"] == "helm"
      assert env["RELEASE_MODE"] == "interactive"
      assert env["ERL_AFLAGS"] == "+S 2:2"
      assert env["ARB_HELM_RELEASE"] == "mesaana"
      assert env["ARB_NODE_NAME"] == "mesaana"
      assert env["ARB_PRIMARY_URL"] == "https://arbiter.example.test"
      assert env["ARB_CHART_REF"] =~ "archeto-node"
    end

    test "the controller ConfigMap parses through the controller's own closed schema" do
      docs = render!(@direct ++ ["concurrency.max=3", "placement.nodeSelector.pool=ci"])
      config = find!(docs, "ConfigMap", "wardmast-controller-config")

      assert {:ok, parsed} = ControllerConfig.parse(config["data"]["controller.yaml"])
      assert parsed.max_concurrent == 3
      assert parsed.placement["node_selector"] == %{"pool" => "ci"}
    end

    test "registries[] render as the controller's per-prefix pull-secret list (KH13)" do
      docs =
        render!(
          @direct ++
            [
              "registries[0].prefix=registry.gitlab.com/vstim",
              "registries[0].pullSecret=gitlab-vstim",
              "registries[1].prefix=ghcr.io/ryan/",
              "registries[1].pullSecret=ghcr-arbiter"
            ]
        )

      config = find!(docs, "ConfigMap", "wardmast-controller-config")
      assert {:ok, parsed} = ControllerConfig.parse(config["data"]["controller.yaml"])

      assert parsed.registries == [
               %{"prefix" => "registry.gitlab.com/vstim/", "pull_secret" => "gitlab-vstim"},
               %{"prefix" => "ghcr.io/ryan/", "pull_secret" => "ghcr-arbiter"}
             ]

      assert parsed.image_pull_secrets == []
    end

    test "the join token is only rendered for --set-file, and no other Secret has data" do
      refute Enum.any?(render!(@direct), &(identity(&1) == {"Secret", "wardmast-join"}))

      docs = render!(@direct ++ ["join.token=abc123"])
      assert %{"stringData" => %{"token" => "abc123"}} = find!(docs, "Secret", "wardmast-join")

      for %{"kind" => "Secret", "metadata" => %{"name" => name}} = secret <- docs,
          name != "wardmast-join" do
        refute Map.has_key?(secret, "data") or Map.has_key?(secret, "stringData")
      end
    end

    test "tailscale adds the pinned sidecar and keeps the wide control-plane rule" do
      docs =
        render!([
          "primary.url=https://arbiter.example.test",
          "reach.mode=tailscale"
        ])

      deployment = find!(docs, "Deployment", "wardmast-controller")
      containers = deployment["spec"]["template"]["spec"]["containers"]
      assert Enum.map(containers, & &1["name"]) == ["controller", "tailscale"]
      assert Enum.at(containers, 1)["image"] =~ ~r/@sha256:[0-9a-f]{64}$/

      egress = find!(docs, "NetworkPolicy", "controller-egress")["spec"]["egress"]

      assert Enum.any?(
               egress,
               &(get_in(&1, ["to", Access.at(0), "ipBlock", "cidr"]) == "0.0.0.0/0")
             )
    end

    # bd-pxmyx9: an auth key that carries another tag cannot log in with a fixed tag.
    test "reach.tailscale.tag sets the advertised tag; unset it is tag:arbiter-node" do
      extra_args = fn sets ->
        render!(["primary.url=https://arbiter.example.test", "reach.mode=tailscale"] ++ sets)
        |> find!("Deployment", "wardmast-controller")
        |> get_in(["spec", "template", "spec", "containers"])
        |> Enum.find(&(&1["name"] == "tailscale"))
        |> Map.fetch!("env")
        |> Enum.find(&(&1["name"] == "TS_EXTRA_ARGS"))
        |> Map.fetch!("value")
      end

      assert extra_args.([]) == "--advertise-tags=tag:arbiter-node"
      assert extra_args.(["reach.tailscale.tag=tag:archeto"]) == "--advertise-tags=tag:archeto"
    end

    test "a reach.tailscale.tag that is not tag:<name> is an install error" do
      for bad <- ["archeto", "tag:", "tag:1abc", "tag:a b", "tag:a --ssh", ""] do
        sets = [
          "primary.url=https://arbiter.example.test",
          "reach.mode=tailscale",
          "reach.tailscale.tag=#{bad}"
        ]

        assert {:error, out} = helm_template(sets), "#{inspect(bad)} rendered"
        assert out =~ "tag"
      end
    end

    test "direct and proxy egress never contain a catch-all" do
      for sets <- [
            @direct,
            [
              "primary.url=https://arbiter.example.test",
              "reach.mode=proxy",
              "reach.proxy.url=http://proxy.example.test:3128",
              "reach.proxy.cidrs={10.9.0.5/32}"
            ]
          ] do
        egress = find!(render!(sets), "NetworkPolicy", "controller-egress")["spec"]["egress"]
        refute inspect(egress) =~ "/0\""
      end
    end

    test "the schema turns a typo, a missing primary and a catch-all CIDR into install errors" do
      assert {:error, out} = helm_template(@direct ++ ["concurency.max=3"])
      assert out =~ "concurency"

      assert {:error, _} =
               helm_template(["networkPolicy.controllerEgress.primaryCIDRs={1.2.3.4/32}"])

      assert {:error, _} = helm_template(["primary.url=https://p.example.test"])

      assert {:error, _} =
               helm_template([
                 "primary.url=https://p.example.test",
                 "networkPolicy.controllerEgress.primaryCIDRs={0.0.0.0/0}"
               ])
    end

    # bd-xm2kvv: pod-mode rough edges from the K8S-15 drill.
    test "primary.caBundle mounts a ConfigMap or Secret and points ARB_PRIMARY_CA_FILE at it" do
      pod = fn sets ->
        render!(@direct ++ sets)
        |> find!("Deployment", "wardmast-controller")
        |> get_in(["spec", "template", "spec"])
      end

      # Off by default: no mount, no variable.
      plain = pod.([])
      refute Enum.any?(plain["volumes"], &(&1["name"] == "primary-ca"))

      spec = pod.(["primary.caBundle.configMapName=primary-ca"])
      controller = Enum.find(spec["containers"], &(&1["name"] == "controller"))
      env = Map.new(controller["env"], &{&1["name"], &1["value"]})
      assert env["ARB_PRIMARY_CA_FILE"] == "/etc/arb/ca/ca.crt"

      assert %{"mountPath" => "/etc/arb/ca", "readOnly" => true} =
               Enum.find(controller["volumeMounts"], &(&1["name"] == "primary-ca"))

      assert %{"configMap" => %{"name" => "primary-ca"}} =
               Enum.find(spec["volumes"], &(&1["name"] == "primary-ca"))

      spec = pod.(["primary.caBundle.secretName=primary-ca", "primary.caBundle.key=bundle.pem"])

      assert %{"secret" => %{"secretName" => "primary-ca"}} =
               Enum.find(spec["volumes"], &(&1["name"] == "primary-ca"))

      controller = Enum.find(spec["containers"], &(&1["name"] == "controller"))
      assert Enum.any?(controller["env"], &(&1["value"] == "/etc/arb/ca/bundle.pem"))

      assert {:error, out} =
               helm_template(
                 @direct ++ ["primary.caBundle.secretName=a", "primary.caBundle.configMapName=b"]
               )

      assert out =~ "not both"
    end

    test "primary.caBundle.pem renders a ConfigMap, mounts it, and excludes secretName/configMapName" do
      sets = @direct ++ ["primary.caBundle.pem=-----BEGIN CERTIFICATE-----"]
      docs = render!(sets)

      cm = find!(docs, "ConfigMap", "wardmast-primary-ca")
      assert cm["data"]["ca.crt"] =~ "BEGIN CERTIFICATE"

      spec =
        find!(docs, "Deployment", "wardmast-controller") |> get_in(["spec", "template", "spec"])

      assert %{"configMap" => %{"name" => "wardmast-primary-ca"}} =
               Enum.find(spec["volumes"], &(&1["name"] == "primary-ca"))

      controller = Enum.find(spec["containers"], &(&1["name"] == "controller"))
      assert Enum.any?(controller["env"], &(&1["value"] == "/etc/arb/ca/ca.crt"))

      for other <- ["primary.caBundle.secretName=a", "primary.caBundle.configMapName=b"] do
        assert {:error, out} = helm_template(sets ++ [other])
        assert out =~ "exclusive"
      end
    end

    test "controller egress: API-server ports and the primary port are configurable" do
      egress = fn sets ->
        find!(render!(sets), "NetworkPolicy", "controller-egress")["spec"]["egress"]
      end

      ports = fn rule -> Enum.map(rule["ports"], & &1["port"]) end

      # Defaults: the API server on 6443/443, the primary on the URL's port.
      default = egress.(@direct)
      assert ports.(Enum.at(default, 0)) == [6443, 443]
      assert ports.(Enum.at(default, 2)) == [443]

      tuned =
        egress.(
          @direct ++
            [
              "networkPolicy.apiServerCIDRs={10.43.0.1/32,172.18.0.3/32}",
              "networkPolicy.apiServerPorts={6443}",
              "networkPolicy.controllerEgress.primaryPorts={8443}"
            ]
        )

      api = Enum.at(tuned, 0)
      assert Enum.map(api["to"], & &1["ipBlock"]["cidr"]) == ["10.43.0.1/32", "172.18.0.3/32"]
      assert ports.(api) == [6443]
      assert ports.(Enum.at(tuned, 2)) == [8443]
    end

    test "the optional admission policy and its binding render only when enabled" do
      refute "ValidatingAdmissionPolicy" in kinds(render!(@direct))

      docs =
        render!(
          @direct ++
            ["admissionPolicy.enabled=true", "registries[0].prefix=registry.example.test/arbiter"]
        )

      policy = find!(docs, "ValidatingAdmissionPolicy", "wardmast-worker-pods")
      assert length(policy["spec"]["validations"]) == 7
      assert inspect(policy) =~ "registry.example.test/arbiter/"
      assert "ValidatingAdmissionPolicyBinding" in kinds(docs)
    end
  end

  # ---- helpers ---------------------------------------------------------------------

  defp open_objects(%{"properties" => props} = schema, path) do
    here = if schema["additionalProperties"] == false, do: [], else: [path]
    here ++ Enum.flat_map(props, fn {key, sub} -> open_objects(sub, path <> "." <> key) end)
  end

  defp open_objects(%{"items" => items}, path), do: open_objects(items, path <> "[]")
  defp open_objects(_leaf, _path), do: []

  defp helm_template(sets, opts \\ []) do
    release = Keyword.get(opts, :release, "mesaana")
    args = Enum.flat_map(sets, &["--set", &1])

    case System.cmd(
           @helm,
           ["template", release, @chart, "--namespace", "wardmast-workers"] ++ args,
           stderr_to_stdout: true
         ) do
      {out, 0} -> {:ok, out}
      {out, _} -> {:error, out}
    end
  end

  defp render!(sets, opts \\ []) do
    {:ok, out} = helm_template(sets, opts)
    out |> YamlElixir.read_all_from_string!() |> Enum.reject(&(&1 in [nil, %{}]))
  end

  defp identity(%{"kind" => kind, "metadata" => %{"name" => name}}), do: {kind, name}
  defp kinds(docs), do: Enum.map(docs, & &1["kind"])

  defp find!(docs, kind, name) do
    Enum.find(docs, &(identity(&1) == {kind, name})) ||
      flunk("no #{kind}/#{name} in #{inspect(Enum.map(docs, &identity/1))}")
  end

  defp controller_env(deployment) do
    deployment["spec"]["template"]["spec"]["containers"]
    |> Enum.find(&(&1["name"] == "controller"))
    |> Map.fetch!("env")
    |> Map.new(&{&1["name"], &1["value"]})
  end
end
