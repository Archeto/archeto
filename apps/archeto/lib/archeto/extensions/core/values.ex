defmodule Archeto.Extensions.Core.Values do
  @moduledoc """
  The module core's `:issue_type` and `:session_kind` keys point at; see
  `Archeto.Extension.Value`.
  """

  @behaviour Archeto.Extension.Value

  @impl true
  def description, do: "core value"
end
