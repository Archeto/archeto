defmodule Archeto.Worker.ReferenceMount do
  @moduledoc """
  One read-only reference a run can read (`docs/design/story-planning-support.md`
  §2.1): a repository at a pinned commit, and where the agent sees it.
  """

  @enforce_keys [:name, :repo, :ref, :sha, :source]
  defstruct [
    :name,
    :repo,
    :ref,
    :sha,
    :source,
    subpath: nil,
    mount_path: nil,
    read_first?: false,
    report: []
  ]

  @type source :: :ticket | :epic | :story_context | :epic_pair

  @type t :: %__MODULE__{
          name: String.t(),
          repo: String.t(),
          ref: String.t(),
          sha: String.t(),
          source: source(),
          subpath: String.t() | nil,
          mount_path: String.t() | nil,
          read_first?: boolean(),
          report: [map()]
        }
end
