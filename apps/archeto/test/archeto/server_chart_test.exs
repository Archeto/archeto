defmodule Archeto.ServerChartTest do
  @moduledoc """
  K8S-6 (bd-2n3eur): the `charts/archeto` Helm chart that runs the Archeto server
  (`ghcr.io/archeto/archeto-server`, `docs/server-image.md`) on Kubernetes.

  The static tests read the chart's files and need nothing installed. The `:helm`
  tests render it with the `helm` binary for each value set in `charts/archeto/ci/`
  and are skipped where `helm` is absent; CI's `helm-chart` job runs
  `scripts/helm-chart-check.sh`, which lints and kubeconform-validates the same
  renders, so the gate does not depend on the test shards having helm.
  """
  use ExUnit.Case, async: true

  @chart Path.expand("../../../../charts/archeto", __DIR__)
  @helm System.find_executable("helm")

  # Values the render needs and the chart has no default for: a server with no
  # database or bucket named is an install error (`required`), not a silent default.
  @postgres_uri Path.join(@chart, "ci/postgres-uri-values.yaml")
  @postgres_parts Path.join(@chart, "ci/postgres-parts-values.yaml")
  @sqlite Path.join(@chart, "ci/sqlite-values.yaml")
  @tailscale Path.join(@chart, "ci/tailscale-values.yaml")
  @ingress Path.join(@chart, "ci/ingress-values.yaml")

  describe "chart files" do
    test "Chart.yaml names the chart `archeto` and pins a minimum Kubernetes version" do
      chart = YamlElixir.read_from_file!(Path.join(@chart, "Chart.yaml"))
      assert chart["name"] == "archeto"
      assert chart["apiVersion"] == "v2"
      assert chart["kubeVersion"] =~ ">="
    end

    test "the chart ships values, a closed schema and a README" do
      for f <- ~w(values.yaml values.schema.json README.md templates/deployment.yaml) do
        assert File.regular?(Path.join(@chart, f)), "charts/archeto/#{f} is missing"
      end
    end

    test "values.schema.json rejects unknown keys at every object level" do
      schema = @chart |> Path.join("values.schema.json") |> File.read!() |> Jason.decode!()
      assert open_objects(schema, "$") == []
    end

    test "the defaults name the Archeto image and chart, and carry no secret value" do
      values = YamlElixir.read_from_file!(Path.join(@chart, "values.yaml"))
      assert values["image"]["repository"] == "ghcr.io/archeto/archeto-server"
      assert values["chartRef"] == "oci://ghcr.io/archeto/charts/archeto"

      # Every credential is a reference (a Secret name + key, or a *_REF pointer),
      # never a value; so no leaf under these keys may hold anything but a name.
      assert values["database"]["postgres"]["password"] == nil
      refute Map.has_key?(values["database"]["postgres"], "password")
      assert values["database"]["type"] == "postgres"
      assert values["secrets"]["secretKeyBase"]["existingSecret"] == ""
      assert values["secrets"]["cloakKey"]["existingSecret"] == ""
      assert values["tailscale"]["enabled"] == false
      assert values["ingress"]["enabled"] == false
      assert values["objectStore"]["credentials"]["existingSecret"] == ""
    end

    test "no pre-rename product name in the chart outside the WARDMAST_ env prefix" do
      # The server still reads its operator config from WARDMAST_* variables
      # (docs/server-image.md); that prefix is the one legacy spelling here.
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
          |> Enum.map(fn {line, n} -> {String.replace(line, "WARDMAST_", ""), line, n} end)
          |> Enum.filter(fn {stripped, _, _} -> stripped =~ ~r/wardmast|arbiter/i end)
          |> Enum.map(fn {_, line, n} -> "#{Path.relative_to(file, @chart)}:#{n}: #{line}" end)
        end)

      assert leftovers == []
    end

    test "the release workflow publishes the chart to the charts registry next to archeto-node" do
      wf = Path.expand("../../../../.github/workflows/release.yml", __DIR__) |> File.read!()

      server_job =
        wf
        |> String.split("  publish-server-image:")
        |> Enum.at(1)
        |> String.split("\n  publish-oci-fips:")
        |> hd()

      assert server_job =~
               ~s(helm package charts/archeto --version "${VERSION}" --app-version "${VERSION}")

      assert server_job =~ ~s(helm push "dist/archeto-${VERSION}.tgz" "${CHARTS}")
      assert server_job =~ "release-ghcr-names.sh"

      # A `uses:` without @ref is invalid workflow syntax and fails the whole tag-push run.
      assert server_job =~ "uses: azure/setup-helm@"

      # The same scripts/release-ghcr-names.sh names archeto-node; CHARTS is oci://ghcr.io/<owner>/charts.
      {out, 0} =
        System.cmd("bash", [
          Path.expand("../../../../scripts/release-ghcr-names.sh", __DIR__),
          "Archeto"
        ])

      assert out =~ "CHARTS=oci://ghcr.io/archeto/charts\n"
      assert out =~ "SERVER_CHART_REPO=ghcr.io/archeto/charts/archeto\n"
    end

    test "CI lints and kubeconform-validates this chart in the helm-chart job" do
      ci = Path.expand("../../../../.github/workflows/ci.yml", __DIR__) |> File.read!()
      script = Path.expand("../../../../scripts/helm-chart-check.sh", __DIR__) |> File.read!()
      assert ci =~ "scripts/helm-chart-check.sh"
      assert script =~ "charts/archeto"
      assert script =~ "kubeconform"
    end

    test "the termination grace period cites where the drain timeout is defined" do
      values = File.read!(Path.join(@chart, "values.yaml"))
      assert values =~ "apps/archeto/lib/archeto/shutdown.ex"
      assert values =~ "terminationGracePeriodSeconds"
    end
  end

  describe "helm template" do
    @describetag skip: is_nil(@helm) && "helm is not installed"

    test "postgres by URI: the pod is the pod-mode profile, one replica, probes and drain" do
      docs = render!([@postgres_uri])
      deploy = find!(docs, "Deployment", "archeto")
      spec = deploy["spec"]
      pod = spec["template"]["spec"]
      env = server_env(deploy)

      assert spec["replicas"] == 1
      assert env["WARDMAST_POD_MODE"]["value"] == "1"
      assert env["WARDMAST_ROLE"]["value"] == "primary"

      # K8S-14: install id from config, so a replacement pod keeps it.
      assert env["WARDMAST_INSTALL_ID"]["value"] =~ ~r/^[a-z0-9]{16,64}$/
      refute Map.has_key?(env, "WARDMAST_INSTALL_ID_FILE")

      # K8S-14: no self-deploy / self-update: nothing in the chart turns them back on.
      refute Map.has_key?(env, "WARDMAST_LOCAL_MAX_WORKERS")

      # K8S-7: the facts Archeto.HelmUpgrade prints the exact `helm upgrade` from.
      assert env["ARCHETO_HELM_RELEASE"]["value"] == "archeto"
      assert env["ARCHETO_HELM_NAMESPACE"]["value"] == "archeto"
      assert env["ARCHETO_CHART_REF"]["value"] == "oci://ghcr.io/archeto/charts/archeto"
      assert env["ARCHETO_IMAGE"]["value"] =~ "ghcr.io/archeto/archeto-server"

      assert server(deploy)["livenessProbe"]["httpGet"]["path"] == "/healthz"
      assert server(deploy)["readinessProbe"]["httpGet"]["path"] == "/readyz"
      assert server(deploy)["startupProbe"]["httpGet"]["path"] == "/healthz"

      # shutdown.ex: 5 s drain delay, 25 s grace; the pod gets 30 s.
      assert pod["terminationGracePeriodSeconds"] == 30

      assert pod["priorityClassName"] == "archeto-server"
      assert pod["securityContext"]["runAsNonRoot"] == true
      assert server(deploy)["securityContext"]["readOnlyRootFilesystem"] == true
    end

    test "default strategy is RollingUpdate on postgres (the lease fences a second writer)" do
      deploy = find!(render!([@postgres_uri]), "Deployment", "archeto")
      assert deploy["spec"]["strategy"]["type"] == "RollingUpdate"

      assert deploy["spec"]["strategy"]["rollingUpdate"] == %{
               "maxSurge" => 1,
               "maxUnavailable" => 1
             }
    end

    test "postgres by URI: the URI comes from a Secret and nothing else sets the database" do
      env =
        @postgres_uri
        |> List.wrap()
        |> render!()
        |> find!("Deployment", "archeto")
        |> server_env()

      assert env["DATABASE_URL"]["valueFrom"]["secretKeyRef"] == %{
               "name" => "archeto-db",
               "key" => "uri"
             }

      for k <- ~w(WARDMAST_DB_HOST WARDMAST_DB_PASSWORD DATABASE_PATH), do: refute(env[k])
    end

    test "postgres by parts: host, port, user, name, sslmode are plain; the password is a Secret ref" do
      env = render!([@postgres_parts]) |> find!("Deployment", "archeto") |> server_env()

      assert env["WARDMAST_DB_HOST"]["value"] == "pg.db.svc"
      assert env["WARDMAST_DB_PORT"]["value"] == "5432"
      assert env["WARDMAST_DB_USER"]["value"] == "archeto"
      assert env["WARDMAST_DB_NAME"]["value"] == "archeto"
      assert env["WARDMAST_DB_SSLMODE"]["value"] == "require"

      assert env["WARDMAST_DB_PASSWORD"]["valueFrom"]["secretKeyRef"] == %{
               "name" => "archeto-db",
               "key" => "password"
             }

      refute env["DATABASE_URL"]
    end

    test "a database password given by *_REF is an env pointer, not a value" do
      docs =
        render!([@postgres_parts], [
          "database.postgres.passwordSecret.existingSecret=",
          "database.postgres.passwordSecret.ref=aws-sm:prod/archeto#db_password"
        ])

      env = docs |> find!("Deployment", "archeto") |> server_env()
      assert env["WARDMAST_DB_PASSWORD_REF"]["value"] == "aws-sm:prod/archeto#db_password"
      refute env["WARDMAST_DB_PASSWORD"]
    end

    test "URI and parts together are refused (Archeto.DbConfig allows one source family)" do
      assert {:error, out} = helm_template([@postgres_uri], ["database.postgres.host=pg"])
      assert out =~ "exactly one"
    end

    test "postgres with no URI and no host is refused" do
      assert {:error, out} =
               helm_template([@postgres_uri], ["database.postgres.uri.existingSecret="])

      assert out =~ "database.postgres"
    end

    test "sqlite: DATABASE_PATH on a PersistentVolumeClaim, strategy Recreate, no URL or parts" do
      docs = render!([@sqlite])
      deploy = find!(docs, "Deployment", "archeto")
      env = server_env(deploy)

      assert deploy["spec"]["strategy"] == %{"type" => "Recreate"}
      assert env["DATABASE_PATH"]["value"] == "/data/archeto.db"
      for k <- ~w(DATABASE_URL WARDMAST_DB_HOST), do: refute(env[k])

      pvc = find!(docs, "PersistentVolumeClaim", "archeto-data")
      assert pvc["spec"]["accessModes"] == ["ReadWriteOnce"]

      data = Enum.find(deploy["spec"]["template"]["spec"]["volumes"], &(&1["name"] == "data"))
      assert data["persistentVolumeClaim"]["claimName"] == "archeto-data"
    end

    test "default render: no PersistentVolumeClaim; /data and the caches are emptyDir or ephemeral" do
      for values <- [[@postgres_uri], [@postgres_parts], [@tailscale], [@ingress]] do
        docs = render!(values)
        refute "PersistentVolumeClaim" in kinds(docs)

        deploy = find!(docs, "Deployment", "archeto")
        volumes = Map.new(deploy["spec"]["template"]["spec"]["volumes"], &{&1["name"], &1})

        assert Map.has_key?(volumes["data"], "emptyDir")

        assert Map.has_key?(volumes["cache"], "emptyDir") or
                 Map.has_key?(volumes["cache"], "ephemeral")

        assert Map.has_key?(volumes["tmp"], "emptyDir")
        refute Enum.any?(volumes, fn {_, v} -> Map.has_key?(v, "hostPath") end)
      end
    end

    test "the cache can be a generic ephemeral volume (still no PVC object)" do
      docs = render!([@postgres_uri], ["storage.cache.type=ephemeral", "storage.cache.size=50Gi"])
      refute "PersistentVolumeClaim" in kinds(docs)
      deploy = find!(docs, "Deployment", "archeto")
      cache = Enum.find(deploy["spec"]["template"]["spec"]["volumes"], &(&1["name"] == "cache"))

      assert cache["ephemeral"]["volumeClaimTemplate"]["spec"]["resources"]["requests"]["storage"] ==
               "50Gi"
    end

    test "object store: endpoint, bucket, region and a credentials Secret (bd-1ox9yn)" do
      env = render!([@postgres_uri]) |> find!("Deployment", "archeto") |> server_env()

      assert env["WARDMAST_OBJECT_STORE"]["value"] == "s3"
      assert env["WARDMAST_OBJECT_STORE_ENDPOINT"]["value"] == "https://s3.example.test"
      assert env["WARDMAST_OBJECT_STORE_BUCKET"]["value"] == "archeto-data"
      assert env["WARDMAST_OBJECT_STORE_REGION"]["value"] == "auto"

      assert env["WARDMAST_OBJECT_STORE_ACCESS_KEY_ID"]["valueFrom"]["secretKeyRef"] == %{
               "name" => "archeto-objects",
               "key" => "access-key-id"
             }

      assert env["WARDMAST_OBJECT_STORE_SECRET_ACCESS_KEY"]["valueFrom"]["secretKeyRef"]["name"] ==
               "archeto-objects"
    end

    test "a local object store on an emptyDir is refused: it would lose data with the pod" do
      assert {:error, out} = helm_template([@postgres_uri], ["objectStore.type=local"])
      assert out =~ "persistence"
    end

    test "SECRET_KEY_BASE and the cloak key come from Secrets, or *_REF pointers" do
      env = render!([@postgres_uri]) |> find!("Deployment", "archeto") |> server_env()

      assert env["SECRET_KEY_BASE"]["valueFrom"]["secretKeyRef"] == %{
               "name" => "archeto-secrets",
               "key" => "secret-key-base"
             }

      assert env["WARDMAST_CLOAK_KEY"]["valueFrom"]["secretKeyRef"] == %{
               "name" => "archeto-secrets",
               "key" => "cloak-key"
             }

      docs =
        render!([@postgres_uri], [
          "secrets.secretKeyBase.existingSecret=",
          "secrets.secretKeyBase.ref=file:/var/run/secrets/archeto/skb",
          "secrets.cloakKey.existingSecret=",
          "secrets.cloakKey.ref=aws-sm:prod/archeto#cloak_key"
        ])

      env = docs |> find!("Deployment", "archeto") |> server_env()
      assert env["SECRET_KEY_BASE_REF"]["value"] == "file:/var/run/secrets/archeto/skb"
      assert env["WARDMAST_CLOAK_KEY_REF"]["value"] == "aws-sm:prod/archeto#cloak_key"
      refute env["SECRET_KEY_BASE"]
      refute env["WARDMAST_CLOAK_KEY"]
    end

    test "a missing SECRET_KEY_BASE or cloak key reference is refused" do
      assert {:error, out} = helm_template([@postgres_uri], ["secrets.cloakKey.existingSecret="])
      assert out =~ "cloakKey"

      assert {:error, out} =
               helm_template([@postgres_uri], ["secrets.secretKeyBase.existingSecret="])

      assert out =~ "secretKeyBase"
    end

    test "no Secret object in any render holds a value; only the tailscale state Secret exists, empty" do
      for values <- [[@postgres_uri], [@postgres_parts], [@sqlite], [@tailscale], [@ingress]] do
        docs = render!(values)

        for doc <- Enum.filter(docs, &(&1["kind"] == "Secret")) do
          assert doc["metadata"]["name"] == "archeto-tailscale-state"
          assert doc["data"] in [nil, %{}]
          assert doc["stringData"] in [nil, %{}]
        end
      end
    end

    test "no secret-looking literal appears in a rendered env value" do
      for values <- [[@postgres_uri], [@postgres_parts], [@sqlite], [@tailscale]] do
        for doc <- render!(values),
            doc["kind"] == "Deployment",
            c <- all_containers(doc),
            e <- c["env"] || [] do
          # TS_KUBE_SECRET names a Secret; it is not a value.
          if e["name"] != "TS_KUBE_SECRET" and
               Regex.match?(~r/(PASSWORD|SECRET|KEY|TOKEN|AUTHKEY|DATABASE_URL)$/, e["name"]) do
            assert Map.has_key?(e, "valueFrom"), "#{e["name"]} is a literal in the render"
          end
        end
      end
    end

    test "PriorityClass outranks archeto-node workers, the node controller and CI" do
      docs = render!([@postgres_uri])
      pc = find!(docs, "PriorityClass", "archeto-server")
      assert pc["value"] > 1000
      assert pc["value"] < 1_000_000_000
      assert pc["globalDefault"] == false
      assert pc["preemptionPolicy"] == "PreemptLowerPriority"
    end

    test "priorityClass.create=false references an existing class and renders none" do
      docs =
        render!([@postgres_uri], [
          "priorityClass.create=false",
          "priorityClass.name=shared-server"
        ])

      refute "PriorityClass" in kinds(docs)
      deploy = find!(docs, "Deployment", "archeto")
      assert deploy["spec"]["template"]["spec"]["priorityClassName"] == "shared-server"
    end

    test "a class that does not exceed CI, the node controller or the workers is refused" do
      assert {:error, out} = helm_template([@postgres_uri], ["priorityClass.value=500"])
      assert out =~ "must exceed"

      assert {:error, out} =
               helm_template([@postgres_uri], [
                 "priorityClass.value=5000",
                 "priorityClass.ci=6000"
               ])

      assert out =~ "must exceed"
    end

    test "tailscale off: no sidecar, no Role, no state Secret, no service-account token" do
      docs = render!([@postgres_uri])
      deploy = find!(docs, "Deployment", "archeto")
      pod = deploy["spec"]["template"]["spec"]

      assert Enum.map(pod["containers"], & &1["name"]) == ["server"]
      refute Enum.any?(kinds(docs), &(&1 in ["Role", "RoleBinding", "Secret"]))
      assert pod["automountServiceAccountToken"] == false
    end

    test "tailscale on: userspace sidecar, auth key and state from Secrets, hostname, serve to :4848" do
      docs = render!([@tailscale])
      deploy = find!(docs, "Deployment", "archeto")
      pod = deploy["spec"]["template"]["spec"]
      assert Enum.map(pod["containers"], & &1["name"]) == ["server", "tailscale"]

      ts = Enum.find(pod["containers"], &(&1["name"] == "tailscale"))
      env = Map.new(ts["env"], &{&1["name"], &1})

      assert env["TS_AUTHKEY"]["valueFrom"]["secretKeyRef"] == %{
               "name" => "archeto-tailscale-auth",
               "key" => "authkey"
             }

      assert env["TS_KUBE_SECRET"]["value"] == "archeto-tailscale-state"
      assert env["TS_HOSTNAME"]["value"] == "archeto"
      assert env["TS_USERSPACE"]["value"] == "true"
      assert env["TS_SERVE_CONFIG"]["value"] =~ "serve.json"
      refute Map.has_key?(ts["securityContext"]["capabilities"] || %{}, "add")

      state = find!(docs, "Secret", "archeto-tailscale-state")
      assert state["data"] in [nil, %{}]

      role = find!(docs, "Role", "archeto-tailscale")

      assert [%{"resourceNames" => ["archeto-tailscale-state"], "resources" => ["secrets"]} | _] =
               role["rules"]

      refute Enum.any?(
               role["rules"],
               &("create" in &1["verbs"] and not Map.has_key?(&1, "resourceNames"))
             )

      assert find!(docs, "RoleBinding", "archeto-tailscale")
      assert pod["automountServiceAccountToken"] == true

      cm = find!(docs, "ConfigMap", "archeto-tailscale-serve")
      assert cm["data"]["serve.json"] =~ "http://127.0.0.1:4848"

      assert server_env(deploy)["WARDMAST_DASHBOARD_TAILSCALE_LOGINS"]["value"] ==
               "ops@example.test"
    end

    test "ingress: renders an Ingress to the Service when enabled, none otherwise" do
      docs = render!([@ingress])
      ing = find!(docs, "Ingress", "archeto")
      assert ing["spec"]["ingressClassName"] == "nginx"
      [rule] = ing["spec"]["rules"]
      assert rule["host"] == "archeto.example.test"
      backend = hd(rule["http"]["paths"])["backend"]["service"]
      assert backend == %{"name" => "archeto", "port" => %{"number" => 4848}}

      assert ing["spec"]["tls"] == [
               %{"hosts" => ["archeto.example.test"], "secretName" => "archeto-tls"}
             ]

      refute "Ingress" in kinds(render!([@postgres_uri]))
    end

    test "Service selects the server pod and exposes its port" do
      docs = render!([@postgres_uri])
      svc = find!(docs, "Service", "archeto")
      deploy = find!(docs, "Deployment", "archeto")

      assert svc["spec"]["selector"] == deploy["spec"]["selector"]["matchLabels"]
      assert [%{"port" => 4848, "targetPort" => "http"}] = svc["spec"]["ports"]
    end

    test "scheduling: prefer (never require) the node the pod already runs on" do
      deploy =
        render!([@postgres_uri], ["scheduling.preferNode=node-a"])
        |> find!("Deployment", "archeto")

      affinity = deploy["spec"]["template"]["spec"]["affinity"]["nodeAffinity"]

      refute Map.has_key?(affinity, "requiredDuringSchedulingIgnoredDuringExecution")

      assert [%{"weight" => 100, "preference" => %{"matchExpressions" => [expr]}}] =
               affinity["preferredDuringSchedulingIgnoredDuringExecution"]

      assert expr == %{
               "key" => "kubernetes.io/hostname",
               "operator" => "In",
               "values" => ["node-a"]
             }
    end

    test "unknown values are refused by the schema" do
      assert {:error, out} = helm_template([@postgres_uri], ["replicas=2"])
      assert out =~ "replicas"
      assert {:error, _} = helm_template([@postgres_uri], ["database.type=mysql"])
    end

    test "NOTES name the node chart and the https primary URL it needs" do
      # `helm template` does not print NOTES and `helm install --dry-run` needs a cluster.
      notes = File.read!(Path.join(@chart, "templates/NOTES.txt"))
      assert notes =~ "archeto-node"
      assert notes =~ "primary.url"
      assert notes =~ "https"
    end

    test "an install id from a Secret is mounted as a file, and both sources are refused" do
      docs = render!([@postgres_uri], ["installId.value=", "installId.existingSecret=archeto-id"])
      deploy = find!(docs, "Deployment", "archeto")
      env = server_env(deploy)
      assert env["WARDMAST_INSTALL_ID_FILE"]["value"] == "/etc/archeto/install/install-id"
      refute env["WARDMAST_INSTALL_ID"]

      assert Enum.any?(
               server(deploy)["volumeMounts"],
               &(&1["mountPath"] == "/etc/archeto/install")
             )

      assert {:error, _} = helm_template([@postgres_uri], ["installId.existingSecret=archeto-id"])
      assert {:error, out} = helm_template([@postgres_uri], ["installId.value="])
      assert out =~ "installId"
    end
  end

  # -- helpers -----------------------------------------------------------------

  defp open_objects(%{"properties" => props} = schema, path) do
    here = if schema["additionalProperties"] == false, do: [], else: [path]
    here ++ Enum.flat_map(props, fn {key, sub} -> open_objects(sub, path <> "." <> key) end)
  end

  defp open_objects(%{"items" => items}, path), do: open_objects(items, path <> "[]")
  defp open_objects(_leaf, _path), do: []

  # `files` are -f values files, `sets` are --set arguments.
  defp helm_template(files, sets, extra \\ []) do
    args = Enum.flat_map(files, &["-f", &1]) ++ Enum.flat_map(sets, &["--set", &1]) ++ extra

    case System.cmd(@helm, ["template", "archeto", @chart, "--namespace", "archeto"] ++ args,
           stderr_to_stdout: true
         ) do
      {out, 0} -> {:ok, out}
      {out, _} -> {:error, out}
    end
  end

  defp render!(files, sets \\ []) do
    {:ok, out} = helm_template(files, sets)
    out |> YamlElixir.read_all_from_string!() |> Enum.reject(&(&1 in [nil, %{}]))
  end

  defp kinds(docs), do: Enum.map(docs, & &1["kind"])

  defp find!(docs, kind, name) do
    Enum.find(docs, &(&1["kind"] == kind and &1["metadata"]["name"] == name)) ||
      flunk(
        "no #{kind}/#{name} in #{inspect(Enum.map(docs, &{&1["kind"], &1["metadata"]["name"]}))}"
      )
  end

  defp all_containers(deploy), do: deploy["spec"]["template"]["spec"]["containers"]
  defp server(deploy), do: Enum.find(all_containers(deploy), &(&1["name"] == "server"))
  defp server_env(deploy), do: Map.new(server(deploy)["env"], &{&1["name"], &1})
end

defmodule Archeto.ChartServiceLinksTest do
  @moduledoc "bd-ft7fsb: no chart pod gets Kubernetes service-link env vars (ARCHETO_PORT=tcp://...)."
  use ExUnit.Case, async: true

  @charts Path.expand("../../../../charts", __DIR__)

  for f <- ["archeto/templates/deployment.yaml", "archeto-node/templates/node/deployment.yaml"] do
    test "#{f} sets enableServiceLinks: false on the pod spec" do
      src = File.read!(Path.join(@charts, unquote(f)))
      assert src =~ ~r/^\s+enableServiceLinks: false$/m
    end
  end
end
