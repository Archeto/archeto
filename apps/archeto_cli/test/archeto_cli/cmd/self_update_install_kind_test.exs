defmodule ArchetoCli.Cmd.SelfUpdateInstallKindTest do
  # async: false — mutates global env (WARDMAST_INSTALL_BIN, ARB_RELEASE_REPO).
  use ArchetoCli.CliCase, async: false

  alias ArchetoCli.Cmd.SelfUpdate
  alias ArchetoCli.InstallKind

  @repo "acme/arbiter"
  @vsn "v0.2.0"
  @bytes "#!/usr/bin/env escript\n% fake archeto v0.2.0\n"

  setup do
    tmp = Path.join(System.tmp_dir!(), "su-kind-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    tmp = InstallKind.realpath(tmp)
    install_dir = Path.join(tmp, "home/.local/bin")
    install_path = Path.join(install_dir, "archeto")

    System.put_env("WARDMAST_INSTALL_BIN", install_path)
    System.put_env("ARB_RELEASE_REPO", @repo)
    System.delete_env("GITHUB_TOKEN")
    System.delete_env("ARB_GITHUB_API")

    on_exit(fn ->
      System.delete_env("WARDMAST_INSTALL_BIN")
      System.delete_env("ARB_RELEASE_REPO")
      File.rm_rf(tmp)
    end)

    parent = self()

    stub_routes([
      {{"get", "/repos/#{@repo}/releases/latest"},
       fn conn ->
         send(parent, :network_called)

         Req.Test.json(conn, %{
           "tag_name" => @vsn,
           "assets" => [
             %{"name" => "archeto", "browser_download_url" => "https://dl.test/dl/archeto"},
             %{
               "name" => "archeto.sha256",
               "browser_download_url" => "https://dl.test/dl/archeto.sha256"
             }
           ]
         })
       end},
      {{"get", "/dl/archeto"}, fn conn -> Plug.Conn.send_resp(conn, 200, @bytes) end},
      {{"get", "/dl/archeto.sha256"},
       fn conn ->
         sha = :crypto.hash(:sha256, @bytes) |> Base.encode16(case: :lower)
         Plug.Conn.send_resp(conn, 200, "#{sha}  archeto\n")
       end}
    ])

    {:ok, tmp: tmp, install_dir: install_dir, install_path: install_path}
  end

  defp executable!(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end

  # A Homebrew install: the formula's copy, linked into the prefix's bin.
  defp brew!(tmp) do
    cellar = executable!(Path.join(tmp, "brew/Cellar/archeto/0.1.0/bin/archeto"), "brewed")
    link = Path.join(tmp, "brew/bin/archeto")
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!("../Cellar/archeto/0.1.0/bin/archeto", link)
    {cellar, link}
  end

  defp running(script), do: Process.put(:arb_running_script_override, script)

  defp on_path(dirs), do: Process.put(:arb_path_override, Enum.join(dirs, ":"))

  defp run(argv), do: capture(fn -> SelfUpdate.run(argv) end)

  describe "a managed install is redirected" do
    test "Homebrew: writes nothing and says `brew upgrade archeto`", %{
      tmp: tmp,
      install_dir: install_dir
    } do
      {cellar, link} = brew!(tmp)
      running(link)

      {out, err, code} = run([])

      assert code == 1
      assert err =~ "installed with Homebrew; run `brew upgrade archeto`"
      assert out == ""
      refute File.exists?(install_dir)
      assert File.read!(cellar) == "brewed"
      refute_receive :network_called
    end

    test "desktop app: writes nothing and names the cask and the app's updater", %{
      tmp: tmp,
      install_dir: install_dir
    } do
      running(
        executable!(
          Path.join(tmp, "Archeto.app/Contents/Resources/release/bin/archeto.escript"),
          "bundled"
        )
      )

      {_out, err, code} = run([])

      assert code == 1
      assert err =~ "app's updater"
      assert err =~ "brew upgrade --cask archeto-desktop"
      refute File.exists?(install_dir)
    end

    test "server release: points at `server deploy --version`", %{
      tmp: tmp,
      install_dir: install_dir
    } do
      executable!(Path.join(tmp, "srv/bin/archeto-cli"), "")
      running(executable!(Path.join(tmp, "srv/bin/archeto.escript"), "released"))

      {_out, err, code} = run(["--version", "v0.9.0"])

      assert code == 1
      assert err =~ "archeto server deploy --version v0.9.0"
      refute File.exists?(install_dir)
    end

    test "unknown: refuses without --force and says where it would write", %{
      tmp: tmp,
      install_path: install_path
    } do
      running(executable!(Path.join(tmp, "elsewhere/archeto"), "old"))

      {_out, err, code} = run([])

      assert code == 1
      assert err =~ "--force"
      assert err =~ install_path
      refute File.exists?(install_path)
    end

    test "--json reports the install kind and the suggested command", %{tmp: tmp} do
      {_cellar, link} = brew!(tmp)
      running(link)

      {out, _err, code} = run(["--json"])

      assert code == 1

      assert %{
               "ok" => false,
               "updated" => false,
               "install_kind" => "homebrew",
               "suggested_command" => "brew upgrade archeto"
             } = Jason.decode!(out)
    end
  end

  describe "the ~/.local/bin install" do
    test "updates as before", %{install_path: install_path} do
      running(executable!(install_path, "old"))

      {out, err, 0} = run([])

      assert File.read!(install_path) == @bytes
      assert out =~ "Updated archeto to #{@vsn}"
      refute err =~ "another copy"
    end

    test "--json carries the install kind", %{install_path: install_path} do
      running(install_path)

      {out, _err, 0} = run(["--json"])

      assert %{
               "updated" => true,
               "install_kind" => "local_bin",
               "suggested_command" => "archeto self-update"
             } = out |> String.split("\n", trim: true) |> List.last() |> Jason.decode!()
    end
  end

  describe "--force" do
    test "downloads despite the redirect and says which copy runs first", %{
      tmp: tmp,
      install_dir: install_dir,
      install_path: install_path
    } do
      {cellar, link} = brew!(tmp)
      running(link)
      on_path([Path.dirname(link), install_dir])

      {_out, err, 0} = run(["--force"])

      assert File.read!(install_path) == @bytes
      assert File.read!(cellar) == "brewed"
      assert err =~ "warning: another copy of archeto"
      assert err =~ "#{link} (homebrew)"
      assert err =~ "`archeto` now runs #{link}"
    end

    test "names the new copy when it shadows the Homebrew one", %{
      tmp: tmp,
      install_dir: install_dir,
      install_path: install_path
    } do
      {_cellar, link} = brew!(tmp)
      running(link)
      on_path([install_dir, Path.dirname(link)])

      {_out, err, 0} = run(["--force"])

      assert err =~ "`archeto` now runs #{install_path}"
      assert err =~ "#{link} (homebrew)"
    end

    test "says when the install directory is not on PATH", %{
      tmp: tmp,
      install_dir: install_dir
    } do
      {_cellar, link} = brew!(tmp)
      running(link)
      on_path([Path.dirname(link)])

      {_out, err, 0} = run(["--force"])

      assert err =~ "#{install_dir} is not on PATH"
    end

    test "does not warn when there is no other copy", %{
      install_dir: install_dir,
      install_path: install_path
    } do
      running(executable!(install_path, "old"))
      on_path([install_dir])

      {_out, err, 0} = run(["--force"])

      refute err =~ "another copy"
    end

    test "--json lists the warning and what runs first", %{tmp: tmp, install_dir: install_dir} do
      {_cellar, link} = brew!(tmp)
      running(link)
      on_path([Path.dirname(link), install_dir])

      {out, _err, 0} = run(["--force", "--json"])

      payload = out |> String.split("\n", trim: true) |> List.last() |> Jason.decode!()
      assert payload["install_kind"] == "homebrew"
      assert payload["suggested_command"] == "brew upgrade archeto"
      assert payload["runs_first"] == link
      assert payload["warning"] =~ "another copy of archeto"
    end
  end

  describe "install_from_release/3 (the `server deploy` CLI update)" do
    test "leaves a Homebrew CLI alone", %{tmp: tmp, install_dir: install_dir} do
      {_cellar, link} = brew!(tmp)
      running(link)

      assert {:ok, %{updated: false, install_kind: "homebrew", skipped: skipped}} =
               SelfUpdate.install_from_release(@repo, %{"assets" => []}, @vsn)

      assert skipped =~ "brew upgrade archeto"
      refute File.exists?(install_dir)
    end
  end
end
