defmodule Archeto.Tasks.Workspace.ConfigPolicy.Default do
  @moduledoc "Default `Archeto.Tasks.Workspace.ConfigPolicy`: allows every config."

  @behaviour Archeto.Tasks.Workspace.ConfigPolicy

  @impl true
  def check(_config, _context), do: :ok
end
