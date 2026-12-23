defmodule Archeto.Test.MixRepoFixture do
  @moduledoc """
  A primary repo that is a small mix project with one fetched and compiled
  dependency, its bare `origin`, and a pushed task branch with its own test
  (bd-kt1ga7). What a reviewer's checkout has to be able to `git diff` and
  `mix test`.

  The dependency is a local git repo, so nothing needs Hex or the network. An
  unseeded checkout fails `mix test` with `Unchecked dependencies`.
  """

  @branch "feature/mix-review"
  @test_file "test/feature_test.exs"

  @doc "Build under `dir`; returns `%{repo:, branch:, test_file:}`."
  def build!(dir) do
    dep = Path.join(dir, "tiny_dep")
    repo = Path.join(dir, "repo")
    bare = Path.join(dir, "origin.git")

    write!(dep, "mix.exs", mix_exs("TinyDep", :tiny_dep, "[]"))
    write!(dep, "lib/tiny_dep.ex", "defmodule TinyDep do\n  def answer, do: 42\nend\n")
    init!(dep)
    commit!(dep, "dep")

    deps = "[{:tiny_dep, git: #{inspect(dep)}}]"
    write!(repo, "mix.exs", mix_exs("Demo", :demo, deps))
    write!(repo, ".gitignore", "/deps/\n/_build/\n")
    write!(repo, "test/test_helper.exs", "ExUnit.start()\n")
    init!(repo)
    mix!(repo, ["deps.get"])
    mix!(repo, ["deps.compile"])
    commit!(repo, "seed")

    run!("git", ["clone", "--bare", "-q", repo, bare], dir)
    git!(repo, ["remote", "add", "origin", bare])
    git!(repo, ["fetch", "-q", "origin"])

    git!(repo, ["checkout", "-q", "-b", @branch])

    write!(repo, "lib/feature.ex", """
    defmodule Demo.Feature do
      def answer, do: TinyDep.answer()
    end
    """)

    write!(repo, @test_file, """
    defmodule Demo.FeatureTest do
      use ExUnit.Case

      test "answers through the dependency" do
        assert Demo.Feature.answer() == 42
      end
    end
    """)

    commit!(repo, "feature work")
    git!(repo, ["push", "-q", "origin", @branch])
    git!(repo, ["checkout", "-q", "main"])

    %{repo: repo, branch: @branch, test_file: @test_file}
  end

  @doc "The env a `mix` child needs so nothing of this test run's mix leaks in."
  def mix_env do
    [
      {"MIX_ENV", "test"},
      {"MIX_EXS", nil},
      {"MIX_BUILD_PATH", nil},
      {"MIX_BUILD_ROOT", nil},
      {"MIX_DEPS_PATH", nil},
      {"MIX_TARGET", nil}
    ]
  end

  defp mix_exs(module, app, deps) do
    """
    defmodule #{module}.MixProject do
      use Mix.Project
      def project, do: [app: #{inspect(app)}, version: "0.1.0", deps: #{deps}]
    end
    """
  end

  defp write!(root, path, content) do
    file = Path.join(root, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, content)
  end

  defp init!(repo) do
    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["config", "user.email", "fixture@example.com"])
    git!(repo, ["config", "user.name", "Fixture"])
    git!(repo, ["config", "commit.gpgsign", "false"])
  end

  defp commit!(repo, message) do
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", message])
  end

  defp git!(repo, args), do: run!("git", args, repo)
  defp mix!(repo, args), do: run!("mix", args, repo, mix_env())

  defp run!(command, args, dir, env \\ []) do
    case System.cmd(command, args, cd: dir, env: env, stderr_to_stdout: true) do
      {out, 0} -> out
      {out, status} -> raise "#{command} #{Enum.join(args, " ")} exited #{status}:\n#{out}"
    end
  end
end
