defmodule ArchetoCli.MigrateToKubernetesRunbookTest do
  @moduledoc """
  K8S-17 (bd-9e1kvh): `docs/runbooks/migrate-to-kubernetes.md` is the procedure Ryan
  follows to move the server onto the cluster, so a command or a chart key that has
  drifted from the code is a failed cutover. This is the catalog/doc drift style:

    * every `archeto <verb> <subcommand>` the runbook runs resolves in `ArchetoCli.Verbs`,
      the subcommand appears in that verb's help, and each `--flag` is documented by some verb;
    * every `--set key=` and the values-file block names a key that exists in the chart
      the command installs (`charts/archeto`, `charts/archeto-node`);
    * every `Archeto.Module.function` the runbook `eval`s exists;
    * every `ARCHETO_*` / `WARDMAST_*` variable it names is read by the code or the chart;
    * the structure the ticket asks for: ten sections, and a command, an Expect and a
      Check in every step, the decided Q7/Q8/Q9 options, and the links to R6 and the
      worker runbook.

  It does not run anything: the runbook has to be rehearsed on a cluster (its last section).
  """
  use ExUnit.Case, async: true

  alias ArchetoCli.Verbs

  @root Path.expand("../../../..", __DIR__)
  @doc_path Path.join(@root, "docs/runbooks/migrate-to-kubernetes.md")

  setup_all do
    doc = File.read!(@doc_path)
    {:ok, doc: doc, blocks: fenced(doc, "sh"), steps: steps(doc)}
  end

  describe "structure" do
    test "has the ten sections, in order", %{doc: doc} do
      numbers = for [_, n] <- Regex.scan(~r/^## (\d+)\. /m, doc), do: String.to_integer(n)
      assert numbers == Enum.to_list(1..10)
    end

    test "every step has a command, an Expect and a Check", %{steps: steps} do
      assert length(steps) >= 30

      for {title, body} <- steps do
        assert body =~ ~r/^```/m, "#{title}: no command block"
        assert body =~ "**Expect:**", "#{title}: no Expect"
        assert body =~ "**Check:**", "#{title}: no Check"
      end
    end

    test "every section is made of steps", %{doc: doc, steps: steps} do
      for n <- 1..10 do
        assert Enum.any?(steps, fn {title, _} -> String.starts_with?(title, "Step #{n}.") end),
               "section #{n} has no step"

        assert doc =~ ~r/^## #{n}\. /m
      end
    end

    test "records the decided options: bundled Postgres, the existing Garage, two weeks", %{
      doc: doc
    } do
      assert doc =~ "Bundled Postgres"
      assert doc =~ "archeto-postgres"
      assert doc =~ "garage-0/1/2"
      assert doc =~ "no second object store"
      assert doc =~ "archeto-server-key"
      assert doc =~ "14 days"
      assert doc =~ "laptop-removal-date"
      refute doc =~ ~r/minio/i
    end

    test "links R6 and the worker runbook instead of repeating them", %{doc: doc} do
      assert doc =~ "(../migrate-to-archeto-cluster.md)"
      assert doc =~ "(../remote-workers-k8s-runbook.md)"
      assert doc =~ "(../sqlite-to-postgres-import.md)"
      refute doc =~ "helm template mesaana", "R6's dry run is linked, not copied"
    end

    test "every relative link resolves", %{doc: doc} do
      for [_, target] <- Regex.scan(~r/\]\((\.\.?\/[^)#]+)(?:#[^)]*)?\)/, doc) do
        path = Path.expand(target, Path.dirname(@doc_path))
        assert File.exists?(path), "#{target} does not exist"
      end
    end

    test "the rollback names the exact commands and the reconciliation", %{doc: doc} do
      [_, rollback] = Regex.run(~r/^## 9\. Rollback(.*?)^## 10\./ms, doc)
      assert rollback =~ ~s(systemctl --user start "$UNIT")
      assert rollback =~ "sha256sum -c"
      assert rollback =~ "changed-on-cluster"
      assert rollback =~ "archeto ticket close"
      assert rollback =~ "primary.url"
    end
  end

  describe "commands" do
    test "every archeto verb and subcommand exists in the registry and its help", %{
      blocks: blocks
    } do
      commands = archeto_commands(blocks)
      assert length(commands) >= 25

      for %{verb: verb, rest: rest} <- commands do
        assert {:ok, entry} = Verbs.fetch(verb), "`archeto #{verb}` is not a registered verb"
        help = moduledoc(entry.handler)

        for sub <- subcommands(verb, rest) do
          assert help =~ ~r/\b#{Regex.escape(sub)}\b/,
                 "`archeto #{verb} #{sub}` is not in #{inspect(entry.handler)}'s help"
        end
      end
    end

    test "every flag the runbook passes is documented by some verb", %{blocks: blocks} do
      known_help = all_help()
      globals = for {flag, _} <- Verbs.global_flags(), do: flag

      for %{verb: verb, rest: rest} <- archeto_commands(blocks),
          [_, flag] <- Regex.scan(~r/(?:^|\s)(--?[a-z][a-z-]*)/, rest),
          flag not in globals do
        assert known_help =~ flag, "`archeto #{verb} ... #{flag}`: no verb documents #{flag}"
      end
    end

    test "the import, scheduler and doctor verbs the cutover depends on are registered" do
      for verb <- ~w(server scheduler settings config node worker ticket attention dashboard mcp),
          do: assert({:ok, _} = Verbs.fetch(verb))

      assert moduledoc(ArchetoCli.Cmd.Server) =~ "db import-sqlite"
      assert moduledoc(ArchetoCli.Cmd.ServerDb) =~ "--dry-run"
      assert moduledoc(ArchetoCli.Cmd.Scheduler) =~ "wait"
    end

    test "every Archeto module function the runbook evals exists", %{doc: doc} do
      refs =
        ~r/\bArcheto(?:\.[A-Z][A-Za-z0-9]*)+\.[a-z_]+[!?]?/
        |> Regex.scan(doc)
        |> Enum.map(&hd/1)
        |> Enum.uniq()

      assert Enum.any?(refs, &String.ends_with?(&1, "migrate_run_logs"))
      assert Enum.any?(refs, &String.ends_with?(&1, "DbImport.eval_from_env"))

      for ref <- refs do
        parts = String.split(ref, ".")
        {fun, mod_parts} = List.pop_at(parts, -1)
        mod = Module.concat(mod_parts)

        assert Code.ensure_loaded?(mod), "#{inspect(mod)} (#{ref}) does not exist"

        assert fun |> String.to_atom() |> then(&Keyword.has_key?(mod.__info__(:functions), &1)),
               "#{ref}: no such function"
      end
    end

    test "every ARCHETO_/WARDMAST_ variable the runbook names is read by the code or the chart",
         %{
           doc: doc
         } do
      sources = source_text()

      vars =
        ~r/\b(?:ARCHETO|WARDMAST)_[A-Z0-9_]*[A-Z0-9]\b/
        |> Regex.scan(doc)
        |> Enum.map(&hd/1)
        |> Enum.uniq()

      assert "ARCHETO_CLOAK_KEY" in vars

      for var <- vars do
        [_prefix | suffix] = String.split(var, "_", parts: 2)
        suffix = hd(suffix)

        assert Enum.any?(["ARCHETO_", "WARDMAST_"], &String.contains?(sources, &1 <> suffix)),
               "#{var} is named by the runbook but not read anywhere"
      end
    end
  end

  describe "chart values" do
    test "every --set key names a key of the chart the command installs", %{blocks: blocks} do
      sets =
        for block <- blocks,
            line <- String.split(block, "\n"),
            [_, chart] <- [
              Regex.run(~r{oci://ghcr\.io/archeto/charts/(archeto-node|archeto)\b}, line)
            ],
            [_, key] <- Regex.scan(~r/--set(?:-string)?\s+([A-Za-z0-9_.]+)=/, line),
            do: {chart, key}

      assert {"archeto-node", "primary.url"} in sets

      for {chart, key} <- sets do
        values = chart_values(chart)

        assert has_path?(values, String.split(key, ".")),
               "#{chart}: --set #{key} is not a chart value"
      end
    end

    test "the values file in the runbook uses only keys of charts/archeto", %{doc: doc} do
      [_, yaml] =
        Regex.run(~r/<!-- chart: archeto -->\n```yaml\n(.*?)\n```/s, doc)

      given = YamlElixir.read_from_string!(yaml)
      values = chart_values("archeto")
      paths = leaf_paths(given, [])

      assert ["objectStore", "bucket"] in paths
      assert ["installId", "value"] in paths

      for path <- paths do
        assert has_path?(values, path),
               "values file key #{Enum.join(path, ".")} is not in charts/archeto"
      end

      # The decided options: Postgres by a Secret URI, the existing Garage by an S3 endpoint, no
      # bundled object store and no secret value in the file.
      assert given["database"]["type"] == "postgres"
      assert given["database"]["postgres"]["uri"]["existingSecret"] == "archeto-db"
      assert given["objectStore"]["type"] == "s3"
      assert given["objectStore"]["bucket"] == "archeto-server"
      assert given["objectStore"]["pathStyle"] == true
      assert given["objectStore"]["credentials"]["existingSecret"] == "archeto-objects"
      refute yaml =~ ~r/password|secret-key-base:|cloak-key:/i
    end

    test "the Secret names and keys the runbook creates are the ones the values file references",
         %{
           doc: doc
         } do
      values = chart_values("archeto")

      # secret key names the chart reads by default
      assert values["secrets"]["secretKeyBase"]["key"] == "secret-key-base"
      assert values["secrets"]["cloakKey"]["key"] == "cloak-key"
      assert values["database"]["postgres"]["uri"]["key"] == "uri"
      assert values["objectStore"]["credentials"]["accessKeyIdKey"] == "access-key-id"
      assert values["objectStore"]["credentials"]["secretAccessKeyKey"] == "secret-access-key"
      assert values["tailscale"]["authKey"]["key"] == "authkey"

      for fragment <- [
            "secret-key-base=",
            "cloak-key=",
            "--from-file=uri=",
            "--from-literal=access-key-id=",
            "--from-literal=secret-access-key=",
            "--from-file=authkey="
          ] do
        assert doc =~ fragment, "the runbook never creates a Secret key `#{fragment}`"
      end
    end
  end

  # ---- helpers ------------------------------------------------------------

  defp fenced(doc, lang) do
    ~r/^```#{lang}\n(.*?)^```$/ms |> Regex.scan(doc) |> Enum.map(&List.last/1)
  end

  # [{"Step 1.1 - title", body}] up to the next heading.
  defp steps(doc) do
    ~r/^### (Step \d+\.\d+ [^\n]*)\n(.*?)(?=^##+ |\z)/ms
    |> Regex.scan(doc)
    |> Enum.map(fn [_, title, body] -> {title, body} end)
  end

  # `archeto <verb> <rest-of-the-command>` where a command starts a line, follows `;`, `&&`,
  # `|`, `$(`, `do`, `then` or `--` (kubectl exec); heredoc bodies are not scanned.
  defp archeto_commands(blocks) do
    for block <- blocks,
        text = strip_heredocs(block),
        [_, verb, rest] <-
          Regex.scan(
            ~r/(?:^|;|&&|\|\||\||\$\(|--|\bdo\b|\bthen\b)[ \t]*archeto[ \t]+([a-z][a-z-]*)([^\n;&|)]*)/m,
            text
          ) do
      %{verb: verb, rest: rest}
    end
  end

  defp strip_heredocs(block), do: Regex.replace(~r/<<'?EOF'?\n.*?\nEOF\n?/s, block, "")

  # The words after the verb that must be in its help: the next word (`scheduler wait`,
  # `server doctor`) and, for `server db`, the verb after it (`import-sqlite`).
  defp subcommands(verb, rest) do
    words = Regex.scan(~r/^\s+([a-z][a-z-]*)(?=\s|$)/, rest) |> Enum.map(&List.last/1)

    case {verb, words} do
      {"server", ["db"]} ->
        ["db"]

      {_, [sub | _]}
      when verb in ~w(server scheduler settings config node worker dashboard mcp ticket) ->
        [sub]

      _ ->
        []
    end
  end

  defp moduledoc(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, %{"en" => doc}, _, _} -> doc
      _ -> ""
    end
  end

  defp all_help do
    {:ok, modules} = :application.get_key(:archeto_cli, :modules)

    modules
    |> Enum.filter(&String.starts_with?(inspect(&1), "ArchetoCli.Cmd"))
    |> Enum.map_join("\n", &moduledoc/1)
  end

  defp chart_values(chart) do
    YamlElixir.read_from_file!(Path.join([@root, "charts", chart, "values.yaml"]))
  end

  defp has_path?(_values, []), do: true

  defp has_path?(values, [key | rest]) when is_map(values) do
    case Map.fetch(values, key) do
      {:ok, child} -> has_path?(child, rest)
      :error -> false
    end
  end

  defp has_path?(_, _), do: false

  defp leaf_paths(map, prefix) when is_map(map) and map_size(map) > 0 do
    Enum.flat_map(map, fn {k, v} -> leaf_paths(v, prefix ++ [k]) end)
  end

  defp leaf_paths(_leaf, prefix), do: [prefix]

  defp source_text do
    [
      Path.wildcard(Path.join(@root, "apps/*/lib/**/*.ex")),
      Path.wildcard(Path.join(@root, "config/**/*.exs")),
      Path.wildcard(Path.join(@root, "charts/archeto/templates/*")),
      Path.wildcard(Path.join(@root, "rel/**/*"))
    ]
    |> Enum.concat()
    |> Enum.filter(&File.regular?/1)
    |> Enum.map_join("\n", &File.read!/1)
  end
end
