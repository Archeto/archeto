defmodule Archeto.Worker.ReviewDepsTest do
  @moduledoc "bd-kl2xec: what of a checkout's `mix.lock` its `deps/` does not hold."
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Archeto.Worker.ReviewDeps

  @lock """
  %{
    "ok": {:hex, :ok, "1.2.3", "abc", [:mix], [], "hexpm", "def"},
    "bumped": {:hex, :bumped, "2.0.0", "abc", [:mix], [], "hexpm", "def"},
    "added": {:hex, :added_pkg, "0.1.0", "abc", [:mix], [], "hexpm", "def"},
    "pinned": {:git, "https://example.com/pinned.git", "aaaa1111", []},
    "moved": {:git, "https://example.com/moved.git", "bbbb2222", [ref: "bbbb2222"]},
  }
  """

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.write!(Path.join(dir, "mix.exs"), "# never evaluated: raise\n")
    File.write!(Path.join(dir, "mix.lock"), @lock)

    for {app, version} <- [ok: "1.2.3", bumped: "1.9.0"] do
      write!(dir, "deps/#{app}/hex_metadata.config", ~s({<<"version">>,<<"#{version}">>}.\n))
    end

    write!(dir, "deps/pinned/.git/HEAD", "aaaa1111\n")
    write!(dir, "deps/moved/.git/HEAD", "0000ffff\n")
    :ok
  end

  defp write!(dir, path, content) do
    file = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, content)
  end

  defp runner(answer) do
    test = self()

    Application.put_env(:archeto, :review_deps_runner, fn request, _opts ->
      send(test, {:ran, request})
      answer
    end)

    on_exit(fn -> Application.delete_env(:archeto, :review_deps_runner) end)
  end

  test "missing and wrong-version dependencies are stale", %{tmp_dir: dir} do
    assert ReviewDeps.stale(dir) == ["bumped", "added", "moved"]
  end

  test "a repo without a mix.exs or a mix.lock has nothing stale", %{tmp_dir: dir} do
    File.rm!(Path.join(dir, "mix.lock"))
    assert ReviewDeps.stale(dir) == []
  end

  test "a failed or unavailable fetch is logged and never fails the review", %{tmp_dir: dir} do
    runner({:unavailable, :no_sandbox})
    assert capture_log(fn -> assert ReviewDeps.refresh(dir) == :ok end) =~ "no_sandbox"
    assert_received {:ran, %{command: "mix deps.get --check-locked", placement: :host}}

    runner({:ok, %{exit_status: 1, output: "registry unreachable"}})
    assert capture_log(fn -> assert ReviewDeps.refresh(dir) == :ok end) =~ "registry unreachable"
  end
end
