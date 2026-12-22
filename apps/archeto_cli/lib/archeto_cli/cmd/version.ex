defmodule ArchetoCli.Cmd.Version do
  @moduledoc """
  `archeto version` — report CLI escript and server versions side by side.

  Prints the CLI escript's embedded {version, sha, built-at} and queries the
  server's {version, sha, built-at, booted-at}. A SHA mismatch between CLI
  and server is flagged loudly. The CLI half always prints even when the
  server is unreachable. It also names how the CLI was installed
  (`ArchetoCli.InstallKind`) and warns when more than one `archeto` is on PATH.
  """

  alias ArchetoCli.{ArgParser, Client, InstallKind, Output}

  def run(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      {_opts, _rest, mode} = ArgParser.parse(argv, command: "archeto version", switches: [])
      cli_info = Map.merge(cli_version(), install_info())
      server_result = fetch_server_version()

      case mode do
        :json -> emit_json(cli_info, server_result)
        :text -> emit_text(cli_info, server_result)
      end
    end
  end

  defp cli_version do
    %{
      version: ArchetoCli.Version.app_version(),
      sha: ArchetoCli.Version.git_sha(),
      built_at: ArchetoCli.Version.built_at()
    }
  end

  # How this CLI was installed, and every `archeto` on PATH (first one runs).
  defp install_info do
    %{kind: kind, path: path} = InstallKind.detect()
    %{install_kind: kind, path: path, path_copies: InstallKind.path_copies()}
  end

  defp fetch_server_version do
    case Client.get("/api/version") do
      {:ok, body} -> {:ok, body}
      {:error, %Client.Error{kind: :connection_refused}} -> {:error, :unreachable}
      {:error, %Client.Error{} = err} -> {:error, err.message}
    end
  end

  defp emit_text(cli, server_result) do
    IO.puts("CLI escript")
    IO.puts("  version:   #{cli.version}")
    IO.puts("  sha:       #{cli.sha}")
    IO.puts("  built-at:  #{cli.built_at}")
    print_install(cli)
    IO.puts("")

    case server_result do
      {:ok, server} ->
        IO.puts("Server")
        IO.puts("  version:   #{server["version"]}")
        IO.puts("  sha:       #{server["sha"]}")
        IO.puts("  built-at:  #{server["built_at"]}")
        IO.puts("  booted-at: #{server["booted_at"]}")
        print_update(server["update"])

        if sha_mismatch?(cli.sha, server["sha"]) do
          IO.puts("")

          IO.puts(
            "WARNING: CLI and server are on different builds — rebuild the escript and/or redeploy the server"
          )
        end

      {:error, :unreachable} ->
        IO.puts("Server")
        IO.puts("  (unreachable — start the server to compare versions)")

      {:error, msg} ->
        IO.puts("Server")
        IO.puts("  (error: #{msg})")
    end
  end

  defp print_install(%{install_kind: kind, path: path, path_copies: copies}) do
    IO.puts("  install:   #{kind}" <> if(path, do: " (#{path})", else: ""))

    if warning = InstallKind.shadowing_warning(copies) do
      IO.puts("")
      IO.puts("WARNING: #{warning}")
    end
  end

  defp print_update(%{"update_available" => true} = update) do
    IO.puts("")
    IO.puts("UPDATE AVAILABLE: #{update["latest"]}")
    if update["release_url"], do: IO.puts("  release notes: #{update["release_url"]}")
    IO.puts("  deploy with:   archeto server deploy")
  end

  defp print_update(%{"error" => err}) when is_binary(err) do
    IO.puts("  update check: failed (#{err})")
  end

  defp print_update(_), do: :ok

  defp emit_json(cli, server_result) do
    {server_data, mismatch} =
      case server_result do
        {:ok, server} ->
          {server, sha_mismatch?(cli.sha, server["sha"])}

        {:error, :unreachable} ->
          {%{"status" => "unreachable"}, nil}

        {:error, msg} ->
          {%{"status" => "error", "message" => msg}, nil}
      end

    IO.puts(
      Jason.encode!(%{
        cli: cli,
        server: server_data,
        sha_mismatch: mismatch
      })
    )
  end

  # Strip dirty flag (`*`) before comparing short SHAs.
  defp sha_mismatch?(cli_sha, server_sha)
       when is_binary(cli_sha) and is_binary(server_sha) do
    String.trim_trailing(cli_sha, "*") != server_sha
  end

  defp sha_mismatch?(_, _), do: false
end
