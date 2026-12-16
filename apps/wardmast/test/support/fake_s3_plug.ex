defmodule Wardmast.Test.FakeS3Plug do
  @moduledoc "Serves a `Wardmast.Test.FakeS3` handler over a real socket (Bandit)."
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts), do: Keyword.fetch!(opts, :handler).(conn)
end
