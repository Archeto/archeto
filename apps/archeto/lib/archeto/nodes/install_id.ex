defmodule Archeto.Nodes.InstallId do
  @moduledoc """
  This install's identity for node-side reaping (`docs/design/remote-workers.md`
  §10.6): a random id persisted in `<data home>/install-id`, next to `arbiter.pid`.

  It rides in every run spec (`"install"`), becomes the `arbiter.install` label of
  the run's containers and test-services pod, and is sent with every `reap`. A node
  enrolled to two installs therefore reaps only what carries the id of the install
  asking: the other install's containers are not its to sweep.

  In pod mode (`Archeto.PodMode`, K8S-14) the id comes from `WARDMAST_INSTALL_ID` or
  `WARDMAST_INSTALL_ID_FILE` (a mounted Secret) instead, so a replacement pod on a
  fresh volume keeps the id its node containers carry and reaps them rather than
  orphaning them. A configured id that is malformed raises: it is never replaced.
  """

  alias Archeto.Nodes.Agent
  alias Archeto.PodMode

  @file_name "install-id"
  @id_re ~r/\A[a-z0-9]{16,64}\z/

  @doc "The install id of `home` (default: the deploy data home), minted on first use."
  @spec get(Path.t()) :: String.t()
  def get(home \\ Agent.data_home()) do
    case PodMode.install_id() do
      {:ok, id} -> id
      :none -> from_file(home)
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp from_file(home) do
    path = Path.join(home, @file_name)

    case File.read(path) do
      {:ok, body} -> valid(String.trim(body)) || mint(home, path)
      {:error, _} -> mint(home, path)
    end
  end

  defp valid(id), do: if(Regex.match?(@id_re, id), do: id)

  defp mint(home, path) do
    id = 12 |> :crypto.strong_rand_bytes() |> Base.encode32(case: :lower, padding: false)
    File.mkdir_p!(home)
    tmp = path <> ".#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, id <> "\n")
    File.rename!(tmp, path)
    id
  end
end
