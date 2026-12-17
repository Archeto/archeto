defmodule ArchetoWeb.PageController do
  use ArchetoWeb, :controller

  def home(conn, _params) do
    render(conn, :home,
      issues_label: "Tickets",
      workers_label: "Workers",
      domains_label: "Workspaces",
      app_version: Archeto.Version.app_version(),
      git_sha: Archeto.Version.git_sha()
    )
  end
end
