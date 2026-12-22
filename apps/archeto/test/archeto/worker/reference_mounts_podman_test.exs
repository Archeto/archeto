defmodule Archeto.Worker.ReferenceMountsPodmanTest do
  @moduledoc """
  bd-6hu632: a reference mount is read-only inside a real rootless podman.

  Opt-in, like `Archeto.Worker.ContainerPodmanTest`:

      cd apps/archeto && mix test --include podman \\
        test/archeto/worker/reference_mounts_podman_test.exs
  """
  use ExUnit.Case, async: false

  alias Archeto.Worker.Container

  @moduletag :podman
  @moduletag timeout: 180_000
  @image "docker.io/library/debian:12"

  setup do
    {_, 0} = System.cmd("podman", ["image", "exists", @image])
    dir = Path.join(System.tmp_dir!(), "arb-podman-ref-#{System.unique_integer([:positive])}")
    wt = Path.join(dir, "wt")
    mount = Path.join(dir, "_refs/bd-1/0-specs")
    File.mkdir_p!(wt)
    File.mkdir_p!(mount)
    file = Path.join(mount, "spec.md")
    File.write!(file, "committed\n")
    name = Container.name_for("test-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      Container.stop(name)
      File.rm_rf!(dir)
    end)

    %{wt: wt, mount: mount, spec_file: file, name: name}
  end

  test "a write into the mount fails", ctx do
    script = """
    grep -q committed '#{ctx.mount}/spec.md' && echo READABLE
    ( echo changed > '#{ctx.mount}/spec.md' ) 2>/dev/null || echo WRITE_REFUSED
    ( echo new > '#{ctx.mount}/new.md' ) 2>/dev/null || echo CREATE_REFUSED
    """

    assert {:ok, {out, _status}} =
             Container.run(["sh", "-c", script],
               worktree: ctx.wt,
               name: ctx.name,
               image: @image,
               readonly_paths: [ctx.mount]
             )

    for marker <- ~w(READABLE WRITE_REFUSED CREATE_REFUSED), do: assert(out =~ marker, out)
    assert File.read!(ctx.spec_file) == "committed\n"
  end
end
