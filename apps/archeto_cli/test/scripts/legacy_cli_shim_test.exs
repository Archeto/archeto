defmodule ArchetoCli.Scripts.LegacyCliShimTest do
  @moduledoc """
  The release's `bin/ward` and `bin/wm` (rel/overlays/bin, docs/rename/archeto.md R3) are
  deprecation shims: a one-line notice on stderr, then `bin/archeto-cli` with the same
  arguments and exit code.
  """
  use ExUnit.Case, async: true

  import Bitwise

  @overlays Path.expand("../../../../rel/overlays/bin", __DIR__)

  @moduletag :tmp_dir

  # A stand-in launcher: echoes one argument per line and exits with $FAKE_EXIT.
  defp fake_bin!(dir) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- ~w(ward wm) do
      File.cp!(Path.join(@overlays, name), Path.join(bin, name))
      File.chmod!(Path.join(bin, name), 0o755)
    end

    File.write!(
      Path.join(bin, "archeto-cli"),
      "#!/bin/sh\nfor a in \"$@\"; do echo \"[$a]\"; done\nexit \"${FAKE_EXIT:-0}\"\n"
    )

    File.chmod!(Path.join(bin, "archeto-cli"), 0o755)
    bin
  end

  for name <- ~w(ward wm) do
    test "bin/#{name} is executable, warns once on stderr and forwards argv and the exit code",
         %{tmp_dir: dir} do
      name = unquote(name)
      assert (File.stat!(Path.join(@overlays, name)).mode &&& 0o111) != 0
      bin = fake_bin!(dir)
      err = Path.join(dir, "err.txt")

      assert {"[server]\n[doctor]\n[a b]\n", 0} =
               System.cmd("sh", ["-c", ~s("#{bin}/#{name}" server doctor "a b" 2>"#{err}")])

      notice = File.read!(err)
      assert notice =~ "`#{name}` is deprecated; use `archeto` (or `ato`)"
      assert length(String.split(String.trim(notice), "\n")) == 1

      assert {_, 42} =
               System.cmd("sh", ["-c", ~s("#{bin}/#{name}" x 2>/dev/null)],
                 env: [{"FAKE_EXIT", "42"}]
               )
    end

    test "bin/#{name} works through a symlink (install.sh links it into ~/.local/bin)", %{
      tmp_dir: dir
    } do
      name = unquote(name)
      bin = fake_bin!(dir)
      link_dir = Path.join(dir, "local-bin")
      File.mkdir_p!(link_dir)
      File.ln_s!(Path.join(bin, name), Path.join(link_dir, name))

      assert {"[--version]\n", 0} =
               System.cmd("sh", ["-c", ~s("#{link_dir}/#{name}" --version 2>/dev/null)])
    end
  end

  test "a shim without its launcher fails clearly", %{tmp_dir: dir} do
    bin = fake_bin!(dir)
    File.rm!(Path.join(bin, "archeto-cli"))

    assert {out, 127} = System.cmd(Path.join(bin, "ward"), [], stderr_to_stdout: true)
    assert out =~ "archeto-cli is missing"
  end
end
