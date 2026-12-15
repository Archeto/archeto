defmodule Wardmast.Repo.Migrations.PostgresBaseline do
  @moduledoc """
  The Postgres flavour's baseline (bd-6qgvtd): the whole schema at version
  20261211200000, the head of the frozen SQLite history in
  `priv/repo/migrations/`, in one migration. The 201 SQLite migrations are not
  ported; `docs/database-migrations.md` says where new ones go.

  Three parts:

    1. `install_extensions/0` — the `ash-functions` SQL helpers
       (`uuid_generate_v7`, `ash_raise_error`, ...) `Wardmast.Repo`
       lists in `installed_extensions/0`.
    2. `create_resources/0` — every table, index and foreign key, generated
       from the resources with `mix ash_postgres.generate_migrations` (run
       once, against an empty snapshot, with `WARDMAST_DB_ADAPTER=postgres`).
       The partial indexes (`skills_unique_global_name_index`, ...) come from
       the resources' `custom_indexes`, so they are generated too.
    3. Hand-written: `create_schema_beyond_the_resources/0` (what the frozen
       SQLite history has that no Ash resource describes: three Ecto-schema
       tables, hand-made indexes, a CHECK, a foreign key),
       `ticket_transitions.seq` (what SQLite calls `rowid`) and
       the PL/pgSQL versions of the two `ticket_transitions` triggers SQLite
       creates in `20261001052317_create_ticket_transitions.exs`.

  Not for further generation: nothing after this is generated. A schema change
  is a hand-written portable migration in `priv/repo/migrations_common/`.
  """

  use Ecto.Migration

  def up do
    install_extensions()
    create_resources()
    create_schema_beyond_the_resources()
    add_ticket_transitions_seq()
    create_ticket_transition_triggers()
  end

  def down do
    drop_ticket_transition_triggers()
    drop_schema_beyond_the_resources()
    drop_resources()

    execute(
      "DROP FUNCTION IF EXISTS uuid_generate_v7(), ash_raise_error(jsonb), ash_raise_error(jsonb, ANYCOMPATIBLE), ash_elixir_and(BOOLEAN, ANYCOMPATIBLE), ash_elixir_and(ANYCOMPATIBLE, ANYCOMPATIBLE), ash_elixir_or(ANYCOMPATIBLE, ANYCOMPATIBLE), ash_elixir_or(BOOLEAN, ANYCOMPATIBLE), ash_trim_whitespace(text[]), ash_required(ANYCOMPATIBLE, jsonb)"
    )
  end

  defp install_extensions do
    execute("""
    CREATE OR REPLACE FUNCTION ash_elixir_or(left BOOLEAN, in right ANYCOMPATIBLE, out f1 ANYCOMPATIBLE)
    AS $$ SELECT COALESCE(NULLIF($1, FALSE), $2) $$
    LANGUAGE SQL
    SET search_path = ''
    IMMUTABLE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ash_elixir_or(left ANYCOMPATIBLE, in right ANYCOMPATIBLE, out f1 ANYCOMPATIBLE)
    AS $$ SELECT COALESCE($1, $2) $$
    LANGUAGE SQL
    SET search_path = ''
    IMMUTABLE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ash_elixir_and(left BOOLEAN, in right ANYCOMPATIBLE, out f1 ANYCOMPATIBLE) AS $$
      SELECT CASE
        WHEN $1 IS TRUE THEN $2
        ELSE $1
      END $$
    LANGUAGE SQL
    SET search_path = ''
    IMMUTABLE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ash_elixir_and(left ANYCOMPATIBLE, in right ANYCOMPATIBLE, out f1 ANYCOMPATIBLE) AS $$
      SELECT CASE
        WHEN $1 IS NOT NULL THEN $2
        ELSE $1
      END $$
    LANGUAGE SQL
    SET search_path = ''
    IMMUTABLE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ash_trim_whitespace(arr text[])
    RETURNS text[] AS $$
    DECLARE
        start_index INT = 1;
        end_index INT = array_length(arr, 1);
    BEGIN
        WHILE start_index <= end_index AND arr[start_index] = '' LOOP
            start_index := start_index + 1;
        END LOOP;

        WHILE end_index >= start_index AND arr[end_index] = '' LOOP
            end_index := end_index - 1;
        END LOOP;

        IF start_index > end_index THEN
            RETURN ARRAY[]::text[];
        ELSE
            RETURN arr[start_index : end_index];
        END IF;
    END; $$
    LANGUAGE plpgsql
    SET search_path = ''
    IMMUTABLE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ash_raise_error(json_data jsonb)
    RETURNS BOOLEAN AS $$
    BEGIN
        -- Raise an error with the provided JSON data.
        -- The JSON object is converted to text for inclusion in the error message.
        RAISE EXCEPTION 'ash_error: %', json_data::text;
        RETURN NULL;
    END;
    $$ LANGUAGE plpgsql
    STABLE
    SET search_path = '';
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ash_raise_error(json_data jsonb, type_signal ANYCOMPATIBLE)
    RETURNS ANYCOMPATIBLE AS $$
    BEGIN
        -- Raise an error with the provided JSON data.
        -- The JSON object is converted to text for inclusion in the error message.
        RAISE EXCEPTION 'ash_error: %', json_data::text;
        RETURN NULL;
    END;
    $$ LANGUAGE plpgsql
    STABLE
    SET search_path = '';
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ash_required(value ANYCOMPATIBLE, payload jsonb)
    RETURNS ANYCOMPATIBLE AS $$
    BEGIN
      IF value IS NULL THEN
        RAISE EXCEPTION 'ash_error: %', payload::text;
      END IF;

      RETURN value;
    END;
    $$ LANGUAGE plpgsql
    STABLE
    SET search_path = '';
    """)

    execute("""
    CREATE OR REPLACE FUNCTION uuid_generate_v7()
    RETURNS UUID
    AS $$
    DECLARE
      timestamp    TIMESTAMPTZ;
      microseconds INT;
    BEGIN
      timestamp    = clock_timestamp();
      microseconds = (cast(extract(microseconds FROM timestamp)::INT - (floor(extract(milliseconds FROM timestamp))::INT * 1000) AS DOUBLE PRECISION) * 4.096)::INT;

      RETURN encode(
        set_byte(
          set_byte(
            overlay(uuid_send(gen_random_uuid()) placing substring(int8send(floor(extract(epoch FROM timestamp) * 1000)::BIGINT) FROM 3) FROM 1 FOR 6
          ),
          6, (b'0111' || (microseconds >> 8)::bit(4))::bit(8)::int
        ),
        7, microseconds::bit(8)::int
      ),
      'hex')::UUID;
    END
    $$
    LANGUAGE PLPGSQL
    SET search_path = ''
    VOLATILE;
    """)
  end

  defp create_resources do
    create table(:flake_events, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:task_id, :text, null: false)
      add(:run_id, :uuid)
      add(:repo, :text, null: false)
      add(:ci_job, :text, null: false)
      add(:test_file, :text)
      add(:test_line, :bigint)
      add(:signature, :text, null: false)
      add(:note, :text)

      add(:recorded_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:flake_events, [:task_id]))

    create(index(:flake_events, [:repo, :signature]))

    create(index(:flake_events, [:repo, :test_file, :test_line]))

    create(index(:flake_events, [:recorded_at]))

    create table(:workspaces, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:name, :text, null: false)
      add(:description, :text)
      add(:prefix, :text, null: false, default: "ar")
      add(:config, :map, default: %{})
      add(:worker_env_meta, :map, null: false, default: %{})
      add(:actor, :text)

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:encrypted_secrets, :binary)
      add(:encrypted_worker_env, :binary)
    end

    create table(:quota_snapshots, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:provider_account_id, :uuid, null: false)
      add(:provider, :text, null: false)
      add(:bucket, :text)
      add(:window, :text, null: false)
      add(:utilization, :float, null: false)
      add(:ceiling, :float)
      add(:resets_at, :utc_datetime)
      add(:captured_at, :utc_datetime, null: false)
      add(:seats, :bigint)
      add(:budget, :bigint)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:messages, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:kind, :text, null: false)
      add(:from_ref, :text)
      add(:to_ref, :text)
      add(:workspace_id, :text, null: false)
      add(:subject, :text)
      add(:task_ref, :text)
      add(:directive_ref, :text)
      add(:body, :text, null: false, default: "")
      add(:read_at, :utc_datetime_usec)
      add(:cleared_at, :utc_datetime_usec)
      add(:escalation_kind, :text)
      add(:resolved_at, :utc_datetime_usec)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:messages, [:workspace_id, :to_ref, :read_at]))

    create(index(:messages, [:workspace_id, :to_ref, :cleared_at]))

    create table(:usage_events, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:task_id, :text)
      add(:source, :text, null: false, default: "task")
      add(:workspace_id, :text)
      add(:repo, :text)
      add(:step, :text, null: false, default: "work")
      add(:model, :text)
      add(:provider, :text)
      add(:tokens_in, :bigint)
      add(:tokens_out, :bigint)
      add(:thinking_tokens, :bigint)
      add(:cache_creation_tokens, :bigint)
      add(:cache_read_tokens, :bigint)
      add(:cost_usd, :float)
      add(:cost_note, :text)
      add(:duration_ms, :bigint)
      add(:exit_status, :bigint)
      add(:worker_run_id, :uuid)
      add(:session_id, :text)
      add(:occurred_at, :utc_datetime_usec, null: false)
      add(:raw, :map)
      add(:attribution, :map)
      add(:base_task_id, :text)
      add(:role, :text)
      add(:provider_account_id, :uuid)
      add(:provider_credential_id, :uuid)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:usage_events, [:workspace_id, :occurred_at]))

    create(index(:usage_events, [:task_id, :occurred_at]))

    create(index(:usage_events, [:base_task_id, :occurred_at]))

    create(index(:usage_events, [:source, :occurred_at]))

    create(index(:usage_events, [:provider_account_id, :occurred_at]))

    create(index(:usage_events, [:session_id]))

    create table(:skills_versions, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:version_action_inputs, :map, null: false)
      add(:body, :text, null: false)
      add(:metadata, :map, default: %{})
      add(:actor, :text)
      add(:version_source_id, :uuid, null: false)
      add(:changes, :map)

      add(:version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:skills, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:name, :text, null: false)
      add(:body, :text, null: false)
      add(:metadata, :map, default: %{})
      add(:activation_mode, :text, null: false, default: "situational")
      add(:code_only, :boolean, null: false, default: false)
      add(:actor, :text)
      add(:managed_by, :text, null: false, default: "operator")

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(
        :workspace_id,
        references(:workspaces,
          column: :id,
          name: "skills_workspace_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: :delete_all
        )
      )
    end

    create(unique_index(:skills, [:name, :workspace_id], name: "skills_unique_name_index"))

    create(
      index(:skills, [:name],
        name: "skills_unique_global_name_index",
        unique: true,
        where: "workspace_id IS NULL"
      )
    )

    create table(:worker_run_steps, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:run_id, :uuid)
      add(:task_id, :text)
      add(:tool_use_id, :text, null: false)
      add(:name, :text)
      add(:is_error, :boolean, null: false, default: false)
      add(:duration_ms, :bigint)
      add(:input_digest, :text)
      add(:input_summary, :text)
      add(:output_summary, :text)
      add(:occurred_at, :utc_datetime_usec, null: false)
      add(:source, :text, null: false, default: "live")

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:worker_run_steps, [:run_id, :occurred_at]))

    create(index(:worker_run_steps, [:name]))

    create(index(:worker_run_steps, [:source]))

    create table(:external_review_records, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:pr_ref, :text, null: false)
      add(:pr, :text)
      add(:workspace_id, :text)
      add(:strategy, :text)
      add(:link, :text)
      add(:status, :text, null: false, default: "running")
      add(:mode, :text, default: "auto")
      add(:verdict, :text)
      add(:proposed_comments, {:array, :map}, default: [])
      add(:greenlight_status, :text)
      add(:finding_count, :bigint)
      add(:findings_summary, :text)
      add(:model, :text)
      add(:cost_usd, :float)
      add(:tokens_in, :bigint)
      add(:tokens_out, :bigint)
      add(:dispatched_by, :text)
      add(:engagement_id, :text)
      add(:pr_state, :text)
      add(:not_found_count, :bigint, null: false, default: 0)
      add(:gone_at, :utc_datetime)
      add(:started_at, :utc_datetime_usec, null: false)
      add(:completed_at, :utc_datetime_usec)
      add(:failure_stage, :text)
      add(:failure_reason, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:external_review_records, [:workspace_id, :started_at]))

    create(index(:external_review_records, [:pr_ref]))

    create(index(:external_review_records, [:status, :started_at]))

    create table(:workspaces_versions, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:config, :map, default: %{})
      add(:actor, :text)
      add(:version_source_id, :uuid, null: false)
      add(:changes, :map)

      add(:version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:provider_account_migration_backups, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:migration_id, :text, null: false)
      add(:removed_keys, {:array, :text}, null: false, default: [])
      add(:worker_env_meta, :map, null: false, default: %{})

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:restored_at, :utc_datetime)

      add(
        :workspace_id,
        references(:workspaces,
          column: :id,
          name: "provider_account_migration_backups_workspace_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: :delete_all
        ),
        null: false
      )

      add(:encrypted_worker_env, :binary, null: false)
    end

    create(
      index(:provider_account_migration_backups, [:migration_id],
        name: "provider_account_migration_backups_migration_id_index"
      )
    )

    create table(:provider_credentials, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:kind, :text, null: false)
      add(:env_var, :text, null: false)
      add(:fingerprint, :text, null: false)
      add(:active, :boolean, null: false, default: true)
      add(:scopes, {:array, :text})

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:retired_at, :utc_datetime)
      add(:provider_account_id, :uuid, null: false)
      add(:encrypted_secret, :binary, null: false)
    end

    create table(:cloud_code_quotas, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:provider_account_id, :uuid, null: false)
      add(:provider, :text, null: false)
      add(:plan, :text)
      add(:message, :text)
      add(:used_percent, :float)
      add(:reset_at, :utc_datetime)
      add(:snapshot, :map, default: %{})
      add(:captured_at, :utc_datetime, null: false)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:cloud_code_quotas, [:provider_account_id, :provider],
        name: "cloud_code_quotas_account_provider_index"
      )
    )

    create table(:ticket_transitions, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:ticket_id, :text, null: false)
      add(:workspace_id, :text)
      add(:repo, :text)
      add(:from_state, :text)
      add(:to_state, :text, null: false)
      add(:transition, :text, null: false)
      add(:close_reason, :text)
      add(:at, :utc_datetime_usec, null: false)
      add(:source, :text, null: false, default: "live")
      add(:origin, :text)
    end

    create(index(:ticket_transitions, [:ticket_id, :at]))

    create(index(:ticket_transitions, [:to_state, :at]))

    create(index(:ticket_transitions, [:workspace_id, :at]))

    create(index(:ticket_transitions, [:ticket_id, :at, :to_state], unique: true))

    create table(:dependencies_versions, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:version_action_inputs, :map, null: false)
      add(:actor, :text)
      add(:from_issue_id, :text, null: false)
      add(:to_issue_id, :text, null: false)
      add(:type, :text, null: false)
      add(:version_source_id, :uuid, null: false)
      add(:changes, :map)

      add(:version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:anthropic_quotas, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:provider_account_id, :uuid, null: false)
      add(:provider, :text, null: false, default: "claude")
      add(:utilization_5h, :float)
      add(:reset_5h_at, :utc_datetime)
      add(:status_5h, :text)
      add(:utilization_7d, :float)
      add(:reset_7d_at, :utc_datetime)
      add(:status_7d, :text)
      add(:representative_claim, :text)
      add(:overage_status, :text)

      add(:captured_at, :utc_datetime,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:capture_source, :text)
      add(:per_model_utilization, :map, default: %{})
      add(:scoped_limits, {:array, :map})
      add(:extra_usage, :map, default: %{})
      add(:spend, :map)
      add(:oauth_utilization_5h, :float)
      add(:oauth_utilization_7d, :float)
      add(:oauth_captured_at, :utc_datetime)
      add(:burn_24h, :float)
      add(:burn_24h_at, :utc_datetime)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:anthropic_quotas, [:provider_account_id, :provider],
        name: "anthropic_quotas_account_provider_index"
      )
    )

    create table(:events, primary_key: false) do
      add(:seq, :bigserial, null: false, primary_key: true)
      add(:workspace_id, :text, null: false)
      add(:topic, :text, null: false)
      add(:payload, :map, null: false, default: %{})
      add(:occurred_at, :utc_datetime_usec, null: false)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:events, [:workspace_id, :seq]))

    create(index(:events, [:occurred_at]))

    create table(:sessions, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:name, :text)
      add(:provider, :text, null: false, default: "claude_code")
      add(:kind, :text, null: false, default: "coordinator")
      add(:login_account, :text)
      add(:workspace_id, :text)
      add(:issue_id, :text)
      add(:scope_unit, :text, null: false)
      add(:tmux_socket, :text, null: false)
      add(:root_dir, :text)
      add(:config_dir, :text)
      add(:cwd, :text, null: false)
      add(:provider_session_id, :text)
      add(:resumed_from_id, :uuid)
      add(:resume_mode, :text)
      add(:resume_note, :text)
      add(:auth_mode, :text, null: false, default: "seeded_credentials")
      add(:remote_control, :boolean, null: false, default: false)
      add(:can_dispatch, :boolean, null: false, default: false)
      add(:mcp_token_revoked_at, :utc_datetime_usec)

      add(:started_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:ended_at, :utc_datetime_usec)
      add(:last_client_at, :utc_datetime_usec)
      add(:last_turn_at, :utc_datetime_usec)
      add(:budget_noted_at, :utc_datetime_usec)
      add(:launch_warning, :text)
      add(:keep_alive, :boolean, null: false, default: false)
      add(:status, :text, null: false, default: "starting")
      add(:end_reason, :text)
      add(:bridge_status, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:sessions, [:scope_unit], unique: true))

    create(index(:sessions, [:status]))

    create(index(:sessions, [:kind]))

    create(index(:sessions, [:provider_session_id]))

    create(index(:sessions, [:resumed_from_id]))

    create(index(:sessions, [:issue_id]))

    create(
      index(:sessions, [:issue_id],
        name: "sessions_live_issue_binding_index",
        unique: true,
        where: "issue_id IS NOT NULL AND status != 'ended'"
      )
    )

    create table(:codex_quota_snapshots, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:provider_account_id, :uuid, null: false)
      add(:plan, :text)
      add(:session_used_percent, :float)
      add(:session_reset_at, :utc_datetime)
      add(:weekly_used_percent, :float)
      add(:weekly_reset_at, :utc_datetime)
      add(:session_window_minutes, :bigint)
      add(:weekly_window_minutes, :bigint)
      add(:limit_reached, :boolean)
      add(:captured_at, :utc_datetime, null: false)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:trust_records, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:provider, :text, null: false)
      add(:model, :text, null: false)
      add(:family, :text)
      add(:tier, :text)
      add(:pinned, :boolean, null: false, default: false)
      add(:window_days, :bigint, null: false, default: 30)
      add(:runs, :bigint, null: false, default: 0)
      add(:clean_runs, :bigint, null: false, default: 0)
      add(:clean_tickets, :bigint, null: false, default: 0)
      add(:clean_repos, :bigint, null: false, default: 0)
      add(:critical_events, :bigint, null: false, default: 0)
      add(:major_events, :bigint, null: false, default: 0)
      add(:minor_events, :bigint, null: false, default: 0)
      add(:reviewed, :bigint, null: false, default: 0)
      add(:round1_approve_rate, :float)
      add(:quality, :map)
      add(:eligible_for, :text)
      add(:eligibility, :map)
      add(:harness_version, :text)
      add(:model_version, :text)
      add(:last_run_at, :utc_datetime_usec)
      add(:clock_started_at, :utc_datetime_usec)
      add(:tier_since, :utc_datetime_usec)
      add(:suspended_at, :utc_datetime_usec)
      add(:suspension, :map)
      add(:last_demoted_at, :utc_datetime_usec)
      add(:events_watermark, :utc_datetime_usec)
      add(:recent_events, {:array, :map}, null: false, default: [])
      add(:history, {:array, :map}, null: false, default: [])
      add(:computed_at, :utc_datetime_usec)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:trust_records, [:provider, :model],
        name: "trust_records_unique_subject_index"
      )
    )

    create table(:scheduler_changes, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:paused, :boolean, null: false)
      add(:actor, :text)
      add(:surface, :text)
      add(:at, :utc_datetime_usec, null: false, default: fragment("(now() AT TIME ZONE 'utc')"))
    end

    create table(:ticket_attention_spans, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:ticket_id, :text, null: false)
      add(:workspace_id, :text)
      add(:repo, :text)
      add(:cause, :text, null: false)
      add(:owner, :text, null: false)
      add(:owner_changed_at, :utc_datetime_usec)
      add(:owner_at_close, :text)
      add(:opened_at, :utc_datetime_usec, null: false)
      add(:cleared_at, :utc_datetime_usec)
      add(:cleared_by, :text)
      add(:derived, :boolean, null: false, default: false)
      add(:source, :text, null: false, default: "live")

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:ticket_attention_spans, [:ticket_id, :cause, :opened_at], unique: true))

    create(index(:ticket_attention_spans, [:workspace_id, :opened_at]))

    create(index(:ticket_attention_spans, [:cause, :opened_at]))

    create(index(:ticket_attention_spans, [:ticket_id, :cleared_at]))

    create table(:issues, primary_key: false) do
      add(:id, :text, null: false, primary_key: true)
      add(:title, :text, null: false)
      add(:description, :text, default: "")
      add(:acceptance, :text, default: "")
      add(:notes, :text, default: "")
      add(:qa_notes, :text, default: "")
      add(:deployment_notes, :text, default: "")
      add(:state, :text, null: false, default: "backlog")
      add(:close_reason, :text)
      add(:rank, :bigint, null: false)
      add(:rank_pinned, :boolean, null: false, default: false)
      add(:priority, :bigint, null: false, default: 2)
      add(:difficulty, :bigint)
      add(:issue_type, :text, null: false, default: "feature")
      add(:floor_priority, :bigint)
      add(:auto_close, :boolean, null: false, default: false)
      add(:acceptance_waived, :text)
      add(:tracker_type, :text, null: false, default: "none")
      add(:tracker_ref, :text)
      add(:tracker_context_type, :text)
      add(:tracker_context_ref, :text)
      add(:pr_ref, :text)
      add(:merger_url, :text)
      add(:merger_status, :map)
      add(:merger_checked_at, :utc_datetime_usec)
      add(:merge_watch, :map)
      add(:review_gate_state, :map)
      add(:attention_cause, :text)
      add(:attention_detail, :text)
      add(:attention_since, :utc_datetime_usec)
      add(:attention_owner, :text)
      add(:attention_owner_cause, :text)
      add(:attention_note, :text)
      add(:attention_owner_since, :utc_datetime_usec)
      add(:attention_resumed_at, :utc_datetime_usec)
      add(:attention_resume_attempts, :bigint, null: false, default: 0)
      add(:pr_opened_notified_ref, :text)
      add(:pr_opened_transitioned_ref, :text)
      add(:source_pr, :text)
      add(:pr_body, :text, default: "")
      add(:repo, :text)
      add(:target_branch, :text)
      add(:closed_at, :utc_datetime_usec)
      add(:verify_after_deploy, :boolean, null: false, default: false)
      add(:awaiting_verification_at, :utc_datetime_usec)
      add(:verification_outcome, :text)
      add(:verification_evidence, :text)
      add(:close_upstream_expected, :boolean)
      add(:tracker_snapshot, :map)
      add(:review_only, :boolean, default: false)
      add(:last_reviewed_sha, :text)
      add(:last_seen_comment_id, :text)
      add(:review_automation, :text)
      add(:last_reviewed_at, :utc_datetime)
      add(:posted_findings, {:array, :map}, default: [])
      add(:settled_threads, {:array, :map}, default: [])
      add(:review_count, :bigint, default: 0)
      add(:review_cap_escalated, :boolean, default: false)
      add(:last_verdict, :text)
      add(:last_verdict_sha, :text)
      add(:circuit_breaker_tripped, :boolean, default: false)
      add(:circuit_breaker_reason, :text)
      add(:circuit_breaker_sha, :text)
      add(:circuit_breaker_cleared_sha, :text)
      add(:skills, :map, default: %{})
      add(:implementer_account_id, :uuid)
      add(:implementer_family, :text)
      add(:provider_constraint, :map)
      add(:reviewer_family, :text)
      add(:permissions, {:array, :text}, null: false, default: [])
      add(:pending_merge, :map)

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(
        :workspace_id,
        references(:workspaces,
          column: :id,
          name: "issues_workspace_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: :restrict
        ),
        null: false
      )
    end

    create table(:pairing_requests, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:code, :text, null: false)
      add(:secret_hash, :text, null: false)
      add(:state, :text, null: false, default: "pending")
      add(:hostname, :text, null: false)
      add(:peer, :text, null: false)
      add(:name, :text)
      add(:labels, {:array, :text}, null: false, default: [])
      add(:max_workers, :bigint)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:approved_by, :text)
      add(:approved_at, :utc_datetime_usec)
      add(:resolved_at, :utc_datetime_usec)
      add(:node_id, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(unique_index(:pairing_requests, [:code], name: "pairing_requests_unique_code_index"))

    create table(:message_receipts, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:message_id, :uuid, null: false)
      add(:reader_ref, :text, null: false)
      add(:read_at, :utc_datetime_usec)
      add(:cleared_at, :utc_datetime_usec)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:message_receipts, [:message_id, :reader_ref],
        name: "message_receipts_unique_message_reader_index"
      )
    )

    create(index(:message_receipts, [:reader_ref, :cleared_at]))

    create table(:worker_prepush_steps, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:run_id, :uuid)
      add(:task_id, :text)
      add(:attempt, :bigint, null: false, default: 1)
      add(:position, :bigint, null: false, default: 0)
      add(:name, :text, null: false)
      add(:cmd, :text)
      add(:scope, :text)
      add(:status, :text, null: false)
      add(:exit_status, :bigint)
      add(:duration_ms, :bigint)
      add(:output, :text)
      add(:occurred_at, :utc_datetime_usec, null: false)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:worker_prepush_steps, [:run_id, :occurred_at]))

    create(index(:worker_prepush_steps, [:task_id]))

    create table(:review_coverage, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:task_id, :text, null: false)
      add(:mr_ref, :text, null: false)
      add(:head_sha, :text, null: false)
      add(:base_ref, :text, null: false)
      add(:net_diff_id, :text, null: false)
      add(:kind, :text, null: false)
      add(:source, :text, null: false)
      add(:round, :bigint)
      add(:derived_from, :uuid)

      add(:covered_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:review_coverage, [:mr_ref, :head_sha, :kind],
        name: "review_coverage_mr_head_kind_index"
      )
    )

    create(index(:review_coverage, [:task_id]))

    create table(:loop_pending_writes, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:kind, :text, null: false)
      add(:gist, :text, null: false)
      add(:diff, :text)
      add(:payload, :map, null: false, default: %{})
      add(:target_metric, :text)
      add(:baseline, :text)
      add(:context_cost_tokens, :bigint, null: false, default: 0)
      add(:evidence_count, :bigint, null: false, default: 0)
      add(:distinct_tasks, :bigint, null: false, default: 0)
      add(:incident_refs, {:array, :text}, null: false, default: [])
      add(:task_refs, {:array, :text}, null: false, default: [])
      add(:scope, :text, null: false, default: "fleet")
      add(:state, :text, null: false, default: "hypothesis")
      add(:fingerprint, :text, null: false)
      add(:category, :text)
      add(:target, :text)
      add(:difficulty, :bigint)
      add(:repo, :text)
      add(:origin, :text)
      add(:escalated_at, :utc_datetime_usec)
      add(:applied_at, :utc_datetime_usec)
      add(:rejection_reason, :text)
      add(:outcome_checked_at, :utc_datetime_usec)
      add(:outcome_delta, :map)
      add(:actor, :text)

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(
        :workspace_id,
        references(:workspaces,
          column: :id,
          name: "loop_pending_writes_workspace_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: :delete_all
        )
      )
    end

    create(
      index(:loop_pending_writes, [:fingerprint, :state],
        name: "loop_pending_writes_live_fingerprint_index",
        unique: true,
        where: "state IN ('hypothesis', 'proposed')"
      )
    )

    create(index(:loop_pending_writes, [:state]))

    create(index(:loop_pending_writes, [:fingerprint]))

    create table(:guardrail_subjects, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:position, :bigint, null: false, default: 0)
      add(:provider, :text)
      add(:family, :text)
      add(:model, :text)
      add(:tier, :text, null: false)
      add(:scope, :map)
      add(:overrides, :map)
      add(:pinned, :boolean, null: false, default: false)
      add(:reason, :text)
      add(:updated_by, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:permission_events, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:issue_id, :text, null: false)
      add(:permission, :text, null: false)
      add(:event, :text, null: false)
      add(:source, :text, null: false)
      add(:actor, :text)
      add(:reason, :text)
      add(:run_id, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:guardrail_events, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:run_id, :text, null: false)
      add(:task_id, :text)
      add(:provider, :text)
      add(:model, :text)
      add(:kind, :text, null: false)
      add(:severity, :text, null: false)
      add(:source, :text, null: false)
      add(:tool, :text)
      add(:detail, :text)
      add(:egress_event_id, :text)
      add(:fingerprint, :text, null: false)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:guardrail_events, [:run_id, :fingerprint],
        name: "guardrail_events_unique_run_fingerprint_index"
      )
    )

    create(index(:guardrail_events, [:run_id, :inserted_at]))

    create(index(:guardrail_events, [:task_id, :inserted_at]))

    create(index(:guardrail_events, [:provider, :model, :inserted_at]))

    create table(:provider_accounts, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
    end

    alter table(:provider_credentials) do
      modify(
        :provider_account_id,
        references(:provider_accounts,
          column: :id,
          name: "provider_credentials_provider_account_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: :delete_all
        )
      )
    end

    create(
      index(:provider_credentials, [:provider_account_id, :kind],
        name: "provider_credentials_unique_active_index",
        unique: true,
        where: "active = true"
      )
    )

    alter table(:provider_accounts) do
      add(:provider, :text, null: false)
      add(:slug, :text, null: false)
      add(:label, :text)
      add(:plan, :text)
      add(:provider_account_ref, :text)
      add(:provider_org_ref, :text)
      add(:identity_source, :text, null: false, default: "operator")
      add(:identity_verified_at, :utc_datetime)
      add(:max_concurrent, :bigint)
      add(:budget_split, :text, null: false, default: "queue")
      add(:quota_config, :map, default: %{})
      add(:endpoint_config, :map, default: %{})
      add(:enabled, :boolean, null: false, default: true)
      add(:merged_into_id, :uuid)
      add(:deleted_at, :utc_datetime)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:provider_accounts, [:provider, :slug],
        name: "provider_accounts_provider_slug_index"
      )
    )

    create table(:dependencies, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)

      add(
        :from_issue_id,
        references(:issues,
          column: :id,
          name: "dependencies_from_issue_id_fkey",
          type: :text,
          prefix: "public",
          on_delete: :restrict
        ),
        null: false
      )

      add(
        :to_issue_id,
        references(:issues,
          column: :id,
          name: "dependencies_to_issue_id_fkey",
          type: :text,
          prefix: "public",
          on_delete: :restrict
        ),
        null: false
      )

      add(:type, :text, null: false)
    end

    create(
      unique_index(:dependencies, [:from_issue_id, :to_issue_id, :type],
        name: "dependencies_unique_edge_index"
      )
    )

    alter table(:dependencies) do
      add(:created_by, :text)
      add(:notes, :text, default: "")

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:codex_quotas, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:provider_account_id, :uuid, null: false)
      add(:provider, :text, null: false, default: "codex")
      add(:plan, :text)
      add(:session_used_percent, :float)
      add(:session_reset_at, :utc_datetime)
      add(:weekly_used_percent, :float)
      add(:session_window_minutes, :bigint)
      add(:weekly_window_minutes, :bigint)
      add(:weekly_reset_at, :utc_datetime)
      add(:limit_reached, :boolean)
      add(:captured_at, :utc_datetime, null: false)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:codex_quotas, [:provider_account_id, :provider],
        name: "codex_quotas_account_provider_index"
      )
    )

    create table(:workflow_machine_states, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:workflow_module, :text, null: false)
      add(:task_id, :text, null: false)
      add(:vars, :map, default: %{})
      add(:current_step, :text, null: false, default: "__pending__")
      add(:status, :text, null: false, default: "idle")
      add(:completed_steps, {:array, :text}, null: false, default: [])
      add(:state, :map, null: false, default: %{})
      add(:error_reason, :text)

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:join_tokens, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:token_hash, :text, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:name, :text)
      add(:labels, {:array, :text}, null: false, default: [])
      add(:max_workers, :bigint)
      add(:kind, :text, null: false, default: "machine")
      add(:created_by, :text)
      add(:used_at, :utc_datetime_usec)
      add(:used_by_node, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(unique_index(:join_tokens, [:token_hash], name: "join_tokens_unique_token_hash_index"))

    create table(:replay_runs, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:task_id, :text, null: false)
      add(:workspace_id, :text)
      add(:repo, :text)
      add(:difficulty, :bigint)
      add(:issue_type, :text)
      add(:provider, :text, null: false)
      add(:account_id, :text)
      add(:model, :text, null: false)
      add(:pool, :text)
      add(:thinking, :text)
      add(:reviewer_provider, :text)
      add(:reviewer_account_id, :text)
      add(:reviewer_model, :text)
      add(:reviewer_pool, :text)
      add(:reviewer_thinking, :text)
      add(:live_provider, :text)
      add(:live_model, :text)
      add(:base_sha, :text)
      add(:known_good_sha, :text)
      add(:provenance, :text)
      add(:state, :text, null: false)
      add(:reason, :text)
      add(:verdict, :text)
      add(:converged, :boolean)
      add(:criteria_total, :bigint)
      add(:criteria_unmet, :bigint)
      add(:tests, :text)
      add(:file_overlap, :float)
      add(:line_overlap, :float)
      add(:files, {:array, :text}, null: false, default: [])
      add(:admission, {:array, :map}, null: false, default: [])
      add(:runs, :map, null: false, default: %{})
      add(:started_at, :utc_datetime_usec, null: false)
      add(:deadline_at, :utc_datetime_usec, null: false)
      add(:finished_at, :utc_datetime_usec)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:replay_runs, [:state]))

    create(index(:replay_runs, [:task_id]))

    create(index(:replay_runs, [:provider, :model, :difficulty, :issue_type]))

    create table(:workspace_provider_accounts, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:provider, :text, null: false)
      add(:share, :bigint)
      add(:weight, :bigint, null: false, default: 1)
      add(:implementer_position, :bigint)
      add(:reviewer_position, :bigint)

      add(
        :workspace_id,
        references(:workspaces,
          column: :id,
          name: "workspace_provider_accounts_workspace_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: :delete_all
        ),
        null: false
      )
    end

    create(
      unique_index(:workspace_provider_accounts, [:workspace_id, :provider],
        name: "workspace_provider_accounts_workspace_provider_index"
      )
    )

    alter table(:workspace_provider_accounts) do
      add(
        :provider_account_id,
        references(:provider_accounts,
          column: :id,
          name: "workspace_provider_accounts_provider_account_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: :delete_all
        ),
        null: false
      )
    end

    create table(:installation_settings, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:local_cap_advisory, :text)
      add(:credential_watchdog_adapters, {:array, :text})
      add(:credential_watchdog_interval_ms, :bigint)
      add(:credential_watchdog_recovery_interval_ms, :bigint)
      add(:board_autopilot_paused, :boolean)
      add(:board_autopilot_paused_at, :utc_datetime_usec)
      add(:board_autopilot_paused_by, :text)
      add(:provider_pauses, :map)
      add(:capability_matrix, {:array, :map})
      add(:competence_matrix, {:array, :map})
      add(:competence_matrix_candidate, {:array, :map})
      add(:competence_matrix_previous, {:array, :map})
      add(:quota_providers_shown, {:array, :text})
      add(:quota_providers_hidden, {:array, :text})
      add(:output_offload_enabled, :boolean)
      add(:scheduling_epic_floors_enabled, :boolean)
      add(:scheduling_max_lifted_in_flight, :bigint)
      add(:scheduling_finish_first, :boolean)
      add(:scheduling_finish_first_max_wait_hours, :bigint)
      add(:dashboard_dismissed_update_version, :text)
      add(:dashboard_dismissed_deploy, :text)
      add(:first_run_wizard, :text)
      add(:nodes_public_url, :text)
      add(:nodes_allow_public_endpoint, :boolean)
      add(:nodes_join_token_ttl_minutes, :bigint)
      add(:nodes_fence_after_s, :bigint)
      add(:nodes_lost_after_s, :bigint)
      add(:nodes_local_max_workers, :bigint)
      add(:nodes_registry, :text)
      add(:nodes_chart_ref, :text)
      add(:nodes_registry_username, :text)
      add(:nodes_registry_password, :binary)
      add(:nodes_registry_insecure, :boolean)
      add(:nodes_registry_public_ok, :boolean)
      add(:nodes_registry_publish_timeout_ms, :bigint)
      add(:nodes_registry_pull_username, :text)
      add(:nodes_registry_pull_password, :binary)
      add(:machine_derate, :map)
      add(:worker_cli_versions, :map)
      add(:worker_cli_manual, {:array, :text})
      add(:worker_cli_set_hold, :text)
      add(:worker_image_local_published, :boolean)
      add(:coordinator_instructions, :text)
      add(:coordinator_first_run_completed, :boolean)
      add(:crash_reporting_enabled, :boolean)
      add(:crash_reporting_install_id, :text)
      add(:boundary_mode, :boolean)
      add(:boundary_registry_prefix, :text)

      add(:created_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:skills_usage, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:materialize_count, :bigint, null: false, default: 0)
      add(:invoke_count, :bigint, null: false, default: 0)
      add(:patch_count, :bigint, null: false, default: 0)
      add(:last_materialized_at, :utc_datetime)
      add(:last_invoked_at, :utc_datetime)
      add(:last_patched_at, :utc_datetime)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(
        :skill_id,
        references(:skills,
          column: :id,
          name: "skills_usage_skill_id_fkey",
          type: :uuid,
          prefix: "public",
          on_delete: :delete_all
        ),
        null: false
      )
    end

    create(unique_index(:skills_usage, [:skill_id], name: "skills_usage_unique_skill_index"))

    create table(:egress_events, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:run_id, :text, null: false)
      add(:task_id, :text)
      add(:host, :text, null: false)
      add(:port, :bigint, null: false)
      add(:decision, :text, null: false)
      add(:policy_verdict, :text, null: false)
      add(:mode, :text, null: false)
      add(:reason, :text, null: false)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:egress_events, [:run_id, :inserted_at]))

    create(index(:egress_events, [:task_id, :inserted_at]))

    create table(:loop_pending_writes_versions, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:version_action_inputs, :map, null: false)
      add(:evidence_count, :bigint, null: false, default: 0)
      add(:distinct_tasks, :bigint, null: false, default: 0)
      add(:state, :text, null: false, default: "hypothesis")
      add(:actor, :text)

      add(
        :version_source_id,
        references(:loop_pending_writes,
          column: :id,
          name: "loop_pending_writes_versions_version_source_id_fkey",
          type: :uuid,
          prefix: "public"
        ),
        null: false
      )

      add(:changes, :map)

      add(:version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:account_logins, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:login_id, :text)
      add(:provider, :text, null: false)
      add(:account, :text, null: false)
      add(:provider_account_id, :text)
      add(:started_by, :text)
      add(:started_at, :utc_datetime_usec, null: false)
      add(:ended_at, :utc_datetime_usec, null: false)
      add(:outcome, :text, null: false)
      add(:reason, :text)
      add(:fingerprint, :text)
      add(:transcript, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:issues_versions, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:version_action_inputs, :map, null: false)
      add(:actor, :text)

      add(
        :version_source_id,
        references(:issues,
          column: :id,
          name: "issues_versions_version_source_id_fkey",
          type: :text,
          prefix: "public"
        ),
        null: false
      )

      add(:changes, :map)

      add(:version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:node_events, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:node_id, :text)
      add(:kind, :text, null: false)
      add(:actor, :text)
      add(:detail, :map, null: false, default: %{})
      add(:remote_addr_hint, :text)
      add(:at, :utc_datetime_usec, null: false)
    end

    create table(:review_gate_rounds, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:task_id, :text, null: false)
      add(:run_id, :uuid)
      add(:round, :bigint, null: false)
      add(:fix_round_attempt, :bigint, null: false, default: 0)
      add(:role, :text, null: false)
      add(:verdict, :text)
      add(:findings, :text)
      add(:finding_count, :bigint)
      add(:reviewer_model, :text)
      add(:reviewer_tier, :text)
      add(:reviewer_provider, :text)
      add(:reviewer_family, :text)
      add(:implementer_family, :text)
      add(:same_family_fallback, :boolean)
      add(:same_family_fallback_reason, :text)
      add(:cost_usd, :float)
      add(:criteria_total, :bigint)
      add(:criteria_unmet, :bigint)
      add(:finding_ids, :text)
      add(:dispositions, :text)
      add(:undispositioned_count, :bigint)
      add(:disposition_source, :text)
      add(:converged, :boolean, null: false, default: false)
      add(:commit_gate, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:review_gate_rounds, [:task_id, :inserted_at]))

    create(index(:review_gate_rounds, [:task_id, :round]))

    create(index(:review_gate_rounds, [:task_id, :fix_round_attempt, :round]))

    create table(:nodes, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:name, :text, null: false)
      add(:status, :text, null: false, default: "active")
      add(:kind, :text, null: false, default: "machine")
      add(:labels, {:array, :text}, null: false, default: [])
      add(:workspace_ids, {:array, :text}, null: false, default: [])
      add(:allow_unenforced_network, :boolean, null: false, default: false)
      add(:max_workers, :bigint)
      add(:credential_hash, :text)
      add(:credential_prefix, :text)
      add(:previous_credential_hash, :text)
      add(:previous_valid_until, :utc_datetime_usec)
      add(:rotated_at, :utc_datetime_usec)
      add(:enrolled_at, :utc_datetime_usec, null: false)
      add(:upgrade_pending_to, :text)
      add(:upgrade_refused_reason, :text)
      add(:revoked_at, :utc_datetime_usec)
      add(:last_seen_at, :utc_datetime_usec)
      add(:join_token_id, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(unique_index(:nodes, [:name], name: "nodes_unique_name_index"))

    create table(:worker_runs, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:task_id, :text, null: false)
      add(:task_title, :text)
      add(:repo, :text, null: false)
      add(:workspace_id, :text)
      add(:kind, :text, null: false, default: "implement")
      add(:state, :text, null: false, default: "starting")
      add(:outcome, :text)
      add(:model, :text)
      add(:provider, :text)
      add(:provider_fallback, :text)
      add(:resume_fallback, :text)
      add(:harness_version, :text)
      add(:image_ref, :text)
      add(:image_fallback, :text)
      add(:cli_set, :text)
      add(:provider_account_id, :uuid)
      add(:node_id, :uuid)
      add(:stdout_offset, :bigint)
      add(:model_family, :text)
      add(:routing_decision, :map)
      add(:guardrail_decision, :map)
      add(:started_at, :utc_datetime_usec, null: false)
      add(:completed_at, :utc_datetime_usec)
      add(:exit_code, :bigint)
      add(:output_lines, {:array, :text}, default: [])
      add(:failure_reason, :text)
      add(:failure_summary, :text)
      add(:resumed_from_run_id, :uuid)
      add(:mr_ref, :text)
      add(:merger_url, :text)
      add(:session_id, :text)
      add(:config_dir, :text)
      add(:cgroup_scopes, {:array, :text})
      add(:os_pid, :bigint)
      add(:os_pgid, :bigint)
      add(:os_started_at, :utc_datetime)
      add(:resolved_skills, {:array, :map}, default: [])
      add(:standing_orders_digest, :text)
      add(:routing_policy, :text)
      add(:floor_clamped, :boolean)
      add(:model_tier, :text)
      add(:thinking, :text)
      add(:difficulty_at_dispatch, :bigint)
      add(:prompt_sha256, :text)
      add(:result_subtype, :text)
      add(:result_is_error, :boolean)
      add(:result_message, :text)
      add(:stop_category, :text)
      add(:base_task_id, :text)
      add(:role, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:worker_runs, [:workspace_id, :state, :started_at]))

    create(index(:worker_runs, [:task_id, :started_at]))

    create(index(:worker_runs, [:started_at]))

    create(index(:worker_runs, [:stop_category]))

    create table(:system_alerts, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:kind, :text, null: false)
      add(:key, :text, null: false)
      add(:workspace_id, :text)
      add(:subject, :text)
      add(:detail, :text, null: false, default: "")
      add(:owner, :text, null: false, default: "operator")
      add(:raised_at, :utc_datetime_usec, null: false)
      add(:last_raised_at, :utc_datetime_usec, null: false)
      add(:raise_count, :bigint, null: false, default: 1)
      add(:cleared_at, :utc_datetime_usec)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:gate_resolutions, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:task_id, :text, null: false)
      add(:workspace_id, :text)
      add(:gate, :text, null: false, default: "review_gate")
      add(:decision, :text, null: false)
      add(:reasoning, :text, null: false)
      add(:actor, :text, null: false, default: "coordinator")
      add(:round, :bigint)
      add(:fix_round_attempt, :bigint)
      add(:head_sha, :text)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:gate_resolutions, [:task_id, :inserted_at]))

    create(index(:gate_resolutions, [:workspace_id, :inserted_at]))

    create table(:cli_version_events, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:kind, :text, null: false)
      add(:cli, :text, null: false)
      add(:from_version, :text)
      add(:to_version, :text)
      add(:detail, :map)
      add(:at, :utc_datetime_usec, null: false, default: fragment("(now() AT TIME ZONE 'utc')"))
    end
  end

  defp drop_resources do
    drop(table(:cli_version_events))

    drop_if_exists(index(:gate_resolutions, [:workspace_id, :inserted_at]))

    drop_if_exists(index(:gate_resolutions, [:task_id, :inserted_at]))

    drop(table(:gate_resolutions))

    drop(table(:system_alerts))

    drop_if_exists(index(:worker_runs, [:stop_category]))

    drop_if_exists(index(:worker_runs, [:started_at]))

    drop_if_exists(index(:worker_runs, [:task_id, :started_at]))

    drop_if_exists(index(:worker_runs, [:workspace_id, :state, :started_at]))

    drop(table(:worker_runs))

    drop_if_exists(unique_index(:nodes, [:name], name: "nodes_unique_name_index"))

    drop(table(:nodes))

    drop_if_exists(index(:review_gate_rounds, [:task_id, :fix_round_attempt, :round]))

    drop_if_exists(index(:review_gate_rounds, [:task_id, :round]))

    drop_if_exists(index(:review_gate_rounds, [:task_id, :inserted_at]))

    drop(table(:review_gate_rounds))

    drop(table(:node_events))

    drop(constraint(:issues_versions, "issues_versions_version_source_id_fkey"))

    drop(table(:issues_versions))

    drop(table(:account_logins))

    drop(
      constraint(
        :loop_pending_writes_versions,
        "loop_pending_writes_versions_version_source_id_fkey"
      )
    )

    drop(table(:loop_pending_writes_versions))

    drop_if_exists(index(:egress_events, [:task_id, :inserted_at]))

    drop_if_exists(index(:egress_events, [:run_id, :inserted_at]))

    drop(table(:egress_events))

    drop(constraint(:skills_usage, "skills_usage_skill_id_fkey"))

    drop_if_exists(
      unique_index(:skills_usage, [:skill_id], name: "skills_usage_unique_skill_index")
    )

    drop(table(:skills_usage))

    drop(table(:installation_settings))

    drop(
      constraint(
        :workspace_provider_accounts,
        "workspace_provider_accounts_provider_account_id_fkey"
      )
    )

    drop(
      constraint(:workspace_provider_accounts, "workspace_provider_accounts_workspace_id_fkey")
    )

    alter table(:workspace_provider_accounts) do
      remove(:provider_account_id)
    end

    drop_if_exists(
      unique_index(:workspace_provider_accounts, [:workspace_id, :provider],
        name: "workspace_provider_accounts_workspace_provider_index"
      )
    )

    drop(table(:workspace_provider_accounts))

    drop_if_exists(index(:replay_runs, [:provider, :model, :difficulty, :issue_type]))

    drop_if_exists(index(:replay_runs, [:task_id]))

    drop_if_exists(index(:replay_runs, [:state]))

    drop(table(:replay_runs))

    drop_if_exists(
      unique_index(:join_tokens, [:token_hash], name: "join_tokens_unique_token_hash_index")
    )

    drop(table(:join_tokens))

    drop(table(:workflow_machine_states))

    drop_if_exists(
      unique_index(:codex_quotas, [:provider_account_id, :provider],
        name: "codex_quotas_account_provider_index"
      )
    )

    drop(table(:codex_quotas))

    drop(constraint(:dependencies, "dependencies_to_issue_id_fkey"))

    drop(constraint(:dependencies, "dependencies_from_issue_id_fkey"))

    alter table(:dependencies) do
      remove(:updated_at)
      remove(:created_at)
      remove(:notes)
      remove(:created_by)
    end

    drop_if_exists(
      unique_index(:dependencies, [:from_issue_id, :to_issue_id, :type],
        name: "dependencies_unique_edge_index"
      )
    )

    drop(table(:dependencies))

    drop_if_exists(
      unique_index(:provider_accounts, [:provider, :slug],
        name: "provider_accounts_provider_slug_index"
      )
    )

    alter table(:provider_accounts) do
      remove(:updated_at)
      remove(:inserted_at)
      remove(:deleted_at)
      remove(:merged_into_id)
      remove(:enabled)
      remove(:endpoint_config)
      remove(:quota_config)
      remove(:budget_split)
      remove(:max_concurrent)
      remove(:identity_verified_at)
      remove(:identity_source)
      remove(:provider_org_ref)
      remove(:provider_account_ref)
      remove(:plan)
      remove(:label)
      remove(:slug)
      remove(:provider)
    end

    drop_if_exists(
      index(:provider_credentials, [:provider_account_id, :kind],
        name: "provider_credentials_unique_active_index"
      )
    )

    drop(constraint(:provider_credentials, "provider_credentials_provider_account_id_fkey"))

    alter table(:provider_credentials) do
      modify(:provider_account_id, :uuid)
    end

    drop(table(:provider_accounts))

    drop_if_exists(index(:guardrail_events, [:provider, :model, :inserted_at]))

    drop_if_exists(index(:guardrail_events, [:task_id, :inserted_at]))

    drop_if_exists(index(:guardrail_events, [:run_id, :inserted_at]))

    drop_if_exists(
      unique_index(:guardrail_events, [:run_id, :fingerprint],
        name: "guardrail_events_unique_run_fingerprint_index"
      )
    )

    drop(table(:guardrail_events))

    drop(table(:permission_events))

    drop(table(:guardrail_subjects))

    drop_if_exists(index(:loop_pending_writes, [:fingerprint]))

    drop_if_exists(index(:loop_pending_writes, [:state]))

    drop_if_exists(
      index(:loop_pending_writes, [:fingerprint, :state],
        name: "loop_pending_writes_live_fingerprint_index"
      )
    )

    drop(constraint(:loop_pending_writes, "loop_pending_writes_workspace_id_fkey"))

    drop(table(:loop_pending_writes))

    drop_if_exists(index(:review_coverage, [:task_id]))

    drop_if_exists(
      unique_index(:review_coverage, [:mr_ref, :head_sha, :kind],
        name: "review_coverage_mr_head_kind_index"
      )
    )

    drop(table(:review_coverage))

    drop_if_exists(index(:worker_prepush_steps, [:task_id]))

    drop_if_exists(index(:worker_prepush_steps, [:run_id, :occurred_at]))

    drop(table(:worker_prepush_steps))

    drop_if_exists(index(:message_receipts, [:reader_ref, :cleared_at]))

    drop_if_exists(
      unique_index(:message_receipts, [:message_id, :reader_ref],
        name: "message_receipts_unique_message_reader_index"
      )
    )

    drop(table(:message_receipts))

    drop_if_exists(
      unique_index(:pairing_requests, [:code], name: "pairing_requests_unique_code_index")
    )

    drop(table(:pairing_requests))

    drop(constraint(:issues, "issues_workspace_id_fkey"))

    drop(table(:issues))

    drop_if_exists(index(:ticket_attention_spans, [:ticket_id, :cleared_at]))

    drop_if_exists(index(:ticket_attention_spans, [:cause, :opened_at]))

    drop_if_exists(index(:ticket_attention_spans, [:workspace_id, :opened_at]))

    drop_if_exists(index(:ticket_attention_spans, [:ticket_id, :cause, :opened_at]))

    drop(table(:ticket_attention_spans))

    drop(table(:scheduler_changes))

    drop_if_exists(
      unique_index(:trust_records, [:provider, :model],
        name: "trust_records_unique_subject_index"
      )
    )

    drop(table(:trust_records))

    drop(table(:codex_quota_snapshots))

    drop_if_exists(index(:sessions, [:issue_id], name: "sessions_live_issue_binding_index"))

    drop_if_exists(index(:sessions, [:issue_id]))

    drop_if_exists(index(:sessions, [:resumed_from_id]))

    drop_if_exists(index(:sessions, [:provider_session_id]))

    drop_if_exists(index(:sessions, [:kind]))

    drop_if_exists(index(:sessions, [:status]))

    drop_if_exists(index(:sessions, [:scope_unit]))

    drop(table(:sessions))

    drop_if_exists(index(:events, [:occurred_at]))

    drop_if_exists(index(:events, [:workspace_id, :seq]))

    drop(table(:events))

    drop_if_exists(
      unique_index(:anthropic_quotas, [:provider_account_id, :provider],
        name: "anthropic_quotas_account_provider_index"
      )
    )

    drop(table(:anthropic_quotas))

    drop(table(:dependencies_versions))

    drop_if_exists(index(:ticket_transitions, [:ticket_id, :at, :to_state]))

    drop_if_exists(index(:ticket_transitions, [:workspace_id, :at]))

    drop_if_exists(index(:ticket_transitions, [:to_state, :at]))

    drop_if_exists(index(:ticket_transitions, [:ticket_id, :at]))

    drop(table(:ticket_transitions))

    drop_if_exists(
      unique_index(:cloud_code_quotas, [:provider_account_id, :provider],
        name: "cloud_code_quotas_account_provider_index"
      )
    )

    drop(table(:cloud_code_quotas))

    drop(table(:provider_credentials))

    drop_if_exists(
      index(:provider_account_migration_backups, [:migration_id],
        name: "provider_account_migration_backups_migration_id_index"
      )
    )

    drop(
      constraint(
        :provider_account_migration_backups,
        "provider_account_migration_backups_workspace_id_fkey"
      )
    )

    drop(table(:provider_account_migration_backups))

    drop(table(:workspaces_versions))

    drop_if_exists(index(:external_review_records, [:status, :started_at]))

    drop_if_exists(index(:external_review_records, [:pr_ref]))

    drop_if_exists(index(:external_review_records, [:workspace_id, :started_at]))

    drop(table(:external_review_records))

    drop_if_exists(index(:worker_run_steps, [:source]))

    drop_if_exists(index(:worker_run_steps, [:name]))

    drop_if_exists(index(:worker_run_steps, [:run_id, :occurred_at]))

    drop(table(:worker_run_steps))

    drop_if_exists(index(:skills, [:name], name: "skills_unique_global_name_index"))

    drop(constraint(:skills, "skills_workspace_id_fkey"))

    drop_if_exists(
      unique_index(:skills, [:name, :workspace_id], name: "skills_unique_name_index")
    )

    drop(table(:skills))

    drop(table(:skills_versions))

    drop_if_exists(index(:usage_events, [:session_id]))

    drop_if_exists(index(:usage_events, [:provider_account_id, :occurred_at]))

    drop_if_exists(index(:usage_events, [:source, :occurred_at]))

    drop_if_exists(index(:usage_events, [:base_task_id, :occurred_at]))

    drop_if_exists(index(:usage_events, [:task_id, :occurred_at]))

    drop_if_exists(index(:usage_events, [:workspace_id, :occurred_at]))

    drop(table(:usage_events))

    drop_if_exists(index(:messages, [:workspace_id, :to_ref, :cleared_at]))

    drop_if_exists(index(:messages, [:workspace_id, :to_ref, :read_at]))

    drop(table(:messages))

    drop(table(:quota_snapshots))

    drop(table(:workspaces))

    drop_if_exists(index(:flake_events, [:recorded_at]))

    drop_if_exists(index(:flake_events, [:repo, :test_file, :test_line]))

    drop_if_exists(index(:flake_events, [:repo, :signature]))

    drop_if_exists(index(:flake_events, [:task_id]))

    drop(table(:flake_events))
  end

  # What SQLite's frozen history has that the resources do not describe, found
  # by diffing the migrated SQLite schema against the generated baseline
  # (tables, columns, indexes by columns/uniqueness/predicate, foreign keys,
  # CHECKs): the three plain-Ecto tables, the indexes and constraints that were
  # hand-written, and one self-referencing foreign key. Portable DSL where it
  # exists; raw SQL where it does not.
  #
  # Left out on purpose: `usage_events_cast_*_index`, SQLite expression indexes
  # over `CAST(col AS TEXT)` for its text-typed timestamps (Postgres compares
  # real timestamps with the ordinary `usage_events_*_occurred_at` indexes).
  defp create_schema_beyond_the_resources do
    # `Wardmast.Preview.Lease`, `Wardmast.Attachments.Attachment`,
    # `Wardmast.Screenshots.CaptureRecord`: Ecto schemas, not Ash resources,
    # so `generate_migrations` does not see them. Their migrations were
    # already portable.
    create table(:preview_leases, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:repo, :text, null: false)
      add(:task_id, :text, null: false)
      add(:workspace_id, :text)
      add(:port, :integer)
      add(:status, :text, null: false)
      add(:os_pid, :integer)
      add(:url, :text)
      add(:log_path, :text)
      add(:checkout_path, :text)
      add(:checkout_kind, :text)
      add(:checkout_note, :text)
      add(:error, :text)
      add(:started_at, :utc_datetime_usec)
      add(:touched_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:preview_leases, [:repo, :task_id]))
    create(unique_index(:preview_leases, [:port]))

    create table(:ticket_attachments, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:task_id, :text, null: false)
      add(:workspace_id, :text, null: false)
      add(:filename, :text)
      add(:caption, :text)
      add(:content_type, :text, null: false)
      add(:byte_size, :integer, null: false)
      add(:width, :integer)
      add(:height, :integer)
      add(:sha256, :text, null: false)
      add(:source, :text, null: false)
      add(:role, :text)
      add(:shot_id, :text)
      add(:viewport, :text)
      add(:theme, :text)
      add(:capture_id, :text)
      add(:head_sha, :text)
      add(:base_sha, :text)
      add(:pruned_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:ticket_attachments, [:task_id, :inserted_at]))
    create(index(:ticket_attachments, [:workspace_id, :sha256]))

    create table(:screenshot_captures, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:task_id, :text, null: false)
      add(:workspace_id, :text)
      add(:head_sha, :text, null: false)
      add(:base_sha, :text, null: false)
      add(:plan_hash, :text)
      add(:config_hash, :text, null: false)
      add(:state, :text, null: false)
      add(:reason, :text)
      add(:failure_code, :text)
      add(:pair_count, :integer)
      add(:out_dir, :text)
      add(:finished_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:screenshot_captures, [:task_id, :inserted_at]))
    create(index(:screenshot_captures, [:task_id, :state]))

    # Indexes the resources do not declare.
    create(index(:account_logins, [:provider, :account, :ended_at]))
    create(index(:cli_version_events, [:cli, :at]))
    create(index(:codex_quota_snapshots, [:provider_account_id, :captured_at]))
    create(index(:dependencies_versions, [:from_issue_id]))
    create(index(:dependencies_versions, [:to_issue_id]))
    create(index(:dependencies_versions, [:version_source_id]))
    create(index(:guardrail_subjects, [:position]))
    create(index(:issues_versions, [:version_inserted_at]))
    create(index(:loop_pending_writes_versions, [:version_source_id]))
    create(index(:messages, [:task_ref, :escalation_kind]))
    create(index(:node_events, [:at]))
    create(index(:node_events, [:node_id, :at]))
    create(index(:pairing_requests, [:state, :expires_at]))
    create(index(:permission_events, [:issue_id, :inserted_at]))

    create(
      index(:quota_snapshots, [:provider_account_id, :bucket, :window, :captured_at],
        name: "quota_snapshots_provid_bucket_window_captur_index"
      )
    )

    create(index(:quota_snapshots, [:provider_account_id, :captured_at]))
    create(index(:quota_snapshots, [:provider_account_id, :window, :captured_at]))
    create(index(:scheduler_changes, [:at]))
    create(index(:system_alerts, [:cleared_at, :raised_at]))
    create(index(:usage_events, [:worker_run_id]))
    create(index(:worker_runs, [:base_task_id, :started_at]))
    create(index(:worker_runs, [:node_id]))
    create(index(:worker_runs, [:provider]))

    # At most one active alert per (kind, key).
    create(
      unique_index(:system_alerts, [:kind, :key],
        name: :system_alerts_one_active_per_kind_key,
        where: "cleared_at IS NULL"
      )
    )

    # `installation_settings` holds one row, ever (20261117210000).
    execute(
      "CREATE UNIQUE INDEX installation_settings_singleton_index ON installation_settings ((1))"
    )

    # 20261002120000: `issues.floor_priority` is NULL or 1..3.
    create(
      constraint(:issues, :issues_floor_priority_range,
        check: "floor_priority IS NULL OR (floor_priority >= 1 AND floor_priority <= 3)"
      )
    )

    # 20260914012526: a mechanical review row points at the row it derives from.
    execute(
      "ALTER TABLE review_coverage ADD CONSTRAINT review_coverage_derived_from_fkey " <>
        "FOREIGN KEY (derived_from) REFERENCES review_coverage (id)"
    )
  end

  defp drop_schema_beyond_the_resources do
    drop(table(:screenshot_captures))
    drop(table(:ticket_attachments))
    drop(table(:preview_leases))
    # The rest goes with the resources' tables.
  end

  # SQLite orders a ticket's rows that share an `at` by `rowid`
  # (`Wardmast.Tasks.TicketTransition` `seq`, the invariant test's tiebreak);
  # Postgres has no rowid, so the table carries an identity column for it.
  # The resource's `seq` attribute (Postgres build only) reads it.
  defp add_ticket_transitions_seq do
    execute("ALTER TABLE ticket_transitions ADD COLUMN seq bigint GENERATED ALWAYS AS IDENTITY")
  end

  @transition_name """
  CASE
    WHEN NEW.state = 'queued' AND OLD.state = 'backlog' THEN 'promote'
    WHEN NEW.state = 'queued' AND OLD.state IN ('active', 'merging') THEN 'requeue'
    WHEN NEW.state = 'queued' AND OLD.state IN ('closed', 'verifying') THEN 'reopen'
    WHEN NEW.state = 'backlog' AND OLD.state IN ('queued', 'active', 'merging') THEN 'demote'
    WHEN NEW.state = 'active' AND OLD.state IN ('backlog', 'queued') THEN 'start'
    WHEN NEW.state = 'active' AND OLD.state = 'merging' THEN 'return_to_work'
    WHEN NEW.state = 'merging' AND OLD.state = 'active' THEN 'open_pr'
    WHEN NEW.state = 'verifying' AND OLD.state IN ('active', 'merging') THEN 'await_verification'
    WHEN NEW.state = 'closed' THEN 'close'
    ELSE 'unnamed'
  END
  """

  @columns "ticket_id, workspace_id, repo, from_state, to_state, transition, close_reason, at, source"

  # The database's clock as the `utc_datetime_usec` column stores it (a
  # `timestamp` without a zone, in UTC). `clock_timestamp()`, not `now()`:
  # SQLite's `strftime('now')` reads the clock per statement, while `now()` is
  # the start of the surrounding transaction, which would stamp every row of
  # a long transaction (a test sandbox, a batch) with one instant, earlier
  # than the `created_at` Ash stamped.
  @now "(clock_timestamp() AT TIME ZONE 'utc')"

  # The same rules as the SQLite triggers, statement for statement:
  #
  #   * insert: one `create` row at the ticket's `created_at`;
  #   * a change of `state`: a row named from the `(from, to)` pair, at the
  #     write's own `updated_at` when the writer moved it, else the database
  #     clock — and never earlier than the ticket's previous row (`GREATEST`
  #     skips the NULL a first row's `max(at)` gives), so a ticket's rows
  #     sort by `at` in the order they were written.
  #
  # `id` is the column's `uuid_generate_v7()` default, `seq` the identity.
  # A trigger function runs inside the writing statement, so the state and
  # its row commit together or not at all, whichever writer (Ash, a raw
  # UPDATE, the Dolt importer) made the change.
  defp create_ticket_transition_triggers do
    execute("""
    CREATE FUNCTION ticket_transitions_on_issue_insert() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO ticket_transitions (#{@columns})
      VALUES (
        NEW.id, NEW.workspace_id, NEW.repo,
        NULL, NEW.state, 'create',
        CASE WHEN NEW.state = 'closed' THEN NEW.close_reason END,
        COALESCE(NEW.created_at, #{@now}),
        'live'
      );
      RETURN NULL;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER ticket_transitions_on_issue_insert
    AFTER INSERT ON issues
    FOR EACH ROW EXECUTE FUNCTION ticket_transitions_on_issue_insert()
    """)

    execute("""
    CREATE FUNCTION ticket_transitions_on_issue_state_update() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO ticket_transitions (#{@columns})
      VALUES (
        NEW.id, NEW.workspace_id, NEW.repo,
        OLD.state, NEW.state, #{@transition_name},
        CASE WHEN NEW.state = 'closed' THEN NEW.close_reason END,
        GREATEST(
          CASE
            WHEN NEW.updated_at IS NOT NULL AND NEW.updated_at IS DISTINCT FROM OLD.updated_at
              THEN NEW.updated_at
            ELSE #{@now}
          END,
          (SELECT max(at) FROM ticket_transitions WHERE ticket_id = NEW.id)
        ),
        'live'
      );
      RETURN NULL;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER ticket_transitions_on_issue_state_update
    AFTER UPDATE OF state ON issues
    FOR EACH ROW WHEN (OLD.state IS DISTINCT FROM NEW.state)
    EXECUTE FUNCTION ticket_transitions_on_issue_state_update()
    """)
  end

  defp drop_ticket_transition_triggers do
    execute("DROP TRIGGER IF EXISTS ticket_transitions_on_issue_state_update ON issues")
    execute("DROP TRIGGER IF EXISTS ticket_transitions_on_issue_insert ON issues")
    execute("DROP FUNCTION IF EXISTS ticket_transitions_on_issue_state_update()")
    execute("DROP FUNCTION IF EXISTS ticket_transitions_on_issue_insert()")
  end
end

