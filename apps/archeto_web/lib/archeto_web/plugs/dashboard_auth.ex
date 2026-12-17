defmodule ArchetoWeb.Plugs.DashboardAuth do
  @moduledoc """
  Gate for the `:browser` pipeline (bd-3gycsz). Delegates the decision to the
  configured `ArchetoWeb.DashboardAuth` implementation and redirects the
  browser to its login page when it says no. Must run after `fetch_session`.

  The login routes themselves sit in a pipeline without this plug.
  """

  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case ArchetoWeb.DashboardAuth.authenticate(conn) do
      {:ok, conn, identity} ->
        # bd-6i7yzq: the dashboard edge — writes this request makes are the
        # operator's.
        Archeto.Actor.put(Archeto.Actor.operator(identity))
        assign(conn, :dashboard_identity, identity)

      :error ->
        Archeto.Actor.put(nil)

        conn
        |> Phoenix.Controller.redirect(to: ArchetoWeb.DashboardAuth.login_path())
        |> halt()
    end
  end
end
