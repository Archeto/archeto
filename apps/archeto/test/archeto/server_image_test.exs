defmodule Archeto.ServerImageTest do
  @moduledoc """
  The published server image (bd-a8ha4n, K8S-5): `rel/container/Containerfile.server`
  built from the release tarball, its pinned `claude` fetch, the smoke script and
  the `publish-server-image` job in `.github/workflows/release.yml`.

  No container engine runs here; these pin the shape that CI then proves by
  building and booting the image (`scripts/server-image-smoke.sh`).
  """
  use ExUnit.Case, async: true

  alias Archeto.Config.Paths

  @root Path.expand("../../../..", __DIR__)
  @containerfile Path.join(@root, "rel/container/Containerfile.server")
  @fetch Path.join(@root, "rel/container/fetch-claude.sh")
  @smoke Path.join(@root, "scripts/server-image-smoke.sh")
  @workflow Path.join(@root, ".github/workflows/release.yml")
  @doc_path Path.join(@root, "docs/server-image.md")

  defp containerfile, do: File.read!(@containerfile)

  # Instructions only (comments dropped), continuation lines joined.
  defp instructions do
    containerfile()
    |> String.replace(~r/\\\n/, " ")
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) == "" or String.starts_with?(String.trim(&1), "#")))
  end

  defp env_defaults do
    for line <- instructions(),
        String.starts_with?(line, "ENV "),
        pair <- String.split(String.replace_prefix(line, "ENV ", ""), ~r/\s+/, trim: true),
        [k, v] = String.split(pair, "=", parts: 2),
        into: %{},
        do: {k, v}
  end

  describe "Containerfile.server" do
    test "runs as a non-root user" do
      user = Enum.find(instructions(), &String.starts_with?(&1, "USER "))
      assert user, "no USER instruction"
      refute user =~ ~r/^USER\s+(root|0)(:|\s|$)/
    end

    test "tini is PID 1 and starts the release in the foreground" do
      assert Enum.any?(
               instructions(),
               &String.match?(&1, ~r{^ENTRYPOINT \["/usr/bin/tini", "--"\]$})
             )

      assert Enum.any?(instructions(), &(&1 =~ ~r{^CMD \["/opt/archeto/bin/archeto", "start"\]}))
    end

    test "installs git, ssh, tmux (LoginRunner) and tini" do
      apt = Enum.filter(instructions(), &(&1 =~ "apt-get install"))
      assert apt != []

      for pkg <- ~w(git openssh-client tmux tini ca-certificates) do
        assert Enum.any?(apt, &(&1 =~ ~r/\s#{pkg}(\s|$)/)), "#{pkg} not installed"
      end
    end

    test "bakes in only claude: no codex, no agy" do
      text = containerfile()
      refute text =~ ~r/COPY[^\n]*\b(codex|agy)\b/
      refute text =~ ~r/npm install[^\n]*codex/
      refute text =~ "antigravity"
      # ...and the build asserts that, plus that claude runs.
      assert text =~ "claude --version"
      assert text =~ ~r/command -v (codex|agy)|for cli in codex agy/
    end

    test "pins the claude version as a plain x.y.z build arg and fetches it verified" do
      assert containerfile() =~ ~r/^ARG CLAUDE_VERSION=\d+\.\d+\.\d+$/m
      assert containerfile() =~ "fetch-claude.sh"
      assert File.read!(@fetch) =~ "integrity"
      assert File.read!(@fetch) =~ "sha512"
    end

    test "unpacks the release tarball the controller image uses (top-level archeto/)" do
      assert Enum.any?(instructions(), &(&1 == "ADD release.tar.gz /opt/"))
    end

    test "the role is primary and the data home is a configurable mount path" do
      env = env_defaults()
      assert env["WARDMAST_ROLE"] == "primary"
      assert env["WARDMAST_DATA_HOME"] == "/data"
      assert Enum.any?(instructions(), &(&1 == "VOLUME /data" or &1 == "VOLUME [\"/data\"]"))
      assert env["WARDMAST_BIND_ADDRESS"] == "0.0.0.0"
      assert env["RELEASE_DISTRIBUTION"] == "none"
    end

    test "every path the systemd install pins is an env var Archeto.Config.Paths reads" do
      env = env_defaults()
      paths_src = File.read!(Path.join(@root, "apps/archeto/lib/archeto/config/paths.ex"))

      # HOME, output log root, cache root (repos + worktrees), primary checkout
      for name <-
            ~w(HOME WARDMAST_OUTPUT_LOG_ROOT WARDMAST_CACHE_ROOT WARDMAST_PRIMARY_CHECKOUT) do
        assert Map.has_key?(env, name), "#{name} has no default in the image"
      end

      for name <-
            ~w(WARDMAST_OUTPUT_LOG_ROOT WARDMAST_CACHE_ROOT WARDMAST_PRIMARY_CHECKOUT WARDMAST_WORKTREE_ROOT) do
        assert paths_src =~ ~s("#{name}"), "Paths no longer reads #{name}"
      end

      # An explicit worktree root would override the cache root (docs/kubernetes-probes-and-drain.md).
      refute Map.has_key?(env, "WARDMAST_WORKTREE_ROOT")

      # Every default lives under the data mount, except the read-only code root.
      for name <- ~w(HOME WARDMAST_OUTPUT_LOG_ROOT WARDMAST_CACHE_ROOT) do
        assert String.starts_with?(env[name], "/data"), "#{name} is not under /data"
      end

      assert env["WARDMAST_PRIMARY_CHECKOUT"] == "/opt/archeto"
    end

    test "the env defaults resolve through Archeto.Config.Paths" do
      env = env_defaults()

      System.put_env("WARDMAST_OUTPUT_LOG_ROOT", env["WARDMAST_OUTPUT_LOG_ROOT"])
      on_exit(fn -> System.delete_env("WARDMAST_OUTPUT_LOG_ROOT") end)
      assert Paths.output_log_root() == env["WARDMAST_OUTPUT_LOG_ROOT"]
    end

    test "shell scripts parse" do
      for script <- [@fetch, @smoke] do
        assert {_, 0} = System.cmd("sh", ["-n", script], stderr_to_stdout: true)
      end
    end
  end

  describe "release.yml publish-server-image" do
    setup do
      {:ok, wf} = YamlElixir.read_from_string(File.read!(@workflow))
      %{job: wf["jobs"]["publish-server-image"], wf: wf}
    end

    defp steps_text(job),
      do:
        Enum.map_join(job["steps"], "\n", &"#{&1["name"]}\n#{&1["run"]}\n#{inspect(&1["with"])}")

    test "exists, needs the build, can push packages and sign", %{job: job} do
      assert job["needs"] == "build"
      assert job["permissions"]["packages"] == "write"
      assert job["permissions"]["id-token"] == "write"
    end

    test "builds from the container-inputs tarball and publishes archeto-server:<tag>", %{
      job: job
    } do
      text = steps_text(job)
      assert text =~ "container-inputs"
      assert text =~ "ghcr.io/${OWNER}/archeto-server"
      assert text =~ "rel/container/Containerfile.server"
      assert text =~ "linux/amd64"
    end

    test "smokes the image before it pushes, and publishes with an SBOM", %{job: job} do
      names = Enum.map(job["steps"], &(&1["name"] || ""))
      smoke = Enum.find_index(names, &(&1 =~ ~r/smoke/i))
      push = Enum.find_index(names, &(&1 =~ ~r/push/i))
      assert smoke && push && smoke < push

      assert steps_text(job) =~ "scripts/server-image-smoke.sh"
      push_step = Enum.at(job["steps"], push)
      assert push_step["with"]["sbom"] == true
      assert push_step["with"]["push"] == true
    end

    test "signs the pushed digest with cosign like the other images", %{job: job} do
      assert steps_text(job) =~ "cosign sign --yes"
      assert steps_text(job) =~ "@${{ steps.push.outputs.digest }}"
    end

    test "the controller and worker-base publishing is untouched", %{wf: wf} do
      text = steps_text(wf["jobs"]["publish-oci"])
      assert text =~ "wardmast-controller"
      refute text =~ "archeto-server"
    end
  end

  describe "docs" do
    test "docs/server-image.md documents the contract" do
      doc = File.read!(@doc_path)

      for needle <-
            ~w(WARDMAST_ROLE WARDMAST_DATA_HOME WARDMAST_CACHE_ROOT WARDMAST_OUTPUT_LOG_ROOT
               WARDMAST_PRIMARY_CHECKOUT WARDMAST_BIND_ADDRESS SECRET_KEY_BASE CLAUDE_VERSION
               archeto-server /readyz) do
        assert doc =~ needle, "docs/server-image.md does not mention #{needle}"
      end
    end
  end
end
