defmodule Archeto.MCP.OperatorProofHomeTest do
  # Mutates process env and app env, so it cannot be async.
  use ExUnit.Case, async: false

  alias Archeto.MCP.OperatorProof

  @vars [
    "ARB_HOME",
    "ARCHETO_DATA_HOME",
    "WARDMAST_DATA_HOME",
    "ARB_DATA_HOME",
    "ARBITER_DATA_HOME"
  ]

  # With nothing configured the run dir follows the default data home of the
  # VM's user home (fixed at boot, so not swappable here): `~/.archeto`, or the
  # `~/.wardmast` (`~/.arbiter`) of a host scripts/migrate-to-archeto.sh has not
  # moved yet. archeto_env_data_home_test.exs pins which one each host gets.
  defp default_run_dir, do: Path.join(Archeto.Env.default_data_home(System.user_home!()), "run")

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    saved_app = Application.fetch_env(:archeto, :data_dir)
    Enum.each(@vars, &System.delete_env/1)
    Application.delete_env(:archeto, :data_dir)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      case saved_app do
        {:ok, v} -> Application.put_env(:archeto, :data_dir, v)
        :error -> Application.delete_env(:archeto, :data_dir)
      end
    end)
  end

  test "the fallback run dir lives under WARDMAST_DATA_HOME" do
    System.put_env("WARDMAST_DATA_HOME", "/srv/other-home")
    assert OperatorProof.run_dir() == "/srv/other-home/run"
  end

  test "ARCHETO_DATA_HOME, the spelling the R5 migrate script writes, wins over WARDMAST_DATA_HOME" do
    System.put_env("WARDMAST_DATA_HOME", "/srv/other-home")
    System.put_env("ARCHETO_DATA_HOME", "/srv/archeto-home")
    assert OperatorProof.run_dir() == "/srv/archeto-home/run"
  end

  test "the legacy ARB_DATA_HOME spelling is honoured" do
    System.put_env("ARB_DATA_HOME", "/srv/legacy-home")
    assert OperatorProof.run_dir() == "/srv/legacy-home/run"
  end

  test "ARB_HOME (the checkout) does not move the run dir" do
    System.put_env("ARB_HOME", "/srv/checkout")
    assert OperatorProof.run_dir() == default_run_dir()
  end

  test "an explicit :data_dir wins over WARDMAST_DATA_HOME" do
    System.put_env("WARDMAST_DATA_HOME", "/srv/other-home")
    Application.put_env(:archeto, :data_dir, "/srv/data")
    assert OperatorProof.run_dir() == "/srv/data/run"
  end

  test "without any configured home it is the default data home's run dir (R5: either generation)" do
    run_dir = OperatorProof.run_dir()
    assert run_dir == default_run_dir()
    assert Path.basename(Path.dirname(run_dir)) in ~w(.archeto .wardmast .arbiter)
    assert Path.dirname(Path.dirname(run_dir)) == Path.expand(System.user_home!())
  end
end
