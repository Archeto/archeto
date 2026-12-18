defmodule ArchetoCli.Scripts.ReleaseLegacyNamesTest do
  @moduledoc """
  `scripts/release-legacy-names.sh` (bd-6e5shj, ARC-R4): the release workflow builds
  every asset under its canonical `archeto-<tag>-*` name and this script writes the
  legacy-named twins (`arbiter-`, `wardmast-`) the shim window needs, rewriting the
  file name inside each `.sha256` so `sha256sum -c` passes on both spellings.
  """
  use ExUnit.Case, async: true

  @moduletag :linux
  @script Path.expand("../../../../scripts/release-legacy-names.sh", __DIR__)
  @workflow Path.expand("../../../../.github/workflows/release.yml", __DIR__)
  @tag_name "v1.2.3"

  setup do
    dir = Path.join(System.tmp_dir!(), "wm-legacy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp sha(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)

  defp asset!(dir, name, body) do
    File.write!(Path.join(dir, name), body)
    File.write!(Path.join(dir, name <> ".sha256"), "#{sha(body)}  #{name}\n")
  end

  defp run(args, dir), do: System.cmd("bash", [@script | args], cd: dir, stderr_to_stdout: true)

  test "copies an asset and its checksum under the legacy prefix", %{dir: dir} do
    asset!(dir, "archeto-v1.2.3-linux.tar.gz", "tarball-bytes")

    {out, 0} =
      run(["--tag", @tag_name, "--prefix", "arbiter", "archeto-v1.2.3-linux.tar.gz"], dir)

    assert File.read!(Path.join(dir, "arbiter-v1.2.3-linux.tar.gz")) == "tarball-bytes"
    assert out =~ "arbiter-v1.2.3-linux.tar.gz"

    # the checksum names the legacy file, so `sha256sum -c` works on either spelling
    assert File.read!(Path.join(dir, "arbiter-v1.2.3-linux.tar.gz.sha256")) ==
             "#{sha("tarball-bytes")}  arbiter-v1.2.3-linux.tar.gz\n"

    assert {_, 0} = System.cmd("sha256sum", ["-c", "arbiter-v1.2.3-linux.tar.gz.sha256"], cd: dir)
    assert {_, 0} = System.cmd("sha256sum", ["-c", "archeto-v1.2.3-linux.tar.gz.sha256"], cd: dir)
  end

  test "several prefixes and several assets in one call", %{dir: dir} do
    File.write!(Path.join(dir, "archeto-v1.2.3-update.json"), ~s({"v":1}))
    File.write!(Path.join(dir, "archeto-v1.2.3-migrations.txt"), "a\nb\n")

    {_, 0} =
      run(
        [
          "--tag",
          @tag_name,
          "--prefix",
          "arbiter",
          "--prefix",
          "wardmast",
          "archeto-v1.2.3-update.json",
          "archeto-v1.2.3-migrations.txt"
        ],
        dir
      )

    for p <- ["arbiter", "wardmast"], f <- ["update.json", "migrations.txt"] do
      assert File.exists?(Path.join(dir, "#{p}-v1.2.3-#{f}"))
    end

    # an asset with no checksum file is copied without inventing one
    refute File.exists?(Path.join(dir, "arbiter-v1.2.3-update.json.sha256"))
  end

  test "refuses a file that is not named archeto-<tag>-*", %{dir: dir} do
    File.write!(Path.join(dir, "other.tar.gz"), "x")
    {out, status} = run(["--tag", @tag_name, "--prefix", "arbiter", "other.tar.gz"], dir)
    assert status != 0
    assert out =~ "archeto-v1.2.3-"
  end

  test "refuses a missing input", %{dir: dir} do
    {out, status} =
      run(["--tag", @tag_name, "--prefix", "arbiter", "archeto-v1.2.3-linux.tar.gz"], dir)

    assert status != 0
    assert out =~ "not found"
  end

  describe "release.yml dual-publishes both asset-name sets" do
    setup do
      {:ok, yml: File.read!(@workflow)}
    end

    test "canonical archeto- names are built and the legacy twins published", %{yml: yml} do
      for name <- [
            ~s(TARBALL="archeto-${TAG}-linux.tar.gz"),
            ~s(TARBALL="archeto-${TAG}-linux-postgres.tar.gz"),
            ~s(TARBALL="archeto-${TAG}-darwin-arm64.tar.gz"),
            ~s(TARBALL="archeto-${TAG}-darwin-x86_64.tar.gz"),
            ~s(TARBALL="archeto-${TAG}-fips.tar.gz"),
            ~s(MANIFEST="archeto-${TAG}-migrations.txt"),
            ~s(SBOM="archeto-${TAG}-sbom.cdx.json")
          ] do
        assert yml =~ name, "release.yml no longer builds #{name}"
      end

      # every job that builds a tarball also writes the legacy twins
      assert length(Regex.scan(~r{scripts/release-legacy-names\.sh}, yml)) >= 7
      assert yml =~ "--prefix arbiter"
      assert yml =~ "--prefix wardmast"
    end

    test "the legacy asset names are still attached to the release", %{yml: yml} do
      # signed/attested by name
      for name <- [
            "arbiter-${TAG}-linux.tar.gz",
            "arbiter-${TAG}-darwin-*.tar.gz",
            "arbiter-${TAG}-sbom.cdx.json",
            "arbiter-${TAG}-migrations.txt",
            "arbiter-${TAG}-update.json",
            "wardmast-${TAG}-update.json",
            "archeto-${TAG}-update.json"
          ] do
        assert yml =~ name, "release.yml does not publish #{name}"
      end

      # the Linux, Postgres, FIPS and two macOS jobs each attach their legacy twin
      assert length(Regex.scan(~r/\$\{\{ env\.LEGACY_TARBALL \}\}\.sha256/, yml)) >= 5
      assert yml =~ "--prefix wardmast \"\${TARBALL}\""
    end
  end
end
