defmodule ArchetoCli.Scripts.ArchetoCliWrapperTest do
  @moduledoc """
  bd-d5mg29: `rel/overlays/bin/archeto-cli` runs the archeto escript on the release's
  bundled erts with no system Erlang. A stub `escript` in a fake release's
  `erts-*/bin` records what the wrapper put in its environment.
  """
  use ExUnit.Case, async: true

  @wrapper Path.expand("../../../../rel/overlays/bin/archeto-cli", __DIR__)
  @moduletag :tmp_dir

  defp fake_release!(dir) do
    root = Path.join(dir, "rel")
    File.mkdir_p!(Path.join(root, "bin"))
    File.mkdir_p!(Path.join(root, "erts-99.0/bin"))
    File.mkdir_p!(Path.join(root, "releases/1.2.3"))
    File.cp!(@wrapper, Path.join(root, "bin/archeto-cli"))
    File.chmod!(Path.join(root, "bin/archeto-cli"), 0o755)
    File.write!(Path.join(root, "releases/1.2.3/start_clean.boot"), "BOOT")
    File.write!(Path.join(root, "releases/start_erl.data"), "99.0 1.2.3\n")
    File.write!(Path.join(root, "bin/archeto.escript"), "ESCRIPT")

    stub = Path.join(root, "erts-99.0/bin/escript")

    File.write!(stub, """
    #!/bin/sh
    echo "ERL_FLAGS=$ERL_FLAGS"
    echo "PATH0=${PATH%%:*}"
    echo "ARGS=$*"
    """)

    File.chmod!(stub, 0o755)
    root
  end

  defp run(root, args, env \\ []) do
    System.cmd(Path.join(root, "bin/archeto-cli"), args,
      env: [{"ERL_FLAGS", nil}] ++ env,
      stderr_to_stdout: true
    )
  end

  test "sets RELEASE_LIB boot var, puts release erts first, runs the sibling escript",
       %{tmp_dir: dir} do
    root = fake_release!(dir)
    {out, 0} = run(root, ["--version"])
    {:ok, real} = {:ok, Path.join(Path.expand(root), "")}
    assert out =~ "-boot_var RELEASE_LIB #{real}/lib"
    assert out =~ "PATH0=#{real}/erts-99.0/bin"
    assert out =~ "ARGS=#{real}/bin/archeto.escript --version"
  end

  test "runs the escript through the `archeto` and `ato` symlinks install.sh creates", %{
    tmp_dir: dir
  } do
    root = fake_release!(dir)
    link_dir = Path.join(dir, "local-bin")
    File.mkdir_p!(link_dir)

    for name <- ~w(archeto ato) do
      File.ln_s!(Path.join(root, "bin/archeto-cli"), Path.join(link_dir, name))

      {out, 0} =
        System.cmd(Path.join(link_dir, name), ["ticket", "list"],
          env: [{"ERL_FLAGS", nil}],
          stderr_to_stdout: true
        )

      assert out =~ "ARGS=#{Path.expand(root)}/bin/archeto.escript ticket list"
      # No deprecation notice: these are the CLI itself.
      refute out =~ "deprecated"
    end
  end

  test "creates bin/no_dot_erlang.boot from start_clean.boot when missing", %{tmp_dir: dir} do
    root = fake_release!(dir)
    {_, 0} = run(root, ["--version"])
    assert File.read!(Path.join(root, "bin/no_dot_erlang.boot")) == "BOOT"
  end

  test "ARCHETO_CLI_ESCRIPT (or the older WARD_ESCRIPT) overrides the escript and existing ERL_FLAGS are kept",
       %{tmp_dir: dir} do
    root = fake_release!(dir)
    other = Path.join(dir, "other.escript")
    File.write!(other, "X")
    {out, 0} = run(root, ["x"], [{"ARCHETO_CLI_ESCRIPT", other}, {"ERL_FLAGS", "+fnu"}])
    assert out =~ "ERL_FLAGS=+fnu -boot_var RELEASE_LIB"
    assert out =~ "ARGS=#{other} x"

    {out, 0} = run(root, ["y"], [{"WARD_ESCRIPT", other}])
    assert out =~ "ARGS=#{other} y"
  end

  test "fails clearly when no escript is found", %{tmp_dir: dir} do
    root = fake_release!(dir)
    File.rm!(Path.join(root, "bin/archeto.escript"))
    {out, status} = run(root, [])
    assert status != 0
    assert out =~ "ARCHETO_CLI_ESCRIPT"
  end

  test "WARDMAST_FIPS=1 fails fast on a non-FIPS release and configures OpenSSL on a FIPS one", %{
    tmp_dir: dir
  } do
    root = fake_release!(dir)
    {out, status} = run(root, ["--version"], [{"WARDMAST_FIPS", "1"}])
    assert status != 0
    assert out =~ "WARDMAST_FIPS=1 requested"

    File.mkdir_p!(Path.join(root, "openssl/ossl-modules"))
    File.write!(Path.join(root, "openssl/openssl.cnf"), "openssl_conf = openssl_init\n")
    File.write!(Path.join(root, "openssl/ossl-modules/fips.so"), "FIPS")

    {out, 0} = run(root, ["--version"], [{"WARDMAST_FIPS", "1"}])
    assert out =~ "-crypto fips_mode true"
  end
end
