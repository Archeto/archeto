defmodule Archeto.ReleaseWorkflowMacosTest do
  @moduledoc """
  Structure of the `build-macos` job in `.github/workflows/release.yml`
  (bd-6uq02m): it publishes `arbiter-<tag>-darwin-arm64.tar.gz` + `.sha256`
  from a macOS runner, and the Linux `build` job is left alone.
  """
  use ExUnit.Case, async: true

  @path Path.expand("../../../../.github/workflows/release.yml", __DIR__)

  setup_all do
    raw = File.read!(@path)
    {:ok, wf} = YamlElixir.read_from_string(raw)
    %{raw: raw, jobs: wf["jobs"]}
  end

  defp run_text(job), do: Enum.map_join(job["steps"], "\n", &"#{&1["name"]}\n#{&1["run"]}")

  test "build-macos runs on an Apple Silicon runner after the Linux build", %{jobs: jobs} do
    job = jobs["build-macos"]
    assert job["runs-on"] == "macos-15"
    assert job["needs"] == "build"
    assert job["permissions"] == %{"contents" => "write"}
  end

  test "build-macos builds OTP with the shared script and caches it", %{jobs: jobs} do
    job = jobs["build-macos"]
    text = run_text(job)
    assert text =~ "scripts/build-release-otp.sh"

    cache = Enum.find(job["steps"], &(to_string(&1["uses"]) =~ "actions/cache"))
    assert cache["with"]["key"] =~ "hashFiles('scripts/build-release-otp.sh')"
    assert cache["with"]["key"] =~ "arm64"
    # Distinct from the Linux key so a cached ELF OTP is never restored here.
    refute cache["with"]["key"] ==
             jobs["build"]["steps"]
             |> Enum.find(&(&1["id"] == "otp-cache"))
             |> get_in(["with", "key"])
  end

  test "build-macos packages a hygienic darwin-arm64 tarball with a checksum", %{jobs: jobs} do
    text = run_text(jobs["build-macos"])

    assert text =~ ~s(archeto-${TAG}-darwin-arm64.tar.gz)
    assert text =~ "COPYFILE_DISABLE=1"
    assert text =~ "shasum -a 256"
    refute text =~ "sha256sum"
    # No systemd unit in a macOS tarball.
    assert text =~ "arbiter-node.service"
    assert text =~ "check-release-macho-libs.sh"
  end

  test "build-macos ad-hoc signs and verifies before packaging, with no glibc guard", %{
    jobs: jobs
  } do
    steps = jobs["build-macos"]["steps"]
    names = Enum.map(steps, & &1["name"])
    sign = Enum.find_index(steps, &((&1["run"] || "") =~ "codesign --force -s -"))
    package = Enum.find_index(names, &(&1 == "Package and checksum release"))

    assert sign != nil and sign < package
    assert Enum.at(steps, sign)["run"] =~ "codesign --verify"
    refute run_text(jobs["build-macos"]) =~ "check-release-glibc.sh"
  end

  test "build-macos publishes tarball and checksum to the release", %{jobs: jobs} do
    publish =
      Enum.find(jobs["build-macos"]["steps"], &(to_string(&1["uses"]) =~ "action-gh-release"))

    assert publish["with"]["files"] =~ "${{ env.TARBALL }}.sha256"
    assert publish["with"]["tag_name"] == "${{ needs.build.outputs.tag }}"
  end

  test "build-macos pins a deployment target and forces the Rust NIF build", %{jobs: jobs} do
    env = jobs["build-macos"]["env"]
    assert env["MACOSX_DEPLOYMENT_TARGET"] =~ ~r/^\d+\.\d+$/
    assert env["RUSTLER_PRECOMPILED_FORCE_BUILD_ALL"] == "1"
    assert env["MIX_ENV"] == "prod"
  end

  # bd-91in9l (#2001): GitHub cancels a macos-15 job it cannot find a runner for
  # ("The job was not acquired by Runner of type hosted"), which repeatedly hit a
  # second arm64 job building the .dmg. The release takes one arm64 runner only.
  test "the release asks for exactly one arm64 macOS runner", %{jobs: jobs} do
    assert for({id, %{"runs-on" => "macos-15"}} <- jobs, do: id) == ["build-macos"]
  end

  test "build-macos builds the .dmg after publishing the tarball", %{jobs: jobs} do
    steps = jobs["build-macos"]["steps"]
    index = fn name -> Enum.find_index(steps, &(&1["name"] == name)) end

    tarball = index.("Publish to GitHub Release")
    package = Enum.find_index(steps, &((&1["run"] || "") =~ "desktop/scripts/package-macos.sh"))
    dmg = index.("Publish the .dmg to GitHub Release")

    # Tarball first: a broken desktop build must not hold it back.
    assert tarball && package && dmg
    assert tarball < package and package < dmg
    assert Enum.at(steps, dmg)["with"]["files"] =~ "*.dmg.sha256"
  end

  test "the .dmg smoke test hides the build toolchain from the app", %{jobs: jobs} do
    smoke =
      Enum.find(
        jobs["build-macos"]["steps"],
        &((&1["run"] || "") =~ "desktop/scripts/smoke.sh")
      )

    # The job that built the release has Erlang and Elixir on PATH; a user's Mac
    # does not, and the app must not borrow them.
    assert smoke["run"] =~ ~s(grep -v -x -e "${HOME}/otp/bin" -e "${HOME}/elixir/bin")
    # Nor the job's build-time environment.
    assert smoke["run"] =~ "unset MIX_ENV ELIXIR_ERL_OPTIONS ARB_BUILD_RELEASE_REPO\n"
  end

  test "the Homebrew render needs both .dmg builds to have succeeded", %{jobs: jobs} do
    job = jobs["homebrew"]
    assert job["needs"] == ["build", "build-macos", "desktop-macos-intel"]
    assert job["if"] =~ "needs.build-macos.result == 'success'"
    assert job["if"] =~ "needs.desktop-macos-intel.result == 'success'"
  end

  test "build-macos-intel publishes a darwin-x86_64 tarball from an Intel runner", %{jobs: jobs} do
    job = jobs["build-macos-intel"]
    assert job["runs-on"] == "macos-15-intel"
    assert job["needs"] == "build"
    assert job["permissions"] == %{"contents" => "write"}
    assert job["env"]["MACOSX_DEPLOYMENT_TARGET"] =~ ~r/^\d+\.\d+$/
    assert job["env"]["RUSTLER_PRECOMPILED_FORCE_BUILD_ALL"] == "1"

    text = run_text(job)
    assert text =~ ~s(archeto-${TAG}-darwin-x86_64.tar.gz)
    assert text =~ "check-release-macho-libs.sh"
    refute text =~ "darwin-arm64"

    cache = Enum.find(job["steps"], &(to_string(&1["uses"]) =~ "actions/cache"))
    assert cache["with"]["key"] =~ "x86_64"

    publish = Enum.find(job["steps"], &(to_string(&1["uses"]) =~ "action-gh-release"))
    assert publish["with"]["files"] =~ "${{ env.TARBALL }}.sha256"
    # Nothing waits on the Intel job.
    assert jobs["publish-oci"]["needs"] == "build"
  end

  test "the Linux build job is unchanged", %{jobs: jobs} do
    build = jobs["build"]
    assert build["runs-on"] == "ubuntu-latest"
    assert build["container"] == %{"image" => "redhat/ubi8"}
    text = run_text(build)
    assert text =~ "archeto-${TAG}-linux.tar.gz"
    refute text =~ "darwin"
    assert jobs["publish-oci"]["needs"] == "build"
  end
end
