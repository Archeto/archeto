defmodule Archeto.Worker.ProfileTest do
  use ExUnit.Case, async: true

  alias Archeto.Worker.Profile

  @moduletag :tmp_dir

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  # A repo whose `main` commits `files`; returns the `RepoSource.t()` shape.
  defp repo(tmp_dir, files) do
    path = Path.join(tmp_dir, "repo")
    File.mkdir_p!(path)
    git!(path, ["init", "-q", "-b", "main"])

    for {name, body} <- files do
      file = Path.join(path, name)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, body)
    end

    git!(path, ["add", "-A"])
    git!(path, ["commit", "-q", "--allow-empty", "-m", "init"])
    %{repo: "app", path: path, default_branch: "main"}
  end

  defp workspace(profile),
    do: %{config: %{"worker" => %{"repos" => %{"app" => %{"profile" => profile}}}}}

  describe "registry" do
    test "has exactly the elixir and generic profiles" do
      assert Profile.names() == ["elixir", "generic"]
      assert {:ok, Profile.Elixir} = Profile.fetch("elixir")
      assert {:ok, Profile.Generic} = Profile.fetch("generic")
      assert Profile.fetch("cobol") == :error
    end

    test "every registered profile implements the behaviour" do
      for name <- Profile.names() do
        {:ok, module} = Profile.fetch(name)
        assert Profile in Keyword.get(module.module_info(:attributes), :behaviour, [])
        assert module.name() == name
      end
    end

    test "elixir carries the constants the worker modules use" do
      assert Profile.Elixir.markers() == ["mix.exs"]
      assert Profile.Elixir.pin_files() == [".tool-versions"]
      assert Profile.Elixir.lockfiles() == ["mix.lock"]
      assert Profile.Elixir.artifact_dirs() == ["deps", "_build"]
      assert Profile.Elixir.default_toolchain() == %{erlang: "29.1.1", elixir: "1.20.4"}
      assert Profile.Elixir.deps_seed_script() =~ "mix deps.get\n"
    end

    test "generic is a no-op" do
      assert Profile.Generic.markers() == []
      assert Profile.Generic.pin_files() == []
      assert Profile.Generic.lockfiles() == []
      assert Profile.Generic.artifact_dirs() == []
      assert Profile.Generic.default_toolchain() == %{}
      assert Profile.Generic.deps_seed_script() == nil
    end
  end

  describe "the Elixir constants are the ones the worker modules run with" do
    test "image default toolchain and deps seed script" do
      assert Archeto.Worker.Image.default_toolchain() == Profile.Elixir.default_toolchain()
      assert Archeto.Worker.DepsCache.seed_script() == Profile.Elixir.deps_seed_script()
    end
  end

  describe "detect/2" do
    test "picks elixir for a repo with a root mix.exs", %{tmp_dir: tmp} do
      source = repo(tmp, %{"mix.exs" => "# mix"})

      assert {:ok, %Profile{name: "elixir", module: Profile.Elixir, source: :detected}} =
               Profile.detect(source.path, "main")
    end

    test "picks generic for any other repo", %{tmp_dir: tmp} do
      # a nested mix.exs does not make the repo a Mix project
      source = repo(tmp, %{"go.mod" => "module x", "vendor/mix.exs" => "# mix"})

      assert {:ok, %Profile{name: "generic", module: Profile.Generic, source: :detected}} =
               Profile.detect(source.path, "main")
    end

    test "reads the default branch's tree, not the working tree", %{tmp_dir: tmp} do
      source = repo(tmp, %{"README.md" => "hi"})
      File.write!(Path.join(source.path, "mix.exs"), "# uncommitted")

      assert {:ok, %Profile{name: "generic"}} = Profile.detect(source.path, "main")

      git!(source.path, ["checkout", "-q", "-b", "feature"])
      git!(source.path, ["add", "-A"])
      git!(source.path, ["commit", "-q", "-m", "mix on a branch"])

      assert {:ok, %Profile{name: "generic"}} = Profile.detect(source.path, "main")
    end

    test "errors when the default branch does not exist", %{tmp_dir: tmp} do
      source = repo(tmp, %{"mix.exs" => "# mix"})
      assert {:error, _} = Profile.detect(source.path, "nope")
    end
  end

  describe "resolve/2" do
    test "detects when nothing is configured", %{tmp_dir: tmp} do
      source = repo(tmp, %{"mix.exs" => "# mix"})

      for ws <- [nil, %{config: %{}}, %{config: %{"worker" => %{"repos" => %{"other" => %{}}}}}] do
        assert {:ok, %Profile{name: "elixir", source: :detected}} = Profile.resolve(ws, source)
      end
    end

    test "a configured name wins over detection", %{tmp_dir: tmp} do
      source = repo(tmp, %{"mix.exs" => "# mix"})

      assert {:ok, %Profile{name: "generic", source: :configured, artifact_dirs: []}} =
               Profile.resolve(workspace("generic"), source)
    end

    test "a custom object overrides the keys it names and inherits the rest", %{tmp_dir: tmp} do
      source = repo(tmp, %{"go.mod" => "module x"})
      custom = %{"extends" => "elixir", "artifact_dirs" => ["deps", "_build", "priv/plts"]}

      assert {:ok, spec} = Profile.resolve(workspace(custom), source)
      assert spec.name == "elixir"
      assert spec.module == Profile.Elixir
      assert spec.custom?
      assert spec.artifact_dirs == ["deps", "_build", "priv/plts"]
      assert spec.lockfiles == ["mix.lock"]
      assert spec.deps_seed_script == Profile.Elixir.deps_seed_script()
    end

    test "a custom object can fill in a generic base", %{tmp_dir: tmp} do
      source = repo(tmp, %{"go.mod" => "module x"})

      custom = %{
        "extends" => "generic",
        "pin_files" => [".go-version"],
        "lockfiles" => ["go.sum"],
        "deps_seed_script" => "go mod download"
      }

      assert {:ok, spec} = Profile.resolve(workspace(custom), source)
      assert spec.pin_files == [".go-version"]
      assert spec.lockfiles == ["go.sum"]
      assert spec.deps_seed_script == "go mod download"
      assert spec.artifact_dirs == []
    end

    test "a configured profile needs no readable checkout" do
      source = %{repo: "app", path: "/nonexistent", default_branch: "main"}
      assert {:ok, %Profile{name: "elixir"}} = Profile.resolve(workspace("elixir"), source)
    end

    test "an unusable hand-edited value is an error, not a silent detection", %{tmp_dir: tmp} do
      source = repo(tmp, %{"mix.exs" => "# mix"})

      for bad <- ["cobol", %{}, %{"extends" => "cobol"}, 3] do
        assert {:error, {:invalid_profile, _message}} = Profile.resolve(workspace(bad), source)
      end
    end

    test "matches the repo key the way repo_paths keys are matched" do
      source = %{repo: "acme/app", path: "/nonexistent", default_branch: "main"}
      assert {:ok, %Profile{name: "generic"}} = Profile.resolve(workspace("generic"), source)
    end
  end

  describe "validate_config/1" do
    test "accepts a registered name and a custom object" do
      assert Profile.validate_config("elixir") == :ok
      assert Profile.validate_config("generic") == :ok
      assert Profile.validate_config(%{"extends" => "generic"}) == :ok

      assert Profile.validate_config(%{
               "extends" => "elixir",
               "pin_files" => [".tool-versions"],
               "lockfiles" => ["mix.lock"],
               "artifact_dirs" => ["deps"],
               "deps_seed_script" => "mix deps.get"
             }) == :ok
    end

    test "refuses unknown names, missing or unknown extends and unknown keys" do
      for {bad, expected} <- [
            {"cobol", ~s(must be one of "elixir", "generic")},
            {3, "must be a profile name"},
            {%{}, ~s(.extends must be one of)},
            {%{"extends" => "cobol"}, ~s(.extends must be one of)},
            {%{"extends" => %{"extends" => "elixir"}}, ~s(.extends must be one of)},
            {%{"extends" => "generic", "lockfile" => ["x"]}, "unknown key(s) lockfile"},
            {%{"extends" => "generic", "lockfiles" => "go.sum"}, ".lockfiles must be a list"},
            {%{"extends" => "generic", "artifact_dirs" => ["/etc"]}, ".artifact_dirs must be"},
            {%{"extends" => "generic", "artifact_dirs" => ["a/../.."]}, ".artifact_dirs must be"},
            {%{"extends" => "generic", "pin_files" => [""]}, ".pin_files must be"},
            {%{"extends" => "generic", "deps_seed_script" => " "}, ".deps_seed_script must be"}
          ] do
        assert {:error, message} = Profile.validate_config(bad)
        assert message =~ expected, "#{inspect(bad)} gave #{message}"
      end
    end
  end
end
