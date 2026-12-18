defmodule Mix.Tasks.Archeto.ContainerfileTest do
  use ExUnit.Case, async: true

  alias Archeto.Worker.Image
  alias Archeto.Worker.Image.Publisher.Pipeline
  alias Mix.Tasks.Archeto.Containerfile

  @digest "sha256:" <> String.duplicate("a", 64)
  defp resolver, do: fn _ref -> {:ok, @digest} end

  setup do
    dir = Path.join(System.tmp_dir!(), "containerfile-task-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  describe "render/3" do
    test "controller is the Containerfile the primary publishes, unpinned by default" do
      assert {:ok, text, %{hash: nil}} = Containerfile.render("controller", [], resolver())
      assert text == Pipeline.controller_containerfile()
    end

    test "controller --pin digest-pins its FROM through Image.pin/2" do
      assert {:ok, text, _} = Containerfile.render("controller", [pin: true], resolver())
      assert {:ok, pinned, _pins} = Image.pin(Pipeline.controller_containerfile(), resolver())
      assert text == pinned
      assert text =~ "debian:trixie-slim@#{@digest}"
    end

    test "worker-base is Image.base_containerfile/1 and its hash is the primary's base tag hash" do
      assert {:ok, text, %{hash: hash}} =
               Containerfile.render("worker-base", [pin: true, arb_otp: "29"], resolver())

      assert {:ok, base} = Image.base_layer(resolver(), "29")
      assert text == base.containerfile
      assert hash == base.hash
      assert text =~ "erlang:29-slim@#{@digest}"
    end

    test "an unpinned worker-base has no hash (the hash covers the pinned text)" do
      assert {:ok, _text, %{hash: nil}} =
               Containerfile.render("worker-base", [arb_otp: "29"], resolver())
    end

    test "an unresolvable FROM is an error naming the ref" do
      resolver = fn _ -> {:error, "no network"} end

      assert {:error, {:unpinned_base, "docker.io/library/debian:trixie-slim", _}} =
               Containerfile.render("controller", [pin: true], resolver)
    end

    test "an unknown kind is refused" do
      assert {:error, {:unknown_kind, "nope"}} = Containerfile.render("nope", [], resolver())
    end
  end

  describe "run/1" do
    test "writes the Containerfile and the hash to the named files", %{dir: dir} do
      out = Path.join(dir, "Containerfile.worker-base")
      hash_out = Path.join(dir, "hash")

      Containerfile.write!(
        "worker-base",
        [out: out, hash_out: hash_out, pin: true, arb_otp: "29"],
        resolver()
      )

      {:ok, base} = Image.base_layer(resolver(), "29")
      assert File.read!(out) == base.containerfile
      assert File.read!(hash_out) == base.hash <> "\n"
    end

    test "--hash-out is refused for the controller", %{dir: dir} do
      assert_raise Mix.Error, ~r/hash/, fn ->
        Containerfile.write!("controller", [hash_out: Path.join(dir, "h"), pin: true], resolver())
      end
    end
  end

  describe "release workflow" do
    @workflow File.read!("../../.github/workflows/release.yml")

    test "renders both Containerfiles with this task, digest-pinned" do
      assert @workflow =~ "mix archeto.containerfile controller --pin"
      assert @workflow =~ "mix archeto.containerfile worker-base --pin"
      assert @workflow =~ "--hash-out"
    end

    test "publishes controller, worker base and chart to GHCR" do
      assert @workflow =~ "publish-oci:"
      assert @workflow =~ "packages: write"
      # The image/chart names (archeto-controller, archeto-worker-base, archeto-node and the
      # legacy wardmast-* twins) come from scripts/release-ghcr-names.sh (guarded by
      # release_ghcr_names_test.exs); the workflow consumes them as env vars.
      assert @workflow =~ "scripts/release-ghcr-names.sh"
      assert @workflow =~ "\${CONTROLLER}"
      assert @workflow =~ "\${WORKER_BASE}"
      assert @workflow =~ "\${CHART_REPO}"
      assert @workflow =~ "helm push"
    end

    test "cosign is only ever run behind the SIGN flag" do
      {:ok, workflow} = YamlElixir.read_from_string(@workflow)

      signing =
        for {_job, %{"steps" => steps}} <- workflow["jobs"],
            step <- steps,
            String.contains?("#{step["run"]} #{step["uses"]}", ["cosign sign", "cosign-installer"]),
            do: step

      # Two cosign steps (installer + sign) in each of publish-oci, publish-server-image,
      # publish-oci-fips and sign-and-attest (BND-9, sign-blob), plus the two legacy-name
      # publish steps (ARC-R4: publish-oci, publish-oci-fips) that sign inside their own
      # `if [ "${SIGN}" = "true" ]` shell guard (they must skip when no legacy token is set).
      assert length(signing) == 10

      assert Enum.all?(signing, fn step ->
               step["if"] == "env.SIGN == 'true'" or
                 (step["if"] == nil and
                    String.contains?(step["run"] || "", ~s(if [ "${SIGN}" = "true" ]; then)) and
                    step["name"] =~ "legacy")
             end)
    end

    test "only sign-and-attest and the image jobs hold id-token or attestations" do
      {:ok, workflow} = YamlElixir.read_from_string(@workflow)
      # "pages" calls the reusable pages.yml, whose deploy-pages step needs id-token: write
      # (OIDC to Pages) and pages: write; it signs and attests nothing.
      allowed = [
        "sign-and-attest",
        "publish-oci",
        "publish-server-image",
        "publish-oci-fips",
        "pages"
      ]

      holders =
        for {job, spec} <- workflow["jobs"],
            perms = spec["permissions"],
            is_map(perms),
            Map.has_key?(perms, "id-token") or Map.has_key?(perms, "attestations"),
            do: job

      assert "sign-and-attest" in holders
      assert holders -- allowed == []

      builds = ["build", "build-macos", "build-macos-intel"]

      for job <- builds do
        assert workflow["jobs"][job]["permissions"] == %{"contents" => "write"}
      end

      sign = workflow["jobs"]["sign-and-attest"]
      assert sign["permissions"]["attestations"] == "write"
      assert Enum.all?(builds, &(&1 in sign["needs"]))
    end

    test "sign-and-attest never downloads or signs its own .sigstore.json bundles" do
      {:ok, workflow} = YamlElixir.read_from_string(@workflow)
      steps = workflow["jobs"]["sign-and-attest"]["steps"]

      download = Enum.find(steps, &(&1["name"] == "Download the release assets"))["run"]
      patterns = Regex.scan(~r/--pattern "([^"]+)"/, download) |> Enum.map(&List.last/1)

      refute Enum.any?(patterns, &String.ends_with?(&1, "*"))

      sign = Enum.find(steps, &String.starts_with?(&1["name"] || "", "Sign the release assets"))
      assert sign["run"] =~ "*.sigstore.json) continue"
    end
  end
end
