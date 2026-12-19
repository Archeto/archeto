defmodule ArchetoCli.Scripts.ReleaseDesktopLegacyNamesTest do
  @moduledoc """
  `scripts/release-desktop-legacy-names.sh` (ARC-R7): the desktop installers are built
  as `Archeto-<version>-*` and, for the shim window, the same bytes are also published
  as `Wardmast-<version>-*`, because an install.sh, Homebrew cask or download page
  from before the rename looks for that name. The `.sha256` is rewritten so
  `sha256sum -c` passes on both spellings.
  """
  use ExUnit.Case, async: true

  @moduletag :linux
  @script Path.expand("../../../../scripts/release-desktop-legacy-names.sh", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "wm-desktop-legacy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp sha(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)

  defp installer!(dir, name, body) do
    File.write!(Path.join(dir, name), body)
    File.write!(Path.join(dir, name <> ".sha256"), "#{sha(body)}  #{name}\n")
  end

  defp run(args, dir), do: System.cmd("bash", [@script | args], cd: dir, stderr_to_stdout: true)

  test "writes a legacy-named twin and a checksum that verifies under both names", %{dir: dir} do
    for {name, body} <- [
          {"Archeto-1.2.3-macos-arm64-unsigned.dmg", "dmg"},
          {"Archeto-1.2.3-linux-x86_64.deb", "deb"},
          {"Archeto-1.2.3-linux-x86_64.AppImage", "appimage"}
        ] do
      installer!(dir, name, body)
      legacy = String.replace_prefix(name, "Archeto-", "Wardmast-")

      {out, 0} = run([name], dir)
      assert out =~ legacy
      assert File.read!(Path.join(dir, legacy)) == body

      assert File.read!(Path.join(dir, legacy <> ".sha256")) == "#{sha(body)}  #{legacy}\n"
      assert {_, 0} = System.cmd("sha256sum", ["-c", legacy <> ".sha256"], cd: dir)
      assert {_, 0} = System.cmd("sha256sum", ["-c", name <> ".sha256"], cd: dir)
    end
  end

  test "keeps an executable bit so the AppImage twin still runs", %{dir: dir} do
    name = "Archeto-1.2.3-linux-x86_64.AppImage"
    installer!(dir, name, "appimage")
    File.chmod!(Path.join(dir, name), 0o755)

    {_, 0} = run([name], dir)
    mode = File.stat!(Path.join(dir, "Wardmast-1.2.3-linux-x86_64.AppImage")).mode
    assert Bitwise.band(mode, 0o100) != 0
  end

  test "refuses a file that is not named Archeto-*", %{dir: dir} do
    File.write!(Path.join(dir, "other.dmg"), "x")
    {out, status} = run(["other.dmg"], dir)
    assert status != 0
    assert out =~ "Archeto-"
  end

  test "refuses a missing input and no input", %{dir: dir} do
    {out, status} = run(["Archeto-1.2.3-linux-x86_64.deb"], dir)
    assert status != 0 and out =~ "not found"
    {_, status} = run([], dir)
    assert status != 0
  end
end
