defmodule Archeto.Worker.Image.RegistryScheme do
  @moduledoc """
  Which scheme an insecure registry answered on (bd-5wehpj).

  An `insecure?` registry is probed over `https` first and then plain `http`, because
  insecure means "either, and do not verify TLS". A plain-http registry (the laptop k3d
  one) answers the TLS hello with `{:unsupported_record_type, 72}`, and every composer
  session, base read and digest check paid for that failed attempt before reaching the
  scheme that works: tens of seconds over one compose, on the path of a restart's
  recompose.

  The scheme that worked is remembered per host (`remember/2`), and `order/2` puts it
  first the next time. Only the order changes: the other scheme is still tried when the
  remembered one is unreachable (and then remembered in its place), so a registry that moves
  from http to TLS, or back, is found again after one failed request. A registry that is
  not `insecure?` is only ever tried over `https`, and nothing is remembered for it.

  The cache is a `:persistent_term` key per host (a handful: the node registry and the
  release mirror), gone with the VM, so the first compose after a boot is the only one
  that probes.
  """

  @type scheme :: String.t()

  @doc "The schemes to try for `host`, in order: the remembered one first."
  @spec order(String.t(), boolean()) :: [scheme()]
  def order(_host, false), do: ["https"]

  def order(host, true) do
    case :persistent_term.get(key(host), nil) do
      "http" -> ["http", "https"]
      _ -> ["https", "http"]
    end
  end

  @doc "Remember that `host` answered over `scheme` (a no-op when it is already known)."
  @spec remember(String.t(), scheme()) :: :ok
  def remember(host, scheme) when scheme in ["http", "https"] do
    if :persistent_term.get(key(host), nil) != scheme, do: :persistent_term.put(key(host), scheme)
    :ok
  end

  defp key(host), do: {__MODULE__, host}
end
