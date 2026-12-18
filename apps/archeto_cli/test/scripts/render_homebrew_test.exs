defmodule ArchetoCli.Scripts.RenderHomebrewTest do
  @moduledoc """
  `scripts/render-homebrew.sh` (bd-dvonlz): renders the cask and formula with a
  release's real version and digests; checks Ruby syntax when `ruby` exists.
  """
  use ExUnit.Case, async: true

  @moduletag :linux
  @script Path.expand("../../../../scripts/render-homebrew.sh", __DIR__)
  @dmg_sha String.duplicate("a1", 32)
  @intel_sha String.duplicate("c3", 32)
  @intel_dmg "Wardmast-1.2.3-macos-x86_64-unsigned.dmg"
  @cli_sha String.duplicate("b2", 32)
  @dmg "Wardmast-1.2.3-macos-arm64-unsigned.dmg"

  defp render(args) do
    System.cmd("bash", [@script | args], stderr_to_stdout: true)
  end

  setup do
    out = Path.join(System.tmp_dir!(), "wm-brew-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(out) end)
    {:ok, out: out}
  end

  test "renders version, url and digests into the cask and formula", %{out: out} do
    {_, 0} =
      render([
        "v1.2.3",
        @dmg,
        @dmg_sha,
        @intel_dmg,
        @intel_sha,
        @cli_sha,
        out,
        "Archeto/archeto"
      ])

    cask = File.read!(Path.join(out, "archeto-desktop.rb"))
    formula = File.read!(Path.join(out, "archeto.rb"))

    assert cask =~ ~s(version "1.2.3")
    assert cask =~ ~r/on_arm do\s+sha256 "#{@dmg_sha}"\s+url "[^"]*\/v1\.2\.3\/#{@dmg}"/
    assert cask =~ ~r/on_intel do\s+sha256 "#{@intel_sha}"\s+url "[^"]*\/v1\.2\.3\/#{@intel_dmg}"/
    refute cask =~ "depends_on arch"
    assert formula =~ ~s(sha256 "#{@cli_sha}")
    assert formula =~ "releases/download/v1.2.3/archeto"
    assert formula =~ ~s(bin.install_symlink "archeto" => "ato")
    assert formula =~ "class Archeto < Formula"
    refute cask =~ ~r/@[A-Z_0-9]+@/
    refute formula =~ ~r/@[A-Z_0-9]+@/
  end

  test "rendered files are valid Ruby", %{out: out} do
    if System.find_executable("ruby") do
      {_, 0} = render(["v1.2.3", @dmg, @dmg_sha, @intel_dmg, @intel_sha, @cli_sha, out])

      for f <- ~w(archeto-desktop.rb archeto.rb) do
        {msg, status} = System.cmd("ruby", ["-c", Path.join(out, f)], stderr_to_stdout: true)
        assert status == 0, msg
      end
    end
  end

  test "rejects malformed digest and tag", %{out: out} do
    {msg, status} = render(["v1.2.3", @dmg, "nothex", @intel_dmg, @intel_sha, @cli_sha, out])
    assert status != 0 and msg =~ "bad dmg sha256"
    {msg, status} = render(["v1.2.3", @dmg, @dmg_sha, @dmg, @intel_sha, @cli_sha, out])
    assert status != 0 and msg =~ "bad intel dmg name"
    {msg, status} = render(["latest", @dmg, @dmg_sha, @intel_dmg, @intel_sha, @cli_sha, out])
    assert status != 0 and msg =~ "bad tag"
  end

  test "the cask token is archeto-desktop, the formula keeps archeto, and the repo defaults to Archeto/archeto",
       %{out: out} do
    {_, 0} = render(["v1.2.3", @dmg, @dmg_sha, @intel_dmg, @intel_sha, @cli_sha, out])

    cask = File.read!(Path.join(out, "archeto-desktop.rb"))
    formula = File.read!(Path.join(out, "archeto.rb"))

    assert cask =~ ~s(cask "archeto-desktop" do)
    assert cask =~ "https://github.com/Archeto/archeto/releases/download/v1.2.3/"
    assert formula =~ "https://github.com/Archeto/archeto/releases/download/v1.2.3/archeto"
    refute File.exists?(Path.join(out, "wardmast.rb"))
    refute cask =~ ~r{wardmast/wardmast}i
    refute formula =~ ~r{wardmast/wardmast}i
  end

  describe "tap_migrations.json for the old Wardmast/homebrew-tap" do
    @migrations Path.expand("../../../../packaging/homebrew/old-tap/tap_migrations.json", __DIR__)

    test "sends every name the old tap ever shipped to Archeto/homebrew-tap" do
      migrations = @migrations |> File.read!() |> Jason.decode!()

      assert migrations == %{
               "wardmast" => "archeto/tap/archeto-desktop",
               "ward" => "archeto/tap/archeto",
               "archeto" => "archeto/tap"
             }
    end
  end
end
