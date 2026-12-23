defmodule Archeto.Worker.OfflineCommandPodmanTest do
  @moduledoc """
  bd-766yji: `OfflineCommand`'s podman backend in a REAL rootless container:
  no network, nothing of the server's, a read-only tree with a writable
  `_build`, and a time limit that leaves no container. `OfflineCommandTest`
  asserts the argv; only this shows that podman enforces it.

  Opt-in (`@moduletag :podman`): needs a ready rootless podman and the local
  `docker.io/library/debian:12` image:

      cd apps/archeto && mix test --include podman test/archeto/worker/offline_command_podman_test.exs

  What it would leak are stand-ins planted here, never a real credential.
  """
  use ExUnit.Case, async: false

  alias Archeto.Test.OfflineFakes
  alias Archeto.Worker.OfflineCommand

  @moduletag :podman
  @moduletag timeout: 600_000

  @image "docker.io/library/debian:12"
  @token "planted-offline-token"

  setup do
    previous = Application.fetch_env(:archeto, :worker_container_available)
    Application.delete_env(:archeto, :worker_container_available)
    Archeto.Worker.Container.reset()
    System.put_env("ARB_OFFLINE_TEST_TOKEN", @token)

    uniq = "#{System.pid()}-#{System.unique_integer([:positive])}"
    base = Path.join(Archeto.Config.Paths.scratch_root(), "offline-podman-#{uniq}")
    File.mkdir_p!(base)
    checkout = OfflineFakes.repo!(Path.join(base, "checkout"), %{"lib/a.ex" => "a\n"})
    marker = Path.join(base, "host-only-marker")
    File.write!(marker, @token)

    on_exit(fn ->
      with {:ok, v} <- previous,
           do: Application.put_env(:archeto, :worker_container_available, v)

      Archeto.Worker.Container.reset()
      System.delete_env("ARB_OFFLINE_TEST_TOKEN")
      File.rm_rf!(base)
    end)

    %{checkout: checkout, marker: marker}
  end

  defp run(checkout, command, timeout_s \\ 60) do
    OfflineCommand.run(
      %{checkout: checkout, command: command, timeout_s: timeout_s, placement: :podman},
      image: @image,
      deps_cache: false
    )
  end

  defp containers do
    {out, 0} = System.cmd("podman", ["ps", "-a", "--format", "{{.Names}}"])
    out |> String.split("\n", trim: true) |> Enum.filter(&String.starts_with?(&1, "arb-offline-"))
  end

  test "no network: loopback is the only interface and a connection fails", ctx do
    command = """
    echo "IFACES=$(tail -n +3 /proc/net/dev | cut -d: -f1 | tr -d ' ' | tr '\\n' ',')"
    bash -c 'exec 3<>/dev/tcp/1.1.1.1/53' 2>/dev/null && echo CONNECTED || echo REFUSED
    """

    assert {:ok, %{exit_status: 0, output: output}} = run(ctx.checkout, command)
    assert output =~ "IFACES=lo,\n"
    assert output =~ "REFUSED"
    refute output =~ "CONNECTED"
  end

  test "the server's environment and files are not there", ctx do
    command = "env; test -e '#{ctx.marker}' && echo MARKER_VISIBLE || echo MARKER_ABSENT"

    assert {:ok, %{exit_status: 0, output: output}} = run(ctx.checkout, command)
    refute output =~ @token
    assert output =~ "MARKER_ABSENT"
  end

  test "untracked secrets in the checkout cannot be read", ctx do
    secrets = ~w(.mcp.json .env .env.local .arbiter/mcp.json .claude/settings.local.json)

    for rel <- secrets do
      path = Path.join(ctx.checkout, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, @token)
    end

    url = "https://user:#{@token}@example.invalid/r.git"
    OfflineFakes.git!(ctx.checkout, ["config", "remote.origin.url", url])
    OfflineFakes.git!(ctx.checkout, ["config", "http.extraheader", "AUTHORIZATION: #{@token}"])

    command = "cat #{Enum.join(secrets, " ")} .git/config 2>&1; echo READ_DONE"

    assert {:ok, %{exit_status: 0, output: output}} = run(ctx.checkout, command)
    # `.git/config` itself was read, so the refute below is about its content.
    assert output =~ "example.invalid"
    assert output =~ "READ_DONE"
    refute output =~ @token

    for rel <- secrets, do: assert(File.read!(Path.join(ctx.checkout, rel)) == @token)
  end

  # Absence only: a stand-in cannot be planted in the operator's real home.
  test "no SSH, AWS or kube credentials, in the container's home or the server's", ctx do
    command = """
    for home in "$HOME" '#{System.user_home!()}' /root; do
      for dir in .ssh .aws .kube; do
        [ -n "$(ls -A "$home/$dir" 2>/dev/null)" ] && echo "FOUND $home/$dir"
      done
    done
    echo LOOKED
    """

    assert {:ok, %{exit_status: 0, output: output}} = run(ctx.checkout, command)
    assert output =~ "LOOKED"
    refute output =~ "FOUND"
  end

  test "the source tree is read-only and _build is writable", ctx do
    command = """
    touch lib/new 2>/dev/null && echo SRC_WRITTEN || echo SRC_READ_ONLY
    touch .git/new 2>/dev/null && echo GIT_WRITTEN || echo GIT_READ_ONLY
    touch _build/ok && echo BUILD_WRITTEN
    """

    assert {:ok, %{exit_status: 0, output: output}} = run(ctx.checkout, command)
    assert output =~ "SRC_READ_ONLY"
    assert output =~ "GIT_READ_ONLY"
    assert output =~ "BUILD_WRITTEN"
    refute File.exists?(Path.join(ctx.checkout, "lib/new"))
    assert File.exists?(Path.join(ctx.checkout, "_build/ok"))
  end

  test "a command over its limit is stopped and no container is left", ctx do
    before = containers()

    assert {:ok, %{timed_out?: true}} = run(ctx.checkout, "sleep 300 & sleep 300", 3)
    assert containers() -- before == []
  end
end
