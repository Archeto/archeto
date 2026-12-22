defmodule ArchetoCli.InstallKindTest do
  # async: false — sets ARCHETO_DATA_HOME / HOMEBREW_CELLAR, which are process-global.
  use ExUnit.Case, async: false

  alias ArchetoCli.InstallKind

  setup do
    tmp = Path.join(System.tmp_dir!(), "install-kind-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    # The temp dir itself may sit behind a symlink; compare physical paths.
    tmp = InstallKind.realpath(tmp)

    saved = for k <- ~w(ARCHETO_DATA_HOME HOMEBREW_CELLAR), do: {k, System.get_env(k)}
    System.put_env("ARCHETO_DATA_HOME", Path.join(tmp, "data"))
    System.delete_env("HOMEBREW_CELLAR")

    on_exit(fn ->
      for {k, v} <- saved do
        if v, do: System.put_env(k, v), else: System.delete_env(k)
      end

      File.rm_rf(tmp)
    end)

    {:ok, tmp: tmp, install_path: Path.join(tmp, "home/.local/bin/archeto")}
  end

  defp executable!(path, body \\ "#!/bin/sh\n") do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end

  defp link!(target, link) do
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!(target, link)
    link
  end

  defp detect(script, install_path),
    do: InstallKind.detect(script: script, install_path: install_path)

  # A Homebrew prefix: the formula under Cellar, linked into bin with the
  # relative link brew makes.
  defp brew!(tmp, formula \\ "archeto") do
    cellar = executable!(Path.join(tmp, "brew/Cellar/#{formula}/0.6.74/bin/archeto"))

    link =
      link!("../Cellar/#{formula}/0.6.74/bin/archeto", Path.join(tmp, "brew/bin/archeto"))

    {cellar, link}
  end

  describe "detect/1" do
    test "a Homebrew formula, invoked through the prefix's relative symlink",
         %{tmp: tmp, install_path: install_path} do
      {cellar, link} = brew!(tmp)

      assert %{kind: :homebrew, path: ^cellar, command: "brew upgrade archeto"} =
               detect(link, install_path)
    end

    test "an old `ward` formula is Homebrew too", %{tmp: tmp, install_path: install_path} do
      {_cellar, link} = brew!(tmp, "ward")
      assert %{kind: :homebrew} = detect(link, install_path)
    end

    test "a ~/.local/bin symlink to the Homebrew copy is Homebrew",
         %{tmp: tmp, install_path: install_path} do
      {cellar, _} = brew!(tmp)
      link!(cellar, install_path)
      assert %{kind: :homebrew} = detect(install_path, install_path)
    end

    test "a renamed Cellar is recognised through HOMEBREW_CELLAR",
         %{tmp: tmp, install_path: install_path} do
      cellar = Path.join(tmp, "kegs")
      System.put_env("HOMEBREW_CELLAR", cellar)
      script = executable!(Path.join(cellar, "archeto/0.6.74/bin/archeto"))
      assert %{kind: :homebrew} = detect(script, install_path)
    end

    test "the macOS app bundle suggests the cask upgrade",
         %{tmp: tmp, install_path: install_path} do
      script =
        executable!(
          Path.join(
            tmp,
            "Applications/Archeto.app/Contents/Resources/release/bin/archeto.escript"
          )
        )

      assert %{kind: :desktop, command: "brew upgrade --cask archeto-desktop", message: message} =
               detect(script, install_path)

      assert message =~ "app's updater"
      assert message =~ "brew upgrade --cask archeto-desktop"
    end

    test "a Linux package's install prefix is the desktop app",
         %{tmp: tmp, install_path: install_path} do
      script = executable!(Path.join(tmp, "usr/lib/Archeto/release/bin/archeto.escript"))
      assert %{kind: :desktop, message: message} = detect(script, install_path)
      assert message =~ "app's updater"
      refute message =~ "brew"
    end

    test "the pre-rename app bundle and package prefix are the desktop app too",
         %{tmp: tmp, install_path: install_path} do
      name = Archeto.Footprint.title(:legacy)

      for dir <- ["Applications/#{name}.app/Contents/Resources", "usr/lib/#{name}"] do
        script = executable!(Path.join([tmp, dir, "release/bin/archeto.escript"]))
        assert %{kind: :desktop} = detect(script, install_path)
      end
    end

    test "a release under the data home is `server deploy`'s",
         %{tmp: tmp, install_path: install_path} do
      release = Path.join(tmp, "data/releases/v0.6.74")
      script = executable!(Path.join(release, "bin/archeto.escript"))
      link!("releases/v0.6.74", Path.join(tmp, "data/current"))

      assert %{kind: :server_release, path: ^script, command: command} =
               detect(Path.join(tmp, "data/current/bin/archeto.escript"), install_path)

      assert command == "archeto server deploy"
    end

    test "`--version` is carried into the server deploy command",
         %{tmp: tmp, install_path: install_path} do
      script = executable!(Path.join(tmp, "data/releases/v0.6.74/bin/archeto.escript"))

      assert %{command: "archeto server deploy --version v0.7.0"} =
               InstallKind.detect(script: script, install_path: install_path, version: "v0.7.0")
    end

    test "a data-home release a running desktop shell supervises is the desktop app",
         %{tmp: tmp, install_path: install_path} do
      script = executable!(Path.join(tmp, "data/releases/v1/bin/archeto.escript"))

      # This test VM stands in for the shell: its pid is alive.
      File.write!(
        Path.join(tmp, "data/desktop-install.json"),
        Jason.encode!(%{kind: "deb", shell_pid: String.to_integer(System.pid())})
      )

      assert %{kind: :desktop, command: command} =
               InstallKind.detect(script: script, install_path: install_path, version: "v0.7.0")

      assert command == "sudo apt install ./Archeto-v0.7.0-linux-x86_64.deb"
    end

    test "a release bundle unpacked elsewhere (install.sh --dest) is a server release",
         %{tmp: tmp, install_path: install_path} do
      script = executable!(Path.join(tmp, "srv/current/bin/archeto.escript"))
      executable!(Path.join(tmp, "srv/current/bin/archeto-cli"))
      assert %{kind: :server_release} = detect(script, install_path)
    end

    test "the install path, and the legacy names beside it, are the ~/.local/bin install",
         %{install_path: install_path} do
      executable!(install_path)

      for name <- ~w(archeto ato ward wm arb) do
        script = Path.join(Path.dirname(install_path), name)
        assert %{kind: :local_bin, command: "archeto self-update"} = detect(script, install_path)
      end
    end

    test "a ~/.local/bin entry symlinked to an unmanaged file is still the local install",
         %{tmp: tmp, install_path: install_path} do
      target = executable!(Path.join(tmp, "dotfiles/archeto"))
      link!(target, install_path)
      assert %{kind: :local_bin} = detect(install_path, install_path)
    end

    test "anything else is unknown", %{tmp: tmp, install_path: install_path} do
      script = executable!(Path.join(tmp, "somewhere/archeto"))

      assert %{kind: :unknown, command: "archeto self-update --force", message: message} =
               detect(script, install_path)

      assert message =~ script
      assert message =~ install_path
    end

    test "an unresolvable script name is unknown", %{install_path: install_path} do
      assert %{kind: :unknown, path: nil} = detect(nil, install_path)
    end
  end

  describe "path_copies/1" do
    test "lists every distinct `archeto` in PATH order, once",
         %{tmp: tmp, install_path: install_path} do
      executable!(install_path)
      {cellar, link} = brew!(tmp)
      # A second PATH entry that resolves to the same file as brew/bin.
      link!(Path.join(tmp, "brew/bin"), Path.join(tmp, "brewbin"))
      # Not executable: the shell would skip it.
      File.mkdir_p!(Path.join(tmp, "stale"))
      File.write!(Path.join(tmp, "stale/archeto"), "")

      path_env =
        Enum.join(
          [
            Path.join(tmp, "stale"),
            Path.dirname(install_path),
            Path.dirname(link),
            Path.join(tmp, "brewbin"),
            Path.join(tmp, "missing")
          ],
          ":"
        )

      assert [
               %{path: ^install_path, kind: :local_bin},
               %{path: ^link, resolved: ^cellar, kind: :homebrew}
             ] = InstallKind.path_copies(path_env: path_env, install_path: install_path)
    end

    test "a release launcher counts as the escript it runs",
         %{tmp: tmp, install_path: install_path} do
      release = Path.join(tmp, "data/releases/v1")
      script = executable!(Path.join(release, "bin/archeto.escript"))
      launcher = executable!(Path.join(release, "bin/archeto-cli"))
      link!(launcher, install_path)

      assert [%{resolved: ^script, kind: :server_release}] =
               InstallKind.path_copies(
                 path_env: Path.dirname(install_path),
                 install_path: install_path
               )
    end
  end
end
