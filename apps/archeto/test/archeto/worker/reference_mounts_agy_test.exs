defmodule Archeto.Worker.ReferenceMountsAgyTest do
  @moduledoc """
  bd-6hu632: the pinned `agy` CLI, `:strict`, reads a reference mount — and only
  because of the allow rule the adapter writes for it.

  Runs the real binary with the settings Archeto generates, against
  `Archeto.Test.AgyVertexStub` in place of Google: no account and no model call.
  Opt-in, because it needs `agy` on `PATH` at the pinned version (CI's `jail` job
  installs it):

      cd apps/archeto && mix test --include live_agy \\
        test/archeto/worker/reference_mounts_agy_test.exs

  It does not run the bwrap jail a `:strict` worker is spawned in; that the jail
  leaves the mount readable is `reference_mounts_jail_test.exs`.
  """
  use ExUnit.Case, async: false

  alias Archeto.Agents.Gemini.ConfigDir
  alias Archeto.Agents.Gemini.Security
  alias Archeto.Agents.SecurityPolicy
  alias Archeto.Test.AgyVertexStub
  alias Archeto.Test.ScratchCleanup
  alias Archeto.Worker.CliFetcher

  @moduletag :live_agy
  @moduletag :linux
  @moduletag timeout: 180_000

  setup do
    agy = System.find_executable("agy") || flunk("agy is not on PATH")
    {version, 0} = System.cmd(agy, ["--version"])
    assert String.trim(version) == CliFetcher.pin("agy")

    uniq = "#{System.pid()}-#{System.unique_integer([:positive])}"
    # Not under /tmp, which agy treats as its own exception.
    base = Path.join(Archeto.Config.Paths.scratch_root(), "ref-mount-agy-#{uniq}")
    wt = Path.join(base, "wt")
    mount = Path.join(base, "_refs/bd-1/0-specs")
    other = Path.join(base, "_refs/bd-2/0-specs")
    source_home = Path.join(base, "operator-home")
    Enum.each([wt, mount, other, source_home], &File.mkdir_p!/1)
    File.write!(Path.join(mount, "spec.md"), "COMMITTED-REFERENCE-MARKER\n")
    File.write!(Path.join(other, "spec.md"), "OTHER-RUN-MARKER\n")
    on_exit(fn -> ScratchCleanup.rm_rf(base) end)

    base_policy = SecurityPolicy.base()

    policy = %{
      base_policy
      | permissions: %{base_policy.permissions | mode: :strict},
        reference_paths: [mount]
    }

    %{
      agy: agy,
      base: base,
      wt: wt,
      mount: mount,
      other: other,
      source_home: source_home,
      policy: policy
    }
  end

  test "reads the mount", ctx do
    run = run_tool(ctx, ctx.policy, read_file(Path.join(ctx.mount, "spec.md")))

    assert run.tool_output =~ "COMMITTED-REFERENCE-MARKER", run.output
    assert run.denied == [], run.output
  end

  # The control for the test above: without the rule the same read is refused,
  # so it is the rule that makes the mount readable.
  test "cannot read the mount without the adapter's allow rule", ctx do
    policy = %{ctx.policy | reference_paths: []}
    run = run_tool(ctx, policy, read_file(Path.join(ctx.mount, "spec.md")))

    refute run.tool_output =~ "COMMITTED-REFERENCE-MARKER", run.output
    assert Enum.any?(run.denied, &(&1["action"] == "read_file")), run.output
  end

  test "cannot read another run's mount", ctx do
    run = run_tool(ctx, ctx.policy, read_file(Path.join(ctx.other, "spec.md")))

    refute run.tool_output =~ "OTHER-RUN-MARKER", run.output
    assert Enum.any?(run.denied, &(&1["action"] == "read_file")), run.output
  end

  test "cannot write the mount", ctx do
    target = Path.join(ctx.mount, "new.md")
    run = run_tool(ctx, ctx.policy, write_file(target, "changed\n"))

    refute File.exists?(target), run.output
    assert Enum.any?(run.denied, &(&1["action"] == "write_file")), run.output
  end

  # bd-dexrkk: agy starts a detached `--bg-updater` that outlives it and writes
  # under `$HOME`, racing the scratch directory's removal.
  test "starts no background updater that could outlive the run", ctx do
    run = run_tool(ctx, ctx.policy, read_file(Path.join(ctx.mount, "spec.md")))

    assert run.log =~ "Auto-update disabled", run.log
    refute run.log =~ "Spawned background update process", run.log
  end

  # The tool names agy declares to Vertex, which differ from the step names in
  # its `init` event.
  defp read_file(path), do: %{name: "read_file", args: %{Path: path}}

  defp write_file(path, content), do: %{name: "write_file", args: %{Path: path, Content: content}}

  # One headless agy turn in a fresh `$HOME` seeded the way a worker's is.
  defp run_tool(ctx, policy, call) do
    stub = AgyVertexStub.start!(ctx.base, call)
    home = Path.join(ctx.base, "home-#{System.unique_integer([:positive])}")

    :ok =
      ConfigDir.seed(home,
        worktree: ctx.wt,
        security: policy,
        source_home: ctx.source_home,
        boundary: ctx.base
      )

    key = Path.join(ctx.base, "key.json")
    File.write!(key, service_account_key(AgyVertexStub.token_uri(stub)))

    env =
      [
        {"PATH", "/usr/bin:/bin"},
        {"HOME", home},
        {"AGY_ADC_AUTH", "true"},
        {"GOOGLE_APPLICATION_CREDENTIALS", key}
      ] ++ AgyVertexStub.env(stub)

    # `env -i`: the operator's own sign-in and proxy settings stay out.
    argv =
      ["-i"] ++
        Enum.map(env, fn {name, value} -> "#{name}=#{value}" end) ++
        ["timeout", "90", ctx.agy] ++
        Security.permission_argv(policy) ++
        ["-p", "run the probe", "--output-format", "stream-json", "--print-timeout", "60s"]

    {output, _status} = System.cmd("env", argv, cd: ctx.wt, stderr_to_stdout: true)

    requests = AgyVertexStub.requests(stub)
    assert requests != [], output

    %{
      output: output,
      log: cli_log(home),
      denied: denied_actions(output),
      tool_output: tool_output(requests)
    }
  end

  defp cli_log(home) do
    home
    |> Path.join(".gemini/antigravity-cli/log/*.log")
    |> Path.wildcard(match_dot: true)
    |> Enum.map_join(&File.read!/1)
  end

  # What agy handed back to the model for the call: the only thing the model sees.
  defp tool_output(requests) do
    requests
    |> Enum.flat_map(&Map.get(&1, "contents", []))
    |> Enum.flat_map(&Map.get(&1, "parts", []))
    |> Enum.flat_map(fn
      %{"functionResponse" => response} -> [Jason.encode!(response)]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp denied_actions(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, %{"result" => %{"denied_actions" => denied}}} when is_list(denied) -> denied
        {:ok, %{"denied_actions" => denied}} when is_list(denied) -> denied
        _ -> []
      end
    end)
  end

  defp service_account_key(token_uri) do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})

    Jason.encode!(%{
      type: "service_account",
      project_id: "stub-project",
      private_key_id: "stub",
      private_key:
        :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, private_key)]),
      client_email: "stub@stub-project.iam.gserviceaccount.com",
      client_id: "1",
      token_uri: token_uri
    })
  end
end
