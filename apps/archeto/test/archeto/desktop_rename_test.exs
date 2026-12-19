defmodule Archeto.DesktopRenameTest do
  @moduledoc """
  ARC-R7 (docs/rename/archeto.md): the desktop app is `Archeto`, but the three ids
  that live in other people's keychains, login items and signed bundles stay frozen
  so an existing install upgrades in place. This reads the desktop sources and
  config as text, so a change to any of the frozen ids (or a regression of the
  product name) fails here and not on a user's machine.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  defp read!(path), do: File.read!(Path.join(@root, path))

  describe "frozen ids" do
    test "the bundle id is dev.arbiter.desktop" do
      conf = "desktop/src-tauri/tauri.conf.json" |> read!() |> JSON.decode!()
      assert conf["identifier"] == "dev.arbiter.desktop"
    end

    test "the login-item label is dev.arbiter.desktop" do
      assert read!("desktop/shell-core/src/login_item.rs") =~
               ~s(pub const LABEL: &str = "dev.arbiter.desktop";)
    end

    test "the keychain service is dev.arbiter.wardmast" do
      assert read!("desktop/shell-core/src/credentials.rs") =~
               ~s(pub const SERVICE: &str = "dev.arbiter.wardmast";)
    end
  end

  describe "product name" do
    test "the Tauri config names the app and its window Archeto" do
      conf = "desktop/src-tauri/tauri.conf.json" |> read!() |> JSON.decode!()
      assert conf["productName"] == "Archeto"
      assert [%{"title" => "Archeto"}] = conf["app"]["windows"]
    end

    test "the shell binary is archeto-desktop" do
      assert read!("desktop/src-tauri/Cargo.toml") =~ ~s(name = "archeto-desktop")
      assert read!("desktop/src-tauri/Cargo.lock") =~ ~s(name = "archeto-desktop")
      refute read!("desktop/src-tauri/Cargo.lock") =~ ~s(name = "wardmast-desktop")
    end

    test "the .deb replaces the legacy package instead of installing beside it" do
      deb =
        "desktop/src-tauri/tauri.linux.conf.json"
        |> read!()
        |> JSON.decode!()
        |> get_in(["bundle", "linux", "deb"])

      assert "wardmast" in deb["replaces"]
      assert "wardmast" in deb["conflicts"]
    end

    test "the .deb keeps /usr/bin/wardmast-desktop as a link so an old autostart entry still launches" do
      deb =
        "desktop/src-tauri/tauri.linux.conf.json"
        |> read!()
        |> JSON.decode!()
        |> get_in(["bundle", "linux", "deb"])

      assert deb["postInstallScript"] == "linux/postinst"
      assert deb["postRemoveScript"] == "linux/postrm"

      postinst = read!("desktop/src-tauri/linux/postinst")
      assert postinst =~ "ln -s archeto-desktop /usr/bin/wardmast-desktop"

      postrm = read!("desktop/src-tauri/linux/postrm")
      assert postrm =~ "/usr/bin/wardmast-desktop"
      assert postrm =~ "rm -f"

      assert read!(".github/workflows/desktop.yml") =~ "usr/bin/wardmast-desktop"
    end

    test "the packaging scripts publish Archeto-<version>-* installers" do
      assert read!("desktop/scripts/package-linux.sh") =~ ~s(deb_name="Archeto-${version})
      assert read!("desktop/scripts/package-linux.sh") =~ ~s(appimage_name="Archeto-${version})
      assert read!("desktop/scripts/package-macos.sh") =~ ~s(dmg="$out/Archeto-${version})
      assert read!("desktop/scripts/package-macos.sh") =~ ~s(-volname "Archeto")
      refute read!("desktop/scripts/package-macos.sh") =~ "Wardmast-${version}"
    end

    test "the release workflow builds Archeto.app and dual-publishes the legacy-named twins" do
      wf = read!(".github/workflows/release.yml")
      assert wf =~ "bundle/macos/Archeto.app/Contents/MacOS/archeto-desktop"
      refute wf =~ "bundle/macos/Wardmast.app"
      assert wf =~ "release-desktop-legacy-names.sh"
      # the Homebrew job reads the canonical Archeto- dmg names
      assert wf =~ ~s(--pattern "Archeto-*-macos-arm64*.dmg.sha256")
    end

    test "the download page and the cask resolve the new names" do
      site = "site/site.json" |> read!() |> JSON.decode!()
      assert site["asset_prefix"] == "Archeto"
      cask = read!("packaging/homebrew/archeto-desktop.rb.tmpl")
      assert cask =~ ~s(app "Archeto.app")
      assert cask =~ ~s(name "Archeto")
      # data lives where it always did until R5 moves it: the zap must still find it
      assert cask =~ "~/Library/Application Support/Wardmast"
    end
  end
end
