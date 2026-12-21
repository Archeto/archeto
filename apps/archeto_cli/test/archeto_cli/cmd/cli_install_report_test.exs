defmodule ArchetoCli.Cmd.CliInstallReportTest do
  # What `doctor` and `version` say about the installed CLI and its copies.
  use ArchetoCli.CliCase, async: true

  alias ArchetoCli.Cmd.Doctor.{Checks, CliInstall}
  alias ArchetoCli.Cmd.Version
  alias ArchetoCli.InstallKind

  setup do
    tmp = Path.join(System.tmp_dir!(), "cli-report-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    tmp = InstallKind.realpath(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok,
     local: executable!(Path.join(tmp, "local/bin/archeto")),
     brew: executable!(Path.join(tmp, "brew/Cellar/archeto/0.1.0/bin/archeto"))}
  end

  defp executable!(path) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, 0o755)
    path
  end

  defp on_path(copies),
    do: Process.put(:arb_path_override, Enum.map_join(copies, ":", &Path.dirname/1))

  describe "doctor" do
    test "lists the check among the core ones" do
      assert "cli_install" in Checks.ids()
    end

    test "is n/a when no `archeto` is on PATH" do
      assert %{status: :na} = CliInstall.check()
    end

    test "is ok with one copy, naming how it was installed", %{brew: brew} do
      on_path([brew])

      assert %{status: :ok, detail: detail} = CliInstall.check()
      assert detail =~ "#{brew} (homebrew)"
    end

    test "warns when a second copy shadows the Homebrew one", %{local: local, brew: brew} do
      on_path([local, brew])

      assert %{status: :warn, detail: detail, hint: hint} = CliInstall.check()
      assert detail =~ "2 copies"
      assert detail =~ "`archeto` runs #{local}"
      assert hint =~ "remove #{local}"
      assert hint =~ "homebrew"
    end

    test "warns about two copies when the package-managed one runs", %{local: local, brew: brew} do
      on_path([brew, local])

      assert %{status: :warn, detail: detail, hint: hint} = CliInstall.check()
      assert detail =~ "`archeto` runs #{brew}"
      assert hint =~ "remove #{local}"
    end
  end

  describe "version" do
    setup do
      stub_transport_error(:get, "/api/version", :econnrefused)
      :ok
    end

    test "names the install kind", %{brew: brew} do
      Process.put(:arb_running_script_override, brew)
      on_path([brew])

      {out, _err, 0} = capture(fn -> Version.run([]) end)

      assert out =~ "install:   homebrew (#{brew})"
      refute out =~ "WARNING"
    end

    test "warns about a shadowing copy", %{local: local, brew: brew} do
      on_path([local, brew])

      {out, _err, 0} = capture(fn -> Version.run([]) end)

      assert out =~ "WARNING: 2 copies of `archeto` are on PATH"
    end

    test "--json carries the install kind and every copy", %{local: local, brew: brew} do
      Process.put(:arb_running_script_override, brew)
      on_path([local, brew])

      {out, _err, 0} = capture(fn -> Version.run(["--json"]) end)

      assert %{"cli" => %{"install_kind" => "homebrew", "path_copies" => copies}} =
               Jason.decode!(out)

      assert [%{"path" => ^local}, %{"path" => ^brew, "kind" => "homebrew"}] = copies
    end
  end
end
