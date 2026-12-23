defmodule Archeto.NodeAgent.References do
  @moduledoc """
  bd-yonpn9: a run's read-only reference repos on a machine node.

  Each `reference` mount of the spec is fetched from the primary as a tar.gz
  (`GET /nodes/runs/<run>/references/<name>` with the node credential) and
  unpacked into `<run_dir>/refs/<name>`, which the container gets read-only at the
  mount's path. `Archeto.Worker.ReferenceArchive` refuses anything in the archive
  that is not a file or a directory, and an archive that is not whole. The copy
  lives as long as the run directory.
  """

  alias Archeto.NodeAgent.Config
  alias Archeto.Worker.ReferenceArchive

  @doc """
  Put every reference of `mounts` under `run_dir`: `{:ok, [{host_dir, path}]}`, or
  `{:error, {name, reason}}` for the first one that cannot be had. `opts` may
  replace the download with `:reference_fun` (`fetch/4`'s shape).
  """
  @spec seed(Config.t(), String.t(), [map()], Path.t(), keyword()) ::
          {:ok, [{Path.t(), String.t()}]} | {:error, {String.t(), term()}}
  def seed(%Config{} = config, run, mounts, run_dir, opts) do
    fetch = Keyword.get(opts, :reference_fun, &fetch/4)

    mounts
    |> Enum.filter(&(&1.kind == "reference"))
    |> Enum.reduce_while({:ok, []}, fn %{name: name, path: path}, {:ok, done} ->
      host = Path.join([run_dir, "refs", name])
      archive = Path.join(run_dir, "ref-" <> name <> ".tar.gz")

      case seed_one(fetch, config, run, name, archive, host) do
        :ok -> {:cont, {:ok, done ++ [{host, path}]}}
        {:error, reason} -> {:halt, {:error, {name, reason}}}
      end
    end)
  end

  defp seed_one(fetch, config, run, name, archive, host) do
    with :ok <- File.mkdir_p(Path.dirname(host)),
         :ok <- fetch.(config, run, name, archive) do
      ReferenceArchive.unpack(archive, host)
    end
  after
    File.rm(archive)
  end

  @doc "Download the archive of `run`'s reference `name` to `dest`."
  @spec fetch(Config.t(), String.t(), String.t(), Path.t()) :: :ok | {:error, term()}
  def fetch(%Config{} = config, run, name, dest) do
    request =
      Req.new(
        [
          url: Config.http_url(config, "/nodes/runs/#{run}/references/#{name}"),
          headers: [{"authorization", "Bearer " <> config.credential}],
          decode_body: false,
          into: File.stream!(dest),
          retry: false,
          receive_timeout: 600_000
        ] ++ (config.req_options || [])
      )

    case Req.get(request) do
      {:ok, %Req.Response{status: 200}} ->
        :ok

      {:ok, %Req.Response{status: status}} ->
        _ = File.rm(dest)
        {:error, {:http, status}}

      {:error, reason} ->
        _ = File.rm(dest)
        {:error, {:download_failed, reason}}
    end
  end
end
