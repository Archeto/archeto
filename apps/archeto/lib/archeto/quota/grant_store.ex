defmodule Archeto.Quota.GrantStore do
  @moduledoc """
  The quota poller's dedicated Claude grant kept **in the database**
  (bd-832hdm, K8S-4e; design bd-cyigc4 §2.1, §5.5): an active
  `:cli_credentials_grant` `Archeto.Accounts.ProviderCredential` whose
  encrypted secret is the grant's `.credentials.json` content. A pod has no
  portable disk to keep that file on, and the grant *rotates* (the CLI swaps
  the refresh token on every refresh), so a copy that is not written back
  strands the grant.

  A DB grant is addressed by a **ref**, `"db:<account_id>"` — the one handle
  `Archeto.Quota.GrantFile.read/1`, `Archeto.Quota.GrantRefresher` and
  `Archeto.Quota` pass around where a path-mode grant passes its
  `.credentials.json` path, so both modes share every call site.

  ## Single writer

  Rotation is the correctness-critical write. Two layers keep it to one writer:

    * **A lease before the CLI runs.** Two refreshers of one refresh token
      rotate each other out (bd-6y4pj6), so `acquire_lease/1` takes a named
      `Archeto.Leader.Lease` (`quota-grant:<account_id>`), one holder at a
      time, on the database's clock, and the loser does not run the CLI. The
      lease's TTL outlasts the CLI's own timeout, so a crashed holder's lease
      expires on its own.
    * **Compare-and-swap on the write.** `persist/3` stores the rotated payload
      only if the active row is still the one the refresh started from
      (`Archeto.Accounts.rotate_grant_payload/3`); otherwise it is
      `{:error, :stale}` — an operator re-login landed meanwhile — and the
      caller discards its result and re-reads.
  """

  alias Archeto.Accounts
  alias Archeto.Accounts.ProviderCredential
  alias Archeto.Leader.Lease
  alias Archeto.Quota.GrantFile

  require Ash.Query

  @prefix "db:"
  @kind :cli_credentials_grant

  @doc "The kind of credential row a DB grant is stored in."
  @spec kind() :: :cli_credentials_grant
  def kind, do: @kind

  @doc "The ref of `account_id`'s DB grant."
  @spec db_ref(String.t()) :: String.t()
  def db_ref(account_id) when is_binary(account_id), do: @prefix <> account_id

  @doc "Whether `ref` addresses a DB grant (rather than a `.credentials.json` path)."
  @spec db_ref?(term()) :: boolean()
  def db_ref?(@prefix <> id) when id != "", do: true
  def db_ref?(_), do: false

  @doc "The account id a DB grant ref names."
  @spec account_id(String.t()) :: String.t()
  def account_id(@prefix <> id), do: id

  @doc """
  The account's active grant row and its parsed payload, as
  `{:ok, %GrantFile{credential_id: id}}`; `{:error, :no_grant}` when it has none,
  `{:error, :undecryptable}` when the row does not decrypt, otherwise the
  payload's own `GrantFile` error.
  """
  @spec read(String.t()) :: {:ok, GrantFile.t()} | {:error, atom()}
  def read(ref) do
    with {:ok, credential} <- active_credential(account_id(ref)),
         {:ok, json} <- decrypt(credential) do
      GrantFile.parse(json, ref, credential.id)
    end
  end

  @doc """
  `read/1` that also returns the raw payload of the very row it parsed — what
  the refresher writes into a private config dir for the CLI to refresh, so the
  grant's `credential_id` (the compare-and-swap's expected value) and the
  payload the CLI rotates are the same row.
  """
  @spec read_raw(String.t()) :: {:ok, GrantFile.t(), String.t()} | {:error, atom()}
  def read_raw(ref) do
    with {:ok, credential} <- active_credential(account_id(ref)),
         {:ok, json} <- decrypt(credential),
         {:ok, grant} <- GrantFile.parse(json, ref, credential.id) do
      {:ok, grant, json}
    end
  end

  @doc """
  Store `json` as the grant's new payload iff the active row is still
  `expected_credential_id` (compare-and-swap): `{:ok, grant}`, or
  `{:error, :stale}` when another writer got there first.
  """
  @spec persist(String.t(), String.t(), String.t()) ::
          {:ok, GrantFile.t()} | {:error, term()}
  def persist(ref, expected_credential_id, json) do
    with {:ok, _} <- GrantFile.parse(json, ref, nil),
         {:ok, credential} <-
           Accounts.rotate_grant_payload(account_id(ref), expected_credential_id, json) do
      GrantFile.parse(json, ref, credential.id)
    end
  end

  @doc """
  Take the refresh lease for `ref` for `ttl_ms`: `{:ok, lease}` to hand back to
  `release_lease/1`, or `:held` when another refresher holds it.
  """
  @spec acquire_lease(String.t(), pos_integer()) :: {:ok, map()} | :held
  def acquire_lease(ref, ttl_ms) do
    :ok = Lease.ensure_table!()
    name = lease_name(ref)
    holder = "grant-refresher:#{node()}:#{System.unique_integer([:positive])}"

    case Lease.acquire(name, holder, ttl_ms) do
      {:ok, token} -> {:ok, %{name: name, holder: holder, token: token}}
      :held -> :held
    end
  end

  @doc "Give a lease from `acquire_lease/2` back."
  @spec release_lease(map()) :: :ok
  def release_lease(%{name: name, holder: holder, token: token}),
    do: Lease.release(name, holder, token)

  defp lease_name(ref), do: "quota-grant:" <> account_id(ref)

  defp active_credential(account_id) do
    ProviderCredential
    |> Ash.Query.filter(provider_account_id == ^account_id and kind == ^@kind and active == true)
    |> Ash.read()
    |> case do
      {:ok, rows} ->
        case Enum.max_by(rows, & &1.created_at, DateTime, fn -> nil end) do
          nil -> {:error, :no_grant}
          credential -> {:ok, credential}
        end

      {:error, _} ->
        {:error, :no_grant}
    end
  end

  defp decrypt(credential) do
    case ProviderCredential.secret(credential) do
      json when is_binary(json) and json != "" -> {:ok, json}
      _ -> {:error, :undecryptable}
    end
  rescue
    _ -> {:error, :undecryptable}
  end
end
