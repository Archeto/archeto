defmodule ArchetoWeb.VersionHelper do
  @moduledoc """
  Caches the Wardmast version string for efficient access in template renders.

  The version string is computed once at boot and stored in `:persistent_term`
  to avoid calling `Archeto.Version` functions (which shell out to git) on
  every layout render.
  """

  @cache_key {:archeto_web, :version_tooltip}
  @info_key {:archeto_web, :version_info}

  @doc "Initialize the version cache at boot time."
  def init_cache do
    version = Archeto.Version.app_version()
    sha = Archeto.Version.git_sha()
    tooltip = "Wardmast v#{version} (#{sha})"
    :persistent_term.put(@info_key, %{version: version, sha: sha})
    :persistent_term.put(@cache_key, tooltip)
    tooltip
  end

  @doc """
  The cached `%{version, sha}` behind `get_tooltip/0` — same values, same
  format (`"Wardmast v<version> (<sha>)"`), no git on the render path.
  """
  @spec get_version() :: %{version: String.t(), sha: String.t()}
  def get_version do
    case :persistent_term.get(@info_key, nil) do
      nil ->
        init_cache()
        :persistent_term.get(@info_key)

      info ->
        info
    end
  end

  @doc "Get the cached version tooltip string."
  def get_tooltip do
    case :persistent_term.get(@cache_key, nil) do
      nil -> init_cache()
      tooltip -> tooltip
    end
  end
end
