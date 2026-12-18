defmodule Archeto.Agents.Codex.AuthStore do
  @moduledoc """
  The ChatGPT-subscription `auth.json` held **encrypted in `provider_credentials`**
  (kind `:codex_auth_json`, bd-d6gt2i, K8S-4c; design bd-cyigc4 §2.1, §5.3), so a server
  pod keeps no source-of-truth login on a node-pinned disk (bd-lmb978).

  One row per codex account holds the whole file. The row is append-only like every
  credential: a rotation is an insert plus a retire, and `compare_and_swap/3` is the only
  way a refresh, a carry-back or a re-login by a worker changes it:

      read  -> {:ok, body}                     # the login every writer starts from
      write -> compare_and_swap(id, body, new) # :ok | {:error, :conflict}

  The swap runs under the account's writer lock (`Archeto.Accounts.swap_credential/4`) and
  succeeds only if the stored login is still the one the caller read, so two simultaneous
  refreshes or carry-backs leave exactly one successor stored. The loser gets `:conflict`,
  re-reads the winner's login and decides again (`Archeto.Agents.Codex.AuthSync`,
  `Archeto.Quota.Codex`); a rotated refresh token is never lost or spent twice.

  ## Source strings

  `AuthSync`, the run grants and the reapers name "the operator's real login" by a string
  (a file path). A stored login is named by `source/1`: `"codex-account://<account id>"`,
  which no absolute path can equal, so every place that carries a source keeps carrying a
  binary and `AuthSync.Source` picks the file or the store from its shape.

  Installs that have not migrated keep the file path (`Archeto.Agents.Codex.ConfigDir`
  `source_home/0`): `source_for/1` answers `nil` until an account holds a stored login.
  `import_file/2` is the one-shot move from an existing `auth.json`.
  """

  require Ash.Query
  require Logger

  alias Archeto.Accounts
  alias Archeto.Accounts.{Census, ProviderAccount, ProviderCredential, WorkspaceProviderAccount}

  @kind :codex_auth_json
  @prefix "codex-account://"

  @typedoc "A stored login's source string (`\"codex-account://<account id>\"`)."
  @type source :: String.t()

  @doc "The kind of the `provider_credentials` row that holds the login."
  @spec kind() :: :codex_auth_json
  def kind, do: @kind

  @doc "The source string naming `account_id`'s stored login."
  @spec source(String.t()) :: source()
  def source(account_id) when is_binary(account_id), do: @prefix <> account_id

  @doc "The account id a source string names, or `:error` for a file path."
  @spec account_id(String.t()) :: {:ok, String.t()} | :error
  def account_id(@prefix <> id) when id != "", do: {:ok, id}
  def account_id(_path), do: :error

  @doc "Whether `source` names a stored login rather than a file."
  @spec stored?(term()) :: boolean()
  def stored?(source), do: is_binary(source) and match?({:ok, _}, account_id(source))

  @doc """
  The stored login of `account_id` (the newest active row), or `:none`: no row, an id that
  is not an account, or a row that does not decrypt (logged, never raised).
  """
  @spec read(String.t() | nil) :: {:ok, binary()} | :none
  def read(account_id) when is_binary(account_id) do
    case current(account_id) do
      %ProviderCredential{} = credential -> decrypt(credential)
      nil -> :none
    end
  end

  def read(_account_id), do: :none

  @doc """
  Replace the stored login with `new` if it is still `expected`: `:ok`,
  `{:error, :conflict}` (another writer stored a different login first; re-read) or
  `{:error, :no_credential}`. `new` must be a usable login.
  """
  @spec compare_and_swap(String.t(), binary(), binary()) ::
          :ok | {:error, :conflict | :no_credential | term()}
  def compare_and_swap(account_id, expected, new)
      when is_binary(account_id) and is_binary(expected) and is_binary(new) do
    case Accounts.swap_credential(account_id, @kind, Census.fingerprint(expected), new) do
      {:ok, _credential} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    error ->
      Logger.error("Codex.AuthStore: swap for #{account_id} raised: #{Exception.message(error)}")
      {:error, {:swap_raised, error}}
  end

  @doc """
  The one-shot import: store the `auth.json` at `path` as `account_ref`'s login
  (`Accounts.rotate_credential/2`), leaving the file as it is. `{:error, {:unreadable,
  posix}}` or `{:error, {:invalid_codex_auth, _}}` when it is not a login.
  """
  @spec import_file(String.t(), Path.t()) :: {:ok, ProviderCredential.t()} | {:error, term()}
  def import_file(account_ref, path) when is_binary(account_ref) and is_binary(path) do
    case File.read(path) do
      {:ok, body} -> Accounts.rotate_credential(account_ref, %{kind: @kind, secret: body})
      {:error, reason} -> {:error, {:unreadable, reason}}
    end
  end

  @doc """
  The source string of the stored login a run for `workspace_id` carries, or `nil` when
  there is none (the file path then stays the source).

  A workspace attached to a codex account uses that account's login or none. With no
  workspace (or none attached) the install's only stored login is used; two accounts
  holding one is ambiguous and answers `nil`.
  """
  @spec source_for(String.t() | nil) :: source() | nil
  def source_for(workspace_id) do
    case linked_account_id(workspace_id) do
      :unlinked -> install_source()
      # Parked: the account is out of service; never borrow another account's login.
      :parked -> nil
      {:ok, account_id} -> if stored_login?(account_id), do: source(account_id)
    end
  rescue
    # No database to ask (a caller outside the app's data layer): the file path stays.
    error ->
      Logger.debug("Codex.AuthStore.source_for raised: " <> Exception.message(error))
      nil
  end

  # -- internals -------------------------------------------------------------

  defp install_source do
    ProviderAccount
    |> Ash.Query.filter(provider == :codex and enabled == true)
    |> Ash.read()
    |> case do
      {:ok, accounts} ->
        case Enum.filter(accounts, &stored_login?(&1.id)) do
          [only] -> source(only.id)
          _none_or_many -> nil
        end

      {:error, _} ->
        nil
    end
  end

  defp stored_login?(account_id), do: current(account_id) != nil

  defp linked_account_id(workspace_id) when is_binary(workspace_id) and workspace_id != "" do
    with {:ok, _uuid} <- Ash.Type.UUID.cast_input(workspace_id, []),
         {:ok, [link | _]} <-
           WorkspaceProviderAccount
           |> Ash.Query.filter(workspace_id == ^workspace_id and provider == :codex)
           |> Ash.Query.load(:provider_account)
           |> Ash.read() do
      case link.provider_account do
        %ProviderAccount{enabled: true, id: id} -> {:ok, id}
        _parked -> :parked
      end
    else
      _ -> :unlinked
    end
  end

  defp linked_account_id(_workspace_id), do: :unlinked

  defp current(account_id) do
    with {:ok, _uuid} <- Ash.Type.UUID.cast_input(account_id, []),
         {:ok, rows} <-
           ProviderCredential
           |> Ash.Query.filter(
             provider_account_id == ^account_id and kind == ^@kind and active == true
           )
           |> Ash.read() do
      Enum.max_by(rows, & &1.created_at, DateTime, fn -> nil end)
    else
      _ -> nil
    end
  end

  defp decrypt(credential) do
    case ProviderCredential.secret(credential) do
      body when is_binary(body) and body != "" -> {:ok, body}
      _ -> :none
    end
  rescue
    error ->
      Logger.warning(
        "Codex.AuthStore: credential #{credential.id} raised while decrypting: " <>
          Exception.message(error)
      )

      :none
  end
end
