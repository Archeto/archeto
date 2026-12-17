defmodule Wardmast.ReleaseWorkflowPostgresTest do
  @moduledoc """
  Structure of the `build-postgres` job in `.github/workflows/release.yml`
  (bd-13gmxy): a second release flavour built with `WARDMAST_DB_ADAPTER=postgres`
  for the server image and chart, published as
  `arbiter-<tag>-linux-postgres.tar.gz`, while the SQLite `build` job (and the
  asset names it publishes) stays as it was.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @path Path.join(@root, ".github/workflows/release.yml")
  @doc_path Path.join(@root, "docs/release-process.md")

  setup_all do
    raw = File.read!(@path)
    {:ok, wf} = YamlElixir.read_from_string(raw)
    %{jobs: wf["jobs"]}
  end

  defp run_text(job), do: Enum.map_join(job["steps"], "\n", &"#{&1["name"]}\n#{&1["run"]}")

  test "build-postgres builds the Postgres flavour in the ubi8 container after build", %{
    jobs: jobs
  } do
    job = jobs["build-postgres"]
    assert job["container"] == %{"image" => "redhat/ubi8"}
    assert job["needs"] == "build"
    assert job["permissions"] == %{"contents" => "write"}
    assert job["env"]["WARDMAST_DB_ADAPTER"] == "postgres"
    assert job["services"]["postgres"]["image"] =~ "postgres:17"
    assert run_text(job) =~ "_build_postgres/prod/rel/wardmast"
  end

  test "build-postgres names its tarball distinctly and smoke-tests migrate + readyz", %{
    jobs: jobs
  } do
    job = jobs["build-postgres"]
    text = run_text(job)

    assert text =~ "arbiter-${TAG}-linux-postgres.tar.gz"
    assert text =~ "Wardmast.Release.migrate"
    assert text =~ "/readyz"
    assert text =~ "DATABASE_URL"
  end

  test "the SQLite build job is untouched: no flavour env, original asset name", %{jobs: jobs} do
    build = jobs["build"]
    refute Map.has_key?(build["env"], "WARDMAST_DB_ADAPTER")
    assert run_text(build) =~ "arbiter-${TAG}-linux.tar.gz"
    refute run_text(build) =~ "postgres"
  end

  test "the capture check uses the stripped RELEASE_VERSION from GITHUB_ENV, not the v-prefixed tag",
       %{jobs: jobs} do
    # mix.exs strips the leading "v" from RELEASE_VERSION, so the release lives in
    # lib/wardmast-0.6.65. A step-level `env: RELEASE_VERSION: <tag>` would hand the check
    # script "v0.6.65" and it would look in the wrong directory (v0.6.65 release failure).
    step =
      Enum.find(
        jobs["build-postgres"]["steps"],
        &String.contains?(&1["run"] || "", "check-release-capture.sh")
      )

    assert step
    refute Map.has_key?(step["env"] || %{}, "RELEASE_VERSION")
  end

  test "docs/release-process.md says which artifacts use which flavour" do
    doc = File.read!(@doc_path)
    assert doc =~ "arbiter-<tag>-linux-postgres.tar.gz"
    assert doc =~ "SQLite"
  end
end
