defmodule ArchetoCli.OperatorSocket do
  @moduledoc """
  Client for the server's operator socket (`Archeto.MCP.OperatorSocket`,
  bd-8381tk), the way `archeto mcp token mint` and `archeto init` get a coordinator
  token without already holding one.

  The server refuses to mint for an anonymous HTTP caller. On this socket it
  identifies the caller by the kernel's peer credentials instead, and
  refuses any process the server itself started (workers, reviewers,
  sessions, and whatever they run). Nothing secret is sent: running from the
  operator's own shell is the proof.

  Path, which must match `Archeto.MCP.OperatorProof.socket_path/1`:
  `ARB_OPERATOR_SOCKET` if set, and nothing else. Otherwise, tried in order:
  `/run/user/<uid>/arbiter/operator-<port>.sock` when the host has a
  per-user runtime dir, then `<data home>/run/operator-<port>.sock` in each of
  `ArchetoCli.LocalServer.data_homes/0` (`WARDMAST_DATA_HOME`, legacy
  `ARB_DATA_HOME`; by default `~/.archeto` and the desktop app's home; never
  `ARB_HOME`). `<port>` is that of `ArchetoCli.Client.base_url/0`. Tests use
  the `:bd2_operator_socket` process-dict hook.
  """

  alias ArchetoCli.Client
  alias ArchetoCli.Client.Error
  alias ArchetoCli.LocalServer

  @timeout 10_000

  @doc "The socket to talk to: the first candidate that exists, else the first."
  @spec path() :: String.t()
  def path do
    [first | _] = paths = candidates()
    Enum.find(paths, first, &File.exists?/1)
  end

  # Where the socket may be, most likely first.
  defp candidates do
    case Process.get(:bd2_operator_socket) || env_path() do
      nil -> default_paths()
      named -> [named]
    end
  end

  @doc "Ask the server to mint a coordinator token. `params` may narrow it."
  @spec mint(map()) :: {:ok, map()} | {:error, Error.t()}
  def mint(params) do
    request(Map.merge(%{"tier" => "coordinator"}, params) |> Map.put("op", "mint"))
  end

  defp request(body) do
    with {:ok, sock, path} <- connect(candidates()) do
      try do
        with :ok <- :gen_tcp.send(sock, [Jason.encode!(body), "\n"]),
             {:ok, line} <- :gen_tcp.recv(sock, 0, @timeout) do
          decode(line)
        else
          {:error, :timeout} ->
            {:error, %Error{kind: :timeout, message: "operator socket #{path} did not answer"}}

          {:error, reason} ->
            {:error,
             %Error{kind: :transport, message: "operator socket #{path}: #{inspect(reason)}"}}
        end
      after
        :gen_tcp.close(sock)
      end
    end
  end

  # The first candidate that accepts a connection; else why none did.
  defp connect(paths, failed \\ [])

  defp connect([], failed), do: {:error, unreachable(Enum.reverse(failed))}

  defp connect([path | rest], failed) do
    case connect_one(path) do
      {:ok, sock} -> {:ok, sock, path}
      {:error, reason} -> connect(rest, [{path, reason} | failed])
    end
  end

  # A path over the AF_UNIX length limit exits with `:badarg` instead of returning.
  defp connect_one(path) do
    :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false], @timeout)
  catch
    :exit, :badarg -> {:error, :enametoolong}
  end

  defp unreachable([{path, reason} | _] = failed) do
    %Error{
      kind: :connection_refused,
      message: "could not reach the operator socket at #{path} (#{reason})" <> tried(failed),
      hint:
        "run this on the server host, in your own shell, while the server is running " <>
          "(it opens the socket beside its HTTP listener). From another machine use " <>
          "`ssh HOST archeto mcp token mint`, or set ARB_TOKEN to a coordinator token you already hold."
    }
  end

  # With `ARB_OPERATOR_SOCKET` naming the socket, the data home has no say.
  defp tried(failed) do
    if env_path() do
      ""
    else
      ". Tried: " <>
        Enum.map_join(failed, ", ", &elem(&1, 0)) <>
        ". If the server keeps its data somewhere else, set WARDMAST_DATA_HOME to that directory"
    end
  end

  defp decode(line) do
    case Jason.decode(line) do
      {:ok, %{"token" => token} = resp} when is_binary(token) ->
        {:ok, resp}

      {:ok, %{"error" => %{"message" => message} = err}} ->
        {:error, %Error{kind: :operator_proof, body: err, message: message, hint: hint(err)}}

      _ ->
        {:error, %Error{kind: :decode, message: "operator socket sent an unreadable reply"}}
    end
  end

  @doc false
  def __hint__(err), do: hint(err)

  defp hint(%{"reason" => reason})
       when reason in ["spawned_by_arbiter", "in_arbiter_cgroup", "in_session_scope"] do
    "only the operator mints coordinator tokens, from their own shell. Workers and " <>
      "sessions get their token from the server at dispatch (see #{ArchetoCli.Version.doc_url("docs/worker-security.md")})."
  end

  defp hint(_) do
    "see #{ArchetoCli.Version.doc_url("docs/worker-security.md", "operator-proof-for-token-minting")}, " <>
      "\"Operator proof for token minting\""
  end

  defp env_path do
    case System.get_env("ARB_OPERATOR_SOCKET") do
      p when is_binary(p) and p != "" -> Path.expand(p)
      _ -> nil
    end
  end

  defp default_paths do
    port = URI.parse(Client.base_url()).port || Archeto.Env.port()
    dirs = List.wrap(runtime_dir()) ++ Enum.map(LocalServer.data_homes(), &Path.join(&1, "run"))
    Enum.map(dirs, &Path.join(&1, "operator-#{port}.sock"))
  end

  # `/run/user/<uid>/arbiter` when the host has a per-user runtime dir.
  defp runtime_dir do
    Application.get_env(:archeto_cli, :local_server, [])
    |> Keyword.get_lazy(:runtime_dir, fn ->
      with {:ok, %{uid: uid}} <- File.stat("/proc/self"),
           true <- File.dir?("/run/user/#{uid}") do
        "/run/user/#{uid}/arbiter"
      else
        _ -> nil
      end
    end)
  end

  # Mirrors `Archeto.MCP.OperatorProof.run_dir/0` (the CLI does not depend on
  # the server app at runtime): `<data home>/run`, never `ARB_HOME` (the
  # checkout). Unlike the server, the CLI also knows the desktop app's home.
  @doc false
  @spec run_dir() :: String.t()
  def run_dir, do: Path.join(LocalServer.data_home(), "run")
end
