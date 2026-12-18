defmodule Archeto.Leader.Supervisor do
  @moduledoc """
  The leader fence as one child of the application tree: `Archeto.Leader` and
  the `DynamicSupervisor` that holds the leader-only children, `:one_for_all`.

  `Archeto.Leader` starts first and stops last. At shutdown the children are
  stopped (their own graceful path) while the leader process keeps renewing, and
  only then does the leader free the lease. If either dies the other goes with
  it, so leader-only children never outlive the process that vouches for the
  lease. Options go to `Archeto.Leader`; see its moduledoc.
  """

  use Supervisor

  alias Archeto.Leader

  # The name derives from the leader's own registered name (a module atom in the
  # application tree), never from request input.
  # sobelow_skip ["DOS.BinToAtom"]
  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts,
      name: :"#{Keyword.get(opts, :name, Leader)}.Supervisor"
    )
  end

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, Leader)

    Supervisor.init(
      [
        %{id: Leader, start: {Leader, :start_link, [opts]}, shutdown: 30_000},
        Leader.children_spec(name)
      ],
      strategy: :one_for_all
    )
  end
end
