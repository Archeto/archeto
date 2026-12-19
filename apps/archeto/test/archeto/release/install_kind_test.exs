defmodule Archeto.Release.InstallKindTest do
  # async: false — the :data_dir app env is global.
  use ExUnit.Case, async: false

  alias Archeto.Release.InstallKind

  setup do
    home = Path.join(System.tmp_dir!(), "arb-ik-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    previous = Application.fetch_env(:archeto, :data_dir)
    Application.put_env(:archeto, :data_dir, home)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:archeto, :data_dir, v)
        :error -> Application.delete_env(:archeto, :data_dir)
      end

      File.rm_rf(home)
    end)

    {:ok, home: home}
  end

  # A record as the live shell writes it: its own pid (here the test BEAM's).
  defp record(home, map) do
    map = Map.put_new(map, :shell_pid, String.to_integer(System.pid()))
    File.write!(Path.join(home, "desktop-install.json"), Jason.encode!(map))
  end

  test "no record: not a desktop install", %{home: _} do
    assert InstallKind.kind() == nil
    refute InstallKind.desktop?()
    refute InstallKind.in_app_updatable?()
    assert InstallKind.update_instructions("v2.0.0") == nil
  end

  test "an AppImage and a macOS app update in the app", %{home: home} do
    for kind <- ["appimage", "macos-app"] do
      record(home, %{kind: kind})
      assert InstallKind.kind() == kind
      assert InstallKind.desktop?()
      assert InstallKind.in_app_updatable?()
      assert InstallKind.update_instructions("v2.0.0") == nil
    end
  end

  test "a .deb is managed by apt and says how to update", %{home: home} do
    record(home, %{kind: "deb"})
    refute InstallKind.in_app_updatable?()
    assert InstallKind.desktop?()
    text = InstallKind.update_instructions("v2.0.0")
    assert text =~ "sudo apt install ./Wardmast-v2.0.0-linux-x86_64.deb"
  end

  test "an .rpm is managed by dnf and says how to update", %{home: home} do
    record(home, %{kind: "rpm"})
    refute InstallKind.in_app_updatable?()
    text = InstallKind.update_instructions("v2.0.0")
    assert text =~ "sudo dnf install ./Wardmast-v2.0.0-linux-x86_64.rpm"
  end

  test "a live shell does not make it a desktop install when a service manager owns the server",
       %{home: home} do
    unit = Path.join(home, "wardmast.service")
    previous = Application.fetch_env(:archeto, InstallKind)
    on_exit(fn -> restore_env(previous) end)
    Application.put_env(:archeto, InstallKind, service_files: [unit])

    for kind <- ["appimage", "macos-app", "deb"] do
      record(home, %{kind: kind})
      refute InstallKind.service_managed?()
      assert InstallKind.kind() == kind
    end

    File.write!(unit, "[Service]\n")
    assert InstallKind.service_managed?()

    for kind <- ["appimage", "macos-app", "deb"] do
      record(home, %{kind: kind})
      assert InstallKind.kind() == nil
      refute InstallKind.desktop?()
      refute InstallKind.in_app_updatable?()
      assert InstallKind.update_instructions("v2.0.0") == nil
    end
  end

  defp restore_env({:ok, v}), do: Application.put_env(:archeto, InstallKind, v)
  defp restore_env(:error), do: Application.delete_env(:archeto, InstallKind)

  test "the default service files cover both install generations (R5)" do
    files = InstallKind.default_service_files("/home/u", "/home/u/.config")

    # The R5 move installs archeto.service / com.archeto.server; an
    # un-migrated host still runs wardmast.service / com.wardmast.server.
    for name <- ["archeto.service", "wardmast.service"],
        dir <- ["/home/u/.config/systemd/user", "/etc/systemd/system"] do
      assert Path.join(dir, name) in files
    end

    for label <- ["com.archeto.server", "com.wardmast.server"] do
      assert "/home/u/Library/LaunchAgents/#{label}.plist" in files
      assert "/Library/LaunchDaemons/#{label}.plist" in files
    end

    # The migrate script's parked copies are not live units.
    refute Enum.any?(files, &String.ends_with?(&1, ".pre-archeto"))
  end

  test "an unrecognised kind is not updated in place", %{home: home} do
    record(home, %{kind: "flatpak"})
    refute InstallKind.in_app_updatable?()
    assert InstallKind.update_instructions("v2.0.0") =~ "flatpak"
  end

  test "a record of a shell that is gone, or that never wrote a pid, is no desktop install",
       %{home: home} do
    # A pid no process has (above the kernel's pid_max).
    for map <- [
          %{kind: "appimage", shell_pid: 4_194_999},
          %{kind: "deb", shell_pid: 4_194_999},
          %{kind: "appimage", shell_pid: nil},
          %{kind: "deb", shell_pid: "x"}
        ] do
      File.write!(Path.join(home, "desktop-install.json"), Jason.encode!(map))
      assert InstallKind.kind() == nil
      refute InstallKind.desktop?()
      refute InstallKind.in_app_updatable?()
      assert InstallKind.update_instructions("v2.0.0") == nil
    end
  end

  test "a live pid with a different start time is a reused pid, not the shell", %{home: home} do
    record(home, %{kind: "appimage", shell_start: "not-the-start-time"})
    refute InstallKind.in_app_updatable?()
    assert InstallKind.kind() == nil
  end

  test "an unreadable record is no record", %{home: home} do
    File.write!(Path.join(home, "desktop-install.json"), "{nope")
    assert InstallKind.kind() == nil
  end

  test "the bundled release's CLI launcher is found, preferring the current release", %{
    home: home
  } do
    bundle = Path.join(home, "bundle")
    File.mkdir_p!(Path.join(bundle, "bin"))
    File.write!(Path.join(bundle, "bin/archeto-cli"), "")
    record(home, %{kind: "appimage", release_dir: bundle})
    assert InstallKind.cli_path() == Path.join(bundle, "bin/archeto-cli")

    cur = Path.join(home, "releases/v2.0.0")
    File.mkdir_p!(Path.join(cur, "bin"))
    File.write!(Path.join(cur, "bin/archeto-cli"), "")
    File.ln_s!(cur, Path.join(home, "current"))
    assert InstallKind.cli_path() == Path.join(home, "current/bin/archeto-cli")
  end

  test "a release from before the rename has its launcher as bin/ward", %{home: home} do
    cur = Path.join(home, "releases/v1.0.0")
    File.mkdir_p!(Path.join(cur, "bin"))
    File.write!(Path.join(cur, "bin/ward"), "")
    File.ln_s!(cur, Path.join(home, "current"))
    assert InstallKind.cli_path() == Path.join(home, "current/bin/ward")

    # Both present: the new name wins.
    File.write!(Path.join(cur, "bin/archeto-cli"), "")
    assert InstallKind.cli_path() == Path.join(home, "current/bin/archeto-cli")
  end
end
