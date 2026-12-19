defmodule ArchetoCli.Scripts.InstallShTest do
  @moduledoc """
  `scripts/install.sh` (bd-dvonlz): asset selection per platform, checksum
  verification and refusal on mismatch, run against a `file://` fake release.
  """
  use ExUnit.Case, async: true

  @moduletag :linux
  @script Path.expand("../../../../scripts/install.sh", __DIR__)
  @tag_name "v1.2.3"

  defp run(args, env, opts \\ []) do
    System.cmd("bash", [@script | args], [env: env, stderr_to_stdout: true] ++ opts)
  end

  defp sha(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)

  defp release!(files) do
    root = Path.join(System.tmp_dir!(), "wm-install-#{System.unique_integer([:positive])}")
    dir = Path.join(root, @tag_name)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(root) end)

    for {name, content, sha_override} <- files do
      File.write!(Path.join(dir, name), content)
      File.write!(Path.join(dir, name <> ".sha256"), "#{sha_override || sha(content)}  #{name}\n")
    end

    root
  end

  defp env(root, os, arch) do
    home = Path.join(root, "home")
    File.mkdir_p!(home)
    tmp = Path.join(root, "tmp")
    File.mkdir_p!(tmp)

    [
      {"HOME", home},
      {"TMPDIR", tmp},
      {"ARCHETO_BASE_URL", "file://" <> root},
      {"ARCHETO_INSTALL_OS", os},
      {"ARCHETO_INSTALL_ARCH", arch},
      {"PATH", "/usr/bin:/bin"}
    ]
  end

  describe "asset selection (--print-asset)" do
    test "linux x86_64 picks a Linux desktop package" do
      {out, 0} =
        run(["--version", @tag_name, "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Linux"},
          {"ARCHETO_INSTALL_ARCH", "x86_64"}
        ])

      assert out =~ "platform=linux-x86_64"
      assert out =~ ~r/asset=Archeto-1\.2\.3-linux-x86_64\.(deb|rpm|AppImage)/
    end

    test "linux x86_64 server component picks the linux tarball" do
      {out, 0} =
        run(["--version", @tag_name, "--component", "server", "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Linux"},
          {"ARCHETO_INSTALL_ARCH", "x86_64"}
        ])

      assert out =~ "asset=archeto-v1.2.3-linux.tar.gz"
    end

    test "the server tarball is looked up as archeto- first, then the legacy arbiter- and wardmast- names" do
      {out, 0} =
        run(["--version", @tag_name, "--component", "server", "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Linux"},
          {"ARCHETO_INSTALL_ARCH", "x86_64"}
        ])

      assert Regex.scan(~r/^asset=(.*)$/m, out, capture: :all_but_first) == [
               ["archeto-v1.2.3-linux.tar.gz"],
               ["arbiter-v1.2.3-linux.tar.gz"],
               ["wardmast-v1.2.3-linux.tar.gz"]
             ]

      {out, 0} =
        run(["--version", @tag_name, "--component", "server", "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Darwin"},
          {"ARCHETO_INSTALL_ARCH", "x86_64"}
        ])

      assert out =~ "asset=archeto-v1.2.3-darwin-x86_64.tar.gz"
    end

    test "macos arm64 picks the arm64 dmg, signed name first" do
      {out, 0} =
        run(["--version", @tag_name, "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Darwin"},
          {"ARCHETO_INSTALL_ARCH", "arm64"}
        ])

      assert out =~ "platform=macos-arm64"
      assert out =~ "asset=Archeto-1.2.3-macos-arm64.dmg\n"
      assert out =~ "asset=Archeto-1.2.3-macos-arm64-unsigned.dmg"
    end

    test "macos x86_64 defaults to the x86_64 desktop dmg" do
      {out, 0} =
        run(["--version", @tag_name, "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Darwin"},
          {"ARCHETO_INSTALL_ARCH", "x86_64"}
        ])

      assert out =~ "platform=macos-x86_64"
      assert out =~ "component=desktop"
      assert out =~ "asset=Archeto-1.2.3-macos-x86_64.dmg\n"
      assert out =~ "asset=Archeto-1.2.3-macos-x86_64-unnotarised.dmg"
      assert out =~ "asset=Archeto-1.2.3-macos-x86_64-unsigned.dmg"
    end

    test "macos x86_64 server component picks the darwin x86_64 tarball" do
      {out, 0} =
        run(["--version", @tag_name, "--component", "server", "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Darwin"},
          {"ARCHETO_INSTALL_ARCH", "x86_64"}
        ])

      assert out =~ "asset=archeto-v1.2.3-darwin-x86_64.tar.gz"
    end

    test "unsupported platform is refused" do
      {out, status} =
        run(["--version", @tag_name, "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Linux"},
          {"ARCHETO_INSTALL_ARCH", "aarch64"}
        ])

      assert status != 0
      assert out =~ "no Archeto build for linux-arm64"
    end
  end

  describe "download and verification" do
    test "installs the cli when the checksum matches (digest is the first field)" do
      root = release!([{"archeto", "#!/bin/sh\necho archeto $*\n", nil}])
      e = env(root, "Linux", "x86_64")

      {out, 0} = run(["--version", @tag_name, "--component", "cli"], e)
      assert out =~ "sha256 OK"
      assert out =~ "signature check skipped"
      bin = Path.join(root, "home/.local/bin")
      assert File.read!(Path.join(bin, "archeto")) =~ "echo archeto"

      # `ato` is the short alias: a link to `archeto`, running the same thing.
      assert {:ok, "archeto"} = File.read_link(Path.join(bin, "ato"))
      {ato_out, 0} = System.cmd(Path.join(bin, "ato"), ["version"], stderr_to_stdout: true)
      assert ato_out == "archeto version\n"

      # `ward` and `wm` are deprecation shims that forward to `archeto`.
      for legacy <- ~w(ward wm) do
        {legacy_out, 0} =
          System.cmd(Path.join(bin, legacy), ["version"], stderr_to_stdout: true)

        assert legacy_out =~ "`#{legacy}` is deprecated; use `archeto` (or `ato`)"
        assert legacy_out =~ "archeto version"
      end
    end

    test "installs a release that only publishes the legacy `ward` asset as `archeto`" do
      root = release!([{"ward", "#!/bin/sh\necho legacy\n", nil}])

      {out, 0} =
        run(["--version", @tag_name, "--component", "cli"], env(root, "Linux", "x86_64"))

      assert out =~ "sha256 OK"
      assert File.read!(Path.join(root, "home/.local/bin/archeto")) =~ "echo legacy"
      assert {:ok, "archeto"} = File.read_link(Path.join(root, "home/.local/bin/ato"))
    end

    test "the cli component's candidates are archeto, then the legacy ward" do
      {out, 0} =
        run(["--version", @tag_name, "--component", "cli", "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Linux"},
          {"ARCHETO_INSTALL_ARCH", "x86_64"}
        ])

      assert Regex.scan(~r/^asset=(.*)$/m, out, capture: :all_but_first) == [
               ["archeto"],
               ["ward"]
             ]
    end

    test "refuses a checksum mismatch and installs nothing" do
      root = release!([{"archeto", "payload", String.duplicate("0", 64)}])
      e = env(root, "Linux", "x86_64")

      {out, status} = run(["--version", @tag_name, "--component", "cli"], e)
      assert status != 0
      assert out =~ "CHECKSUM MISMATCH"
      refute File.exists?(Path.join(root, "home/.local/bin/archeto"))
    end

    test "macos arm64 falls back to the -unsigned dmg and says how to open it" do
      name = "Archeto-1.2.3-macos-arm64-unsigned.dmg"
      root = release!([{name, "dmgbytes", nil}])
      e = env(root, "Darwin", "arm64")

      {out, 0} = run(["--version", @tag_name], e)
      assert out =~ "sha256 OK"
      assert out =~ "right-click"
      assert File.exists?(Path.join(root, "home/.archeto/downloads/#{name}"))
    end

    test "macos x86_64 installs the unsigned x86_64 dmg" do
      name = "Archeto-1.2.3-macos-x86_64-unsigned.dmg"
      root = release!([{name, "dmgbytes", nil}])

      {out, 0} = run(["--version", @tag_name], env(root, "Darwin", "x86_64"))
      assert out =~ "sha256 OK"
      assert File.exists?(Path.join(root, "home/.archeto/downloads/#{name}"))
    end

    defp with_dpkg(root) do
      bin = Path.join(root, "dpkgbin")
      File.mkdir_p!(bin)
      path = Path.join(bin, "dpkg")
      File.write!(path, "#!/bin/sh\nexit 0\n")
      File.chmod!(path, 0o755)
      List.keyreplace(env(root, "Linux", "x86_64"), "PATH", 0, {"PATH", bin <> ":/usr/bin:/bin"})
    end

    test "linux desktop with dpkg saves the .deb and prints sudo apt install without running it" do
      name = "Archeto-1.2.3-linux-x86_64.deb"
      root = release!([{name, "debbytes", nil}])

      {out, 0} = run(["--version", @tag_name], with_dpkg(root))
      assert out =~ "sha256 OK"
      assert out =~ "sudo apt install #{root}/home/.archeto/downloads/#{name}"
      assert File.exists?(Path.join(root, "home/.archeto/downloads/#{name}"))
    end

    defp with_rpm(root) do
      # PATH holds a stub `rpm` plus symlinks to the tools install.sh needs, so a
      # Debian host's dpkg is invisible and the rpm branch is taken.
      bin = Path.join(root, "rpmbin")
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "rpm"), "#!/bin/sh\nexit 0\n")
      File.chmod!(Path.join(bin, "rpm"), 0o755)

      tools = ~w(sh bash curl sha256sum shasum uname mkdir cp chmod cat tr awk sed grep mktemp
                 rm dirname basename head cut date env tar od printf id mv ln wc sort tail)

      for tool <- tools,
          src = System.find_executable(tool),
          do: File.ln_s(src, Path.join(bin, tool))

      List.keyreplace(env(root, "Linux", "x86_64"), "PATH", 0, {"PATH", bin})
    end

    test "linux desktop with rpm but no dpkg saves the .rpm and prints sudo dnf install without running it" do
      name = "Wardmast-1.2.3-linux-x86_64.rpm"
      root = release!([{name, "rpmbytes", nil}])

      {out, 0} = run(["--version", @tag_name], with_rpm(root))
      assert out =~ "sha256 OK"
      assert out =~ "sudo dnf install #{root}/home/.archeto/downloads/#{name}"
      assert File.exists?(Path.join(root, "home/.archeto/downloads/#{name}"))
    end

    test "linux desktop with ARCHETO_INSTALL_FORMAT=appimage installs the AppImage" do
      name = "Archeto-1.2.3-linux-x86_64.AppImage"
      root = release!([{name, "appimagebytes", nil}])
      e = [{"ARCHETO_INSTALL_FORMAT", "appimage"} | with_dpkg(root)]

      {out, 0} = run(["--version", @tag_name], e)
      assert out =~ "sha256 OK"
      target = Path.join(root, "home/.local/bin/Archeto.AppImage")
      assert File.read!(target) == "appimagebytes"
      assert File.stat!(target).mode |> Bitwise.band(0o100) != 0
    end

    test "a release cut before the rename (legacy names only) still installs" do
      name = "Wardmast-1.2.3-linux-x86_64.AppImage"
      root = release!([{name, "oldbytes", nil}])
      e = [{"ARCHETO_INSTALL_FORMAT", "appimage"} | with_dpkg(root)]

      {out, 0} = run(["--version", @tag_name], e)
      assert out =~ "sha256 OK"
      assert File.read!(Path.join(root, "home/.local/bin/Archeto.AppImage")) == "oldbytes"
    end

    test "the legacy names are tried after the Archeto- ones" do
      {out, 0} =
        run(["--version", @tag_name, "--print-asset"], [
          {"ARCHETO_INSTALL_OS", "Darwin"},
          {"ARCHETO_INSTALL_ARCH", "arm64"}
        ])

      assets = Regex.scan(~r/^asset=(.*)$/m, out, capture: :all_but_first) |> List.flatten()

      assert assets == [
               "Archeto-1.2.3-macos-arm64.dmg",
               "Archeto-1.2.3-macos-arm64-unnotarised.dmg",
               "Archeto-1.2.3-macos-arm64-unsigned.dmg",
               "Wardmast-1.2.3-macos-arm64.dmg",
               "Wardmast-1.2.3-macos-arm64-unnotarised.dmg",
               "Wardmast-1.2.3-macos-arm64-unsigned.dmg"
             ]
    end

    test "installing the AppImage keeps the Wardmast.AppImage an earlier install left as a link to the new build" do
      name = "Archeto-1.2.3-linux-x86_64.AppImage"
      root = release!([{name, "newbytes", nil}])
      old = Path.join(root, "home/.local/bin/Wardmast.AppImage")
      File.mkdir_p!(Path.dirname(old))
      File.write!(old, "oldbytes")
      e = [{"ARCHETO_INSTALL_FORMAT", "appimage"} | with_dpkg(root)]

      {out, 0} = run(["--version", @tag_name], e)
      assert out =~ "Archeto.AppImage"
      # An autostart entry written by the old app still names this path.
      assert {:ok, _} = File.read_link(old)
      assert File.read!(old) == "newbytes"
      assert File.read!(Path.join(root, "home/.local/bin/Archeto.AppImage")) == "newbytes"
    end

    defp stub_cosign!(root, exit_code) do
      bin = Path.join(root, "stubbin")
      File.mkdir_p!(bin)
      log = Path.join(root, "cosign.args")
      path = Path.join(bin, "cosign")
      File.write!(path, "#!/bin/sh\nprintf '%s\\n' \"$@\" > '#{log}'\nexit #{exit_code}\n")
      File.chmod!(path, 0o755)
      {bin, log}
    end

    defp with_cosign(root, exit_code) do
      {bin, log} = stub_cosign!(root, exit_code)

      e =
        List.keyreplace(
          env(root, "Linux", "x86_64"),
          "PATH",
          0,
          {"PATH", bin <> ":/usr/bin:/bin"}
        )

      {e, log}
    end

    test "cosign gets a case-insensitive, escaped repo identity regexp" do
      root = release!([{"archeto", "payload", nil}, {"archeto.sigstore.json", "{}", nil}])
      {e, log} = with_cosign(root, 0)

      {out, 0} = run(["--version", @tag_name, "--component", "cli"], e)
      assert out =~ "cosign signature OK"
      args = File.read!(log)
      # the default repo is Archeto/archeto; releases cut before the transfer were signed
      # by Wardmast/wardmast's workflow, so cosign must accept that identity too
      assert args =~ "(?i:Archeto/archeto|wardmast/wardmast)"
      assert args =~ "release\\.yml@refs/"
    end

    test "escapes regex metacharacters in ARCHETO_REPO" do
      root = release!([{"archeto", "payload", nil}, {"archeto.sigstore.json", "{}", nil}])
      {e, log} = with_cosign(root, 0)

      {_out, 0} =
        run(["--version", @tag_name, "--component", "cli"], [{"ARCHETO_REPO", "a.b/c+d"} | e])

      assert File.read!(log) =~ "(?i:a\\.b/c\\+d)"
    end

    test "refuses to install when cosign verification fails" do
      root = release!([{"archeto", "payload", nil}, {"archeto.sigstore.json", "{}", nil}])
      {e, _log} = with_cosign(root, 1)

      {out, status} = run(["--version", @tag_name, "--component", "cli"], e)
      assert status != 0
      assert out =~ "cosign signature verification FAILED"
      refute File.exists?(Path.join(root, "home/.local/bin/archeto"))
    end

    test "a relative --dest yields working absolute archeto and ato symlinks for the server" do
      tar_root = Path.join(System.tmp_dir!(), "wm-tar-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tar_root, "bin"))

      for name <- ~w(archeto-cli ward wm),
          do: File.write!(Path.join(tar_root, "bin/#{name}"), "#!/bin/sh\n")

      on_exit(fn -> File.rm_rf(tar_root) end)
      tgz = Path.join(tar_root, "s.tar.gz")
      {_, 0} = System.cmd("tar", ["-czf", tgz, "-C", tar_root, "bin"])

      root = release!([{"arbiter-v1.2.3-linux.tar.gz", File.read!(tgz), nil}])
      e = env(root, "Linux", "x86_64")

      {out, 0} =
        run(["--version", @tag_name, "--component", "server", "--dest", "./wm"], e,
          cd: Path.join(root, "home")
        )

      assert out =~ "Installed"

      for name <- ~w(archeto ato ward wm) do
        link = Path.join(root, "home/.local/bin/#{name}")
        assert File.exists?(link), name
        assert Path.type(File.read_link!(link)) == :absolute
      end

      # `archeto` and `ato` run the CLI launcher; `ward` and `wm` the deprecation shims.
      for name <- ~w(archeto ato) do
        assert Path.basename(File.read_link!(Path.join(root, "home/.local/bin/#{name}"))) ==
                 "archeto-cli"
      end

      for name <- ~w(ward wm) do
        assert Path.basename(File.read_link!(Path.join(root, "home/.local/bin/#{name}"))) == name
      end
    end

    test "a server release from before the rename links archeto and ato to its bin/ward" do
      tar_root = Path.join(System.tmp_dir!(), "wm-tar-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tar_root, "bin"))
      File.write!(Path.join(tar_root, "bin/ward"), "#!/bin/sh\n")
      on_exit(fn -> File.rm_rf(tar_root) end)
      tgz = Path.join(tar_root, "s.tar.gz")
      {_, 0} = System.cmd("tar", ["-czf", tgz, "-C", tar_root, "bin"])

      root = release!([{"arbiter-v1.2.3-linux.tar.gz", File.read!(tgz), nil}])

      {_out, 0} =
        run(
          ["--version", @tag_name, "--component", "server", "--dest", "./wm"],
          env(root, "Linux", "x86_64"),
          cd: Path.join(root, "home")
        )

      for name <- ~w(archeto ato) do
        assert Path.basename(File.read_link!(Path.join(root, "home/.local/bin/#{name}"))) ==
                 "ward"
      end
    end

    for prefix <- ["arbiter", "wardmast", "archeto"] do
      test "installs a server release that only carries #{prefix}- named assets" do
        tar_root = Path.join(System.tmp_dir!(), "wm-tar-#{System.unique_integer([:positive])}")
        File.mkdir_p!(Path.join(tar_root, "bin"))

        for name <- ~w(archeto-cli ward wm),
            do: File.write!(Path.join(tar_root, "bin/#{name}"), "#!/bin/sh\n")

        on_exit(fn -> File.rm_rf(tar_root) end)
        tgz = Path.join(tar_root, "s.tar.gz")
        {_, 0} = System.cmd("tar", ["-czf", tgz, "-C", tar_root, "bin"])

        root = release!([{"#{unquote(prefix)}-v1.2.3-linux.tar.gz", File.read!(tgz), nil}])
        e = env(root, "Linux", "x86_64")

        {out, 0} =
          run(["--version", @tag_name, "--component", "server", "--dest", "./wm"], e,
            cd: Path.join(root, "home")
          )

        assert out =~ "Installed"
      end
    end

    test "a release that publishes both name sets installs the canonical archeto- tarball" do
      tar_root = Path.join(System.tmp_dir!(), "wm-tar-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tar_root, "bin"))

      for name <- ~w(archeto-cli ward wm),
          do: File.write!(Path.join(tar_root, "bin/#{name}"), "#!/bin/sh\n")

      on_exit(fn -> File.rm_rf(tar_root) end)
      tgz = Path.join(tar_root, "s.tar.gz")
      {_, 0} = System.cmd("tar", ["-czf", tgz, "-C", tar_root, "bin"])
      bytes = File.read!(tgz)

      root =
        release!([
          {"archeto-v1.2.3-linux.tar.gz", bytes, nil},
          {"arbiter-v1.2.3-linux.tar.gz", bytes, nil}
        ])

      {out, 0} =
        run(
          ["--version", @tag_name, "--component", "server", "--dest", "./wm"],
          env(root, "Linux", "x86_64"),
          cd: Path.join(root, "home")
        )

      assert out =~ "Downloading archeto-v1.2.3-linux.tar.gz"
    end

    test "the pre-rename WARDMAST_* variables are still honoured" do
      root = release!([{"archeto", "payload", nil}])

      legacy =
        for {k, v} <- env(root, "Linux", "x86_64") do
          {String.replace(k, "ARCHETO_", "WARDMAST_"), v}
        end

      {out, 0} = run(["--version", @tag_name, "--component", "cli"], legacy)
      assert out =~ "sha256 OK"
    end

    test "the default repo and its docs point at Archeto/archeto" do
      script = File.read!(@script)
      assert script =~ "https://github.com/Archeto/archeto/releases/latest/download/install.sh"
      assert script =~ "${ARCHETO_REPO:-${WARDMAST_REPO:-Archeto/archeto}}"
      refute script =~ ~r{github\.com/wardmast}i
    end

    test "a missing release asset is an error" do
      root = release!([])
      File.mkdir_p!(Path.join(root, @tag_name))

      {out, status} =
        run(["--version", @tag_name, "--component", "cli"], env(root, "Linux", "x86_64"))

      assert status != 0
      assert out =~ "no asset for linux-x86_64/cli"
    end
  end

  describe "install destination (R5 install footprint)" do
    defp server_release! do
      tar_root = Path.join(System.tmp_dir!(), "wm-tar-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tar_root, "bin"))
      File.write!(Path.join(tar_root, "bin/archeto-cli"), "#!/bin/sh\n")
      on_exit(fn -> File.rm_rf(tar_root) end)
      tgz = Path.join(tar_root, "s.tar.gz")
      {_, 0} = System.cmd("tar", ["-czf", tgz, "-C", tar_root, "bin"])
      release!([{"archeto-v1.2.3-linux.tar.gz", File.read!(tgz), nil}])
    end

    defp install_server(root, extra_env \\ []) do
      run(
        ["--version", @tag_name, "--component", "server"],
        extra_env ++ env(root, "Linux", "x86_64")
      )
    end

    test "a fresh host installs into ~/.archeto, the data home Archeto.Env resolves" do
      root = server_release!()
      home = Path.join(root, "home")

      {out, 0} = install_server(root)

      assert File.read_link!(Path.join(home, ".archeto/current")) == "releases/#{@tag_name}"
      refute File.exists?(Path.join(home, ".wardmast"))
      assert out =~ "#{home}/.archeto/archeto.env"
    end

    test "a host the R5 move has not reached keeps installing into ~/.wardmast" do
      root = server_release!()
      home = Path.join(root, "home")
      File.mkdir_p!(Path.join(home, ".wardmast"))
      File.write!(Path.join(home, ".wardmast/wardmast.env"), "WARDMAST_CLOAK_KEY=k\n")

      {out, 0} = install_server(root)

      assert File.read_link!(Path.join(home, ".wardmast/current")) == "releases/#{@tag_name}"
      refute File.exists?(Path.join(home, ".archeto"))
      assert out =~ "#{home}/.wardmast/wardmast.env"
    end

    test "an existing ~/.archeto wins over a leftover ~/.wardmast (the link the move leaves)" do
      root = server_release!()
      home = Path.join(root, "home")
      File.mkdir_p!(Path.join(home, ".archeto"))
      :ok = File.ln_s(".archeto", Path.join(home, ".wardmast"))

      {_out, 0} = install_server(root)

      assert File.read_link!(Path.join(home, ".archeto/current")) == "releases/#{@tag_name}"
    end

    for var <- ["ARCHETO_INSTALL_DEST", "WARDMAST_INSTALL_DEST"] do
      test "#{var} names the destination" do
        root = server_release!()
        dest = Path.join(root, "elsewhere")

        {_out, 0} = install_server(root, [{unquote(var), dest}])

        assert File.read_link!(Path.join(dest, "current")) == "releases/#{@tag_name}"
        refute File.exists?(Path.join(root, "home/.archeto"))
      end
    end

    test "ARCHETO_INSTALL_DEST wins over WARDMAST_INSTALL_DEST" do
      root = server_release!()
      new = Path.join(root, "new")
      old = Path.join(root, "old")

      {_out, 0} =
        install_server(root, [{"ARCHETO_INSTALL_DEST", new}, {"WARDMAST_INSTALL_DEST", old}])

      assert File.exists?(Path.join(new, "current"))
      refute File.exists?(old)
    end
  end
end
