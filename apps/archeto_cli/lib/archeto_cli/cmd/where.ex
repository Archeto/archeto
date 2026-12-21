defmodule ArchetoCli.Cmd.Where do
  @moduledoc """
  `archeto where` — prints information about the current archeto context: which
  Phoenix host it's talking to and which workspace it resolves to.
  """

  alias ArchetoCli.{ArgParser, Client, Output, Workspace}

  def run(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      {_opts, _rest, mode} = ArgParser.parse(argv, command: "archeto where", switches: [])
      base = Client.base_url()
      bd2_ws_env = Archeto.Env.get("WARDMAST_WORKSPACE")

      resolved =
        case Workspace.resolve() do
          {:ok, ws} -> ws
          {:error, _} -> nil
        end

      case mode do
        :json ->
          IO.puts(
            Jason.encode!(%{
              base_url: base,
              bd2_workspace_env: bd2_ws_env,
              workspace: resolved
            })
          )

        :text ->
          workspace = "workspace"

          IO.puts("api host:        #{base}")

          IO.puts(
            "WARDMAST_WORKSPACE: #{bd2_ws_env || "(unset — using \"default\", else the sole workspace)"}"
          )

          case resolved do
            nil ->
              IO.puts("#{workspace}:       (not resolved — run `archeto doctor`)")

            ws ->
              IO.puts("#{workspace}:")
              Output.emit_workspace(ws, :text)
          end
      end
    end
  end
end
