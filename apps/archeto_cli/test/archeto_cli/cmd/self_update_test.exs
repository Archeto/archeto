defmodule ArchetoCli.Cmd.SelfUpdateTest do
  # async: false — mutates global env (ARB_INSTALL_BIN, ARB_RELEASE_REPO, GITHUB_TOKEN).
  use ArchetoCli.CliCase, async: false

  alias ArchetoCli.Cmd.SelfUpdate

  @repo "acme/arbiter"
  @vsn "v0.2.0"

  setup do
    tmp =
      Path.join(System.tmp_dir!(), "archeto-self-update-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)
    install_path = Path.join(tmp, "archeto")

    System.put_env("WARDMAST_INSTALL_BIN", install_path)
    System.delete_env("ARB_INSTALL_BIN")
    System.put_env("ARB_RELEASE_REPO", @repo)
    System.delete_env("GITHUB_TOKEN")
    System.delete_env("ARB_GITHUB_API")

    # The suite runs from mix: stand in for the CLI installed at the install path.
    Process.put(:arb_running_script_override, install_path)

    on_exit(fn ->
      System.delete_env("WARDMAST_INSTALL_BIN")
      System.delete_env("ARB_INSTALL_BIN")
      System.delete_env("ARB_RELEASE_REPO")
      File.rm_rf(tmp)
    end)

    {:ok, tmp: tmp, install_path: install_path}
  end

  # ---- fixtures -----------------------------------------------------------

  defp sha256_hex(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp release_json(tag) do
    %{
      "tag_name" => tag,
      "assets" => [
        %{"name" => "archeto", "browser_download_url" => "https://dl.test/dl/#{tag}/archeto"},
        %{
          "name" => "archeto.sha256",
          "browser_download_url" => "https://dl.test/dl/#{tag}/archeto.sha256"
        }
      ]
    }
  end

  defp stub_release(tag, cli_bytes, sha_text, opts \\ []) do
    latest? = Keyword.get(opts, :latest, true)

    api_path =
      if latest?,
        do: "/repos/#{@repo}/releases/latest",
        else: "/repos/#{@repo}/releases/tags/#{tag}"

    stub_routes([
      {{"get", api_path}, {release_json(tag), 200}},
      {{"get", "/dl/#{tag}/archeto"},
       fn conn ->
         conn
         |> Plug.Conn.put_resp_content_type("application/octet-stream")
         |> Plug.Conn.send_resp(200, cli_bytes)
       end},
      {{"get", "/dl/#{tag}/archeto.sha256"},
       fn conn ->
         conn
         |> Plug.Conn.put_resp_content_type("text/plain")
         |> Plug.Conn.send_resp(200, sha_text)
       end}
    ])
  end

  # ---- happy path ---------------------------------------------------------

  describe "self-update (happy path)" do
    test "downloads, verifies checksum, installs `archeto`, the `ato` symlink, and the `ward`/`wm`/`arb` shims",
         %{
           tmp: tmp,
           install_path: install_path
         } do
      cli_bytes = "#!/usr/bin/env escript\n% fake archeto #{@vsn}\n"
      sha = "#{sha256_hex(cli_bytes)}  archeto\n"
      stub_release(@vsn, cli_bytes, sha)

      # Install a fake old binary first so we can confirm backup.
      File.write!(install_path, "old archeto binary")

      {out, _err, code} = capture(fn -> SelfUpdate.run([]) end)

      assert code == 0
      assert out =~ "Updated archeto to #{@vsn}"
      assert out =~ install_path

      # The new binary was installed.
      assert File.read!(install_path) == cli_bytes

      # The old binary was backed up.
      assert File.read!(install_path <> ".bak") == "old archeto binary"

      # The new binary is executable.
      %File.Stat{mode: mode} = File.stat!(install_path)
      assert Bitwise.band(mode, 0o111) != 0

      # `ato` is the short alias: a symlink to `archeto`, behaving identically.
      assert {:ok, "archeto"} = File.read_link(Path.join(tmp, "ato"))

      # `ward`, `wm` and `arb` are deprecation shims: executable shell scripts.
      for legacy <- ~w(ward wm arb) do
        path = Path.join(tmp, legacy)
        assert File.regular?(path), "#{legacy} is not a regular file"
        assert File.read!(path) =~ "#!/bin/sh"
        %File.Stat{mode: mode} = File.stat!(path)
        assert Bitwise.band(mode, 0o111) != 0
      end
    end

    test "`ward` and `wm` print a one-line deprecation notice and forward argv and the exit code; `arb` and `ato` forward silently",
         %{tmp: tmp, install_path: install_path} do
      # Install a fake `archeto` script that echoes its argv to stdout and exits with $FAKE_EXIT.
      fake_cli = """
      #!/bin/sh
      printf 'args:%s\\n' "$*"
      exit "${FAKE_EXIT:-0}"
      """

      sha = "#{sha256_hex(fake_cli)}  archeto\n"
      stub_release(@vsn, fake_cli, sha)

      {_out, _err, 0} = capture(fn -> SelfUpdate.run([]) end)
      assert File.exists?(install_path)

      # Split stdout and stderr by redirecting stderr to a temp file.
      err_file = Path.join(tmp, "stderr.txt")

      for legacy <- ~w(ward wm arb) do
        path = Path.join(tmp, legacy)

        {stdout, 0} =
          System.cmd(
            "sh",
            ["-c", ~s("#{path}" ticket show "bd-123" --json 2>"#{err_file}")],
            env: [{"FAKE_EXIT", "0"}]
          )

        stderr = File.read!(err_file)
        assert stdout == "args:ticket show bd-123 --json\n"

        if legacy == "arb" do
          # `arb` is the frozen worker-contract binary: no notice, output unchanged.
          assert stderr == ""
        else
          assert stderr =~ "`#{legacy}` is deprecated", legacy
          assert stderr =~ "use `archeto` (or `ato`)", legacy
          assert length(String.split(String.trim(stderr), "\n")) == 1
        end

        # Non-zero exit code is forwarded verbatim.
        {stdout_42, 42} =
          System.cmd("sh", ["-c", ~s("#{path}" --bogus 2>"#{err_file}")],
            env: [{"FAKE_EXIT", "42"}]
          )

        assert stdout_42 == "args:--bogus\n"
      end

      # `ato` symlink forwards argv/exit code with NO deprecation notice on stderr.
      ato_path = Path.join(tmp, "ato")

      {ato_stdout, 0} =
        System.cmd("sh", ["-c", ~s("#{ato_path}" ticket list 2>"#{err_file}")],
          env: [{"FAKE_EXIT", "0"}]
        )

      assert ato_stdout == "args:ticket list\n"
      assert File.read!(err_file) == ""

      {_, 7} =
        System.cmd("sh", ["-c", ~s("#{ato_path}" x 2>/dev/null)], env: [{"FAKE_EXIT", "7"}])
    end

    test "a release that only publishes the legacy `ward` asset still installs", %{
      tmp: tmp,
      install_path: install_path
    } do
      bytes = "#!/usr/bin/env escript\n% legacy ward #{@vsn}\n"

      stub_routes([
        {{"get", "/repos/#{@repo}/releases/latest"},
         {%{
            "tag_name" => @vsn,
            "assets" => [
              %{"name" => "ward", "browser_download_url" => "https://dl.test/dl/ward"},
              %{
                "name" => "ward.sha256",
                "browser_download_url" => "https://dl.test/dl/ward.sha256"
              }
            ]
          }, 200}},
        {{"get", "/dl/ward"}, fn conn -> Plug.Conn.send_resp(conn, 200, bytes) end},
        {{"get", "/dl/ward.sha256"},
         fn conn -> Plug.Conn.send_resp(conn, 200, "#{sha256_hex(bytes)}  ward\n") end}
      ])

      {_out, _err, 0} = capture(fn -> SelfUpdate.run([]) end)

      assert File.read!(install_path) == bytes
      assert {:ok, "archeto"} = File.read_link(Path.join(tmp, "ato"))
    end

    test "the default install path is ~/.local/bin/archeto, and a legacy basename maps onto it" do
      System.delete_env("WARDMAST_INSTALL_BIN")
      assert SelfUpdate.install_path() == Path.join(System.user_home!(), ".local/bin/archeto")

      for legacy <- ~w(ward wm arb ato) do
        System.put_env("WARDMAST_INSTALL_BIN", "/opt/bin/#{legacy}")
        assert SelfUpdate.install_path() == "/opt/bin/archeto"
      end
    end

    test "--json emits a single object describing the update", %{install_path: install_path} do
      arb_bytes = "#!/usr/bin/env escript\n% fake arb #{@vsn}\n"
      sha = "#{sha256_hex(arb_bytes)}  arb\n"
      stub_release(@vsn, arb_bytes, sha)
      File.write!(install_path, "old")

      {out, _err, code} = capture(fn -> SelfUpdate.run(["--json"]) end)

      assert code == 0
      assert {:ok, payload} = Jason.decode(String.trim(out))
      assert payload["version"] == @vsn
      assert payload["updated"] == true
      assert payload["already_current"] == false
      assert payload["ok"] == true
    end

    test "--version targets a specific tag via the tags endpoint", %{install_path: install_path} do
      tag = "v0.1.5"
      cli_bytes = "#!/usr/bin/env escript\n% fake archeto #{tag}\n"
      sha = "#{sha256_hex(cli_bytes)}  archeto\n"
      stub_release(tag, cli_bytes, sha, latest: false)
      File.write!(install_path, "old")

      {out, _err, code} = capture(fn -> SelfUpdate.run(["--version", tag]) end)

      assert code == 0
      assert out =~ "Updated archeto to #{tag}"
    end

    test "creates the install directory if absent" do
      new_dir =
        Path.join(System.tmp_dir!(), "archeto-newdir-#{System.unique_integer([:positive])}")

      new_path = Path.join(new_dir, "archeto")
      System.put_env("WARDMAST_INSTALL_BIN", new_path)
      Process.put(:arb_running_script_override, new_path)

      on_exit(fn ->
        System.delete_env("WARDMAST_INSTALL_BIN")
        File.rm_rf(new_dir)
      end)

      cli_bytes = "fake archeto"
      sha = "#{sha256_hex(cli_bytes)}  archeto\n"
      stub_release(@vsn, cli_bytes, sha)

      {_out, _err, code} = capture(fn -> SelfUpdate.run([]) end)

      assert code == 0
      assert File.exists?(new_path)
      assert {:ok, "archeto"} = File.read_link(Path.join(new_dir, "ato"))
      assert File.regular?(Path.join(new_dir, "ward"))
      assert File.exists?(Path.join(new_dir, "arb"))
    end
  end

  # ---- already-current no-op ----------------------------------------------

  describe "already-current no-op" do
    test "skips download when already on the target version" do
      # The running CLI's version is ArchetoCli.Version.app_version().
      # We need to make the release tag match that version.
      current = ArchetoCli.Version.app_version()
      tag = "v#{current}"

      cli_bytes = "fake archeto"
      sha = "#{sha256_hex(cli_bytes)}  archeto\n"
      stub_release(tag, cli_bytes, sha)

      {out, _err, code} = capture(fn -> SelfUpdate.run([]) end)

      assert code == 0
      assert out =~ "Already on #{tag}"
    end

    test "--force reinstalls even when already on the target version", %{
      install_path: install_path
    } do
      current = ArchetoCli.Version.app_version()
      tag = "v#{current}"
      cli_bytes = "new archeto bytes"
      sha = "#{sha256_hex(cli_bytes)}  archeto\n"
      stub_release(tag, cli_bytes, sha)
      File.write!(install_path, "old bytes")

      {out, _err, code} = capture(fn -> SelfUpdate.run(["--force"]) end)

      assert code == 0
      assert out =~ "Updated archeto to #{tag}"
      assert File.read!(install_path) == cli_bytes
    end
  end

  # ---- checksum verification ----------------------------------------------

  describe "checksum verification" do
    test "aborts on sha256 mismatch before writing anything", %{install_path: install_path} do
      cli_bytes = "fake archeto"
      bad_sha = "#{String.duplicate("0", 64)}  archeto\n"
      stub_release(@vsn, cli_bytes, bad_sha)
      File.write!(install_path, "original")

      {_out, err, code} = capture(fn -> SelfUpdate.run([]) end)

      assert code == 1
      assert err =~ "checksum mismatch"

      # Original binary is untouched.
      assert File.read!(install_path) == "original"
    end
  end

  # ---- configuration errors -----------------------------------------------

  describe "configuration errors" do
    test "no resolvable release repo aborts with a hint" do
      System.delete_env("ARB_RELEASE_REPO")
      Process.put(:bd2_build_release_repo, false)

      {_out, err, code} = capture(fn -> SelfUpdate.run([]) end)

      assert code == 1
      assert err =~ "ARB_RELEASE_REPO"
    end

    test "no matching release (404) aborts" do
      stub_routes([
        {{"get", "/repos/#{@repo}/releases/latest"}, {%{"message" => "Not Found"}, 404}}
      ])

      {_out, err, code} = capture(fn -> SelfUpdate.run([]) end)

      assert code == 1
      assert err =~ "no latest release found"
    end

    test "release with no `archeto` or legacy asset aborts" do
      no_cli_release = %{
        "tag_name" => @vsn,
        "assets" => [
          %{"name" => "arbiter-#{@vsn}-linux.tar.gz", "browser_download_url" => "https://x/x.tgz"}
        ]
      }

      stub_routes([
        {{"get", "/repos/#{@repo}/releases/latest"}, {no_cli_release, 200}}
      ])

      {_out, err, code} = capture(fn -> SelfUpdate.run([]) end)

      assert code == 1
      assert err =~ "no asset named `archeto`"
    end

    test "release with no `archeto.sha256` asset aborts" do
      no_sha_release = %{
        "tag_name" => @vsn,
        "assets" => [
          %{"name" => "archeto", "browser_download_url" => "https://x/archeto"}
        ]
      }

      stub_routes([
        {{"get", "/repos/#{@repo}/releases/latest"}, {no_sha_release, 200}}
      ])

      {_out, err, code} = capture(fn -> SelfUpdate.run([]) end)

      assert code == 1
      assert err =~ "archeto.sha256"
    end
  end

  describe "install_links when a legacy name is the running escript" do
    # An old `ward`/`wm`/`arb` escript running `self-update` must not have its
    # own file replaced mid-run (#1433): an escript lazily loads modules from
    # itself, so the next load would read shell text and abort the VM.
    for running <- ~w(ward arb) do
      test "defers the `#{running}` shim until flush_pending_shim/0", %{
        tmp: tmp,
        install_path: cli
      } do
        running = unquote(running)
        path = Path.join(tmp, running)
        File.write!(path, "ORIGINAL ESCRIPT")
        Process.put(:arb_running_script_override, path)
        on_exit(fn -> Process.delete(:arb_running_script_override) end)

        assert :ok = SelfUpdate.install_links(cli)
        # The running file is untouched until the caller is done.
        assert File.read!(path) == "ORIGINAL ESCRIPT"
        assert File.exists?(path <> ".new")

        # The other legacy names do not wait.
        for other <- ~w(ward wm arb) -- [running] do
          assert File.read!(Path.join(tmp, other)) =~ "#!/bin/sh"
        end

        assert :ok = SelfUpdate.flush_pending_shim()
        assert File.read!(path) =~ "#!/bin/sh"
        refute File.exists?(path <> ".new")
        assert :ok = SelfUpdate.flush_pending_shim()
      end
    end

    test "`wm` as a symlink to the running old `ward` escript is deferred too", %{
      tmp: tmp,
      install_path: cli
    } do
      ward = Path.join(tmp, "ward")
      File.write!(ward, "ORIGINAL ESCRIPT")
      File.ln_s!("ward", Path.join(tmp, "wm"))
      Process.put(:arb_running_script_override, Path.join(tmp, "wm"))
      on_exit(fn -> Process.delete(:arb_running_script_override) end)

      assert :ok = SelfUpdate.install_links(cli)
      assert File.read!(ward) == "ORIGINAL ESCRIPT"

      assert :ok = SelfUpdate.flush_pending_shim()
      assert File.read!(ward) =~ "#!/bin/sh"
      assert File.read!(Path.join(tmp, "wm")) =~ "#!/bin/sh"
    end

    test "`self-update` run from an old `ward` installs the shims before returning", %{
      tmp: tmp,
      install_path: cli
    } do
      ward = Path.join(tmp, "ward")
      File.write!(ward, "ORIGINAL ESCRIPT")
      Process.put(:arb_running_script_override, ward)
      on_exit(fn -> Process.delete(:arb_running_script_override) end)

      cli_bytes = "#!/usr/bin/env escript\n% fake archeto #{@vsn}\n"
      stub_release(@vsn, cli_bytes, "#{sha256_hex(cli_bytes)}  archeto\n")

      {_out, _err, 0} = capture(fn -> SelfUpdate.run([]) end)

      assert File.read!(cli) == cli_bytes
      assert File.read!(ward) =~ "#!/bin/sh"
      refute File.exists?(ward <> ".new")
    end

    test "detects the running script through a symlinked directory", %{tmp: tmp} do
      real = Path.join(tmp, "real")
      File.mkdir_p!(real)
      File.write!(Path.join(real, "ward"), "ORIGINAL ESCRIPT")
      File.ln_s!(real, Path.join(tmp, "linkdir"))
      # Running via the symlinked dir; install target resolves via the real dir.
      Process.put(:arb_running_script_override, Path.join([tmp, "linkdir", "ward"]))
      on_exit(fn -> Process.delete(:arb_running_script_override) end)

      assert :ok = SelfUpdate.install_links(Path.join(real, "archeto"))
      assert File.read!(Path.join(real, "ward")) == "ORIGINAL ESCRIPT"
      assert File.exists?(Path.join(real, "ward.new"))
    end

    test "writes the shims immediately when no legacy name is the running script", %{
      tmp: tmp,
      install_path: cli
    } do
      Process.put(:arb_running_script_override, Path.join(tmp, "other"))
      on_exit(fn -> Process.delete(:arb_running_script_override) end)

      assert :ok = SelfUpdate.install_links(cli)

      for legacy <- ~w(ward wm arb), do: assert(File.read!(Path.join(tmp, legacy)) =~ "#!/bin/sh")

      assert :ok = SelfUpdate.flush_pending_shim()
    end
  end

  describe "bootstrap_from_legacy/1 (upgrade across R3 via a pre-R3 CLI)" do
    setup do
      path = System.get_env("PATH")
      System.put_env("PATH", "/nonexistent-archeto-bin")
      on_exit(fn -> System.put_env("PATH", path) end)
      :ok
    end

    test "installs archeto, ato and the shims beside a lone `ward`", %{tmp: tmp} do
      ward = Path.join(tmp, "ward")
      File.write!(ward, "NEW ESCRIPT BYTES")
      File.ln_s("ward", Path.join(tmp, "wm"))
      Process.put(:arb_running_script_override, ward)
      on_exit(fn -> Process.delete(:arb_running_script_override) end)

      assert {:installed, target} = SelfUpdate.bootstrap_from_legacy(ward)
      assert target == Path.join(tmp, "archeto")
      assert File.read!(target) == "NEW ESCRIPT BYTES"
      assert {:ok, "archeto"} = File.read_link(Path.join(tmp, "ato"))
      assert File.read!(Path.join(tmp, "arb")) =~ "#!/bin/sh"
      # The running `ward` is swapped for its shim only after the run.
      assert File.read!(ward) == "NEW ESCRIPT BYTES"
      assert :ok = SelfUpdate.flush_pending_shim()
      assert File.read!(ward) =~ "#!/bin/sh"
    end

    test "does nothing when archeto is already beside it", %{tmp: tmp} do
      ward = Path.join(tmp, "ward")
      File.write!(ward, "W")
      File.write!(Path.join(tmp, "archeto"), "A")

      assert :present = SelfUpdate.bootstrap_from_legacy(ward)
      assert File.read!(Path.join(tmp, "archeto")) == "A"
      refute File.exists?(Path.join(tmp, "ato"))
    end

    test "ignores non-legacy names" do
      assert :not_legacy = SelfUpdate.bootstrap_from_legacy("/x/archeto")
      assert :not_legacy = SelfUpdate.bootstrap_from_legacy("/x/arb")
      assert :not_legacy = SelfUpdate.bootstrap_from_legacy(nil)
    end

    test "returns an error when the directory is unwritable" do
      assert {:error, _} = SelfUpdate.bootstrap_from_legacy("/nonexistent-dir/ward")
    end

    test "missing_cli_notice says how to install archeto instead of just pointing at it" do
      notice = SelfUpdate.missing_cli_notice("ward")
      assert notice =~ "not installed"
      # rename:keep: legacy command name under test
      assert notice =~ "ward install"
      assert notice =~ "release asset"
    end
  end
end
