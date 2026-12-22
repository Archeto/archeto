defmodule ArchetoWeb.SettingsLiveTest do
  @moduledoc """
  `/settings` (bd-3tnoi9): the install-wide settings in one place — the
  scheduler's autopilot switch, the credential watchdog's
  adapters and intervals, the theme switcher, and a read-only About section.

  Every save goes through `ArchetoWeb.InstallationSettings` (the board's cap
  form shares it), so a bad value is refused before anything is written.
  """
  use ArchetoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Archeto.DataCase, only: [put_app_env: 3]

  alias Archeto.Board.Autopilot
  alias Archeto.Settings

  setup do
    Autopilot.resume(Autopilot)
    reset_settings()

    # Settings writes live in the test's sandbox transaction and roll back.
    on_exit(fn -> Autopilot.pause(Autopilot) end)

    :ok
  end

  defp reset_settings do
    {:ok, _} = Settings.set_credential_watchdog_adapters(nil)
    {:ok, _} = Settings.set_credential_watchdog_interval_ms(nil)
    {:ok, _} = Settings.set_credential_watchdog_recovery_interval_ms(nil)
    {:ok, _} = Settings.set_output_offload_enabled(nil)
  end

  defp live_settings(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings")
    view
  end

  defp submit(view, form, params), do: view |> form(form, params) |> render_submit()

  describe "output-offload switch" do
    test "ships off, and the buttons turn it on, off and back to the default", %{conn: conn} do
      view = live_settings(conn)
      assert has_element?(view, "#settings-output_offload-effective", "off")
      assert has_element?(view, "#settings-output_offload-source", "default")

      view |> element("#settings-output_offload-btn-on") |> render_click()
      assert Settings.output_offload_enabled() == true
      assert has_element?(view, "#settings-output_offload-effective", "on")
      assert has_element?(view, "#settings-output_offload-source", "override")

      view |> element("#settings-output_offload-btn-off") |> render_click()
      assert Settings.output_offload_enabled() == false

      view |> element("#settings-output_offload-btn-default") |> render_click()
      assert Settings.output_offload_enabled() == nil
      assert has_element?(view, "#settings-output_offload-source", "default")
    end
  end

  describe "the route and the nav" do
    test "mounts under /settings", %{conn: conn} do
      view = live_settings(conn)
      assert has_element?(view, "#settings-page")
      assert has_element?(view, "#settings-scheduler")
      assert has_element?(view, "#settings-watchdog")
      assert has_element?(view, "#settings-appearance")
      assert has_element?(view, "#settings-about")
    end

    test "Settings is the active item in the Config group of the rail", %{conn: conn} do
      view = live_settings(conn)

      assert has_element?(
               view,
               ~s(#nav-rail a[aria-current="page"][href="/settings"]),
               "Settings"
             )
    end
  end

  describe "the deleted system max concurrent workers row (DC1)" do
    test "is gone from the page", %{conn: conn} do
      view = live_settings(conn)

      refute has_element?(view, "#settings-concurrency")
      refute has_element?(view, "#settings-concurrency-form")
    end
  end

  describe "autopilot" do
    test "shows running, and who changed it and when", %{conn: conn} do
      :ok = Autopilot.pause(Autopilot, "the-test")
      :ok = Autopilot.resume(Autopilot, "the-test")

      view = live_settings(conn)

      assert has_element?(view, "#settings-autopilot[data-state='running']")
      assert has_element?(view, "#settings-autopilot-changed", "the-test")
    end

    test "pause stops the queue draining; resume restarts it", %{conn: conn} do
      view = live_settings(conn)
      assert has_element?(view, "#settings-autopilot[data-state='running']")
      assert has_element?(view, "#settings-autopilot-toggle[data-confirm]")

      view |> element("#settings-autopilot-toggle") |> render_click()
      assert Autopilot.paused?(Autopilot)
      assert has_element?(view, "#settings-autopilot[data-state='paused']")
      assert has_element?(view, "#settings-autopilot-changed", "operator:test via dashboard")
      refute has_element?(view, "#settings-autopilot-toggle[data-confirm]")

      assert [%{paused: true, actor: "operator:test", surface: "dashboard"} | _] =
               Archeto.Settings.scheduler_changes()

      view |> element("#settings-autopilot-toggle") |> render_click()
      refute Autopilot.paused?(Autopilot)
      assert has_element?(view, "#settings-autopilot[data-state='running']")
    end

    test "a pause made elsewhere (the board, the CLI) shows without a refresh", %{conn: conn} do
      view = live_settings(conn)

      :ok = Autopilot.pause(Autopilot, "elsewhere")

      assert render(view) =~ "settings-autopilot"
      assert has_element?(view, "#settings-autopilot[data-state='paused']")
    end
  end

  describe "credential watchdog adapters" do
    test "unset means all, and says so", %{conn: conn} do
      view = live_settings(conn)

      assert has_element?(view, "#settings-adapters[data-override='false']")
      assert has_element?(view, "#settings-adapters-mode-all[checked]")
      assert has_element?(view, "#settings-adapters-effective", "claude")
    end

    test "an explicit list is stored as that list", %{conn: conn} do
      view = live_settings(conn)

      submit(view, "#settings-adapters-form", %{
        "mode" => "only",
        "adapters" => ["claude", "codex"]
      })

      assert Settings.credential_watchdog_adapters() == ["claude", "codex"]
      assert has_element?(view, "#settings-adapters[data-override='true']")
      assert has_element?(view, "#settings-adapters-mode-only[checked]")
      assert has_element?(view, "#settings-adapter-claude[checked]")
      assert has_element?(view, "#settings-adapter-codex[checked]")
      refute has_element?(view, "#settings-adapter-gemini[checked]")
    end

    test "none is [] — distinct from unset", %{conn: conn} do
      view = live_settings(conn)

      submit(view, "#settings-adapters-form", %{"mode" => "none"})

      assert Settings.credential_watchdog_adapters() == []
      assert has_element?(view, "#settings-adapters[data-override='true']")
      assert has_element?(view, "#settings-adapters-mode-none[checked]")
      assert has_element?(view, "#settings-adapters-effective", "none")
    end

    test "all clears an existing override back to nil", %{conn: conn} do
      {:ok, []} = Settings.set_credential_watchdog_adapters([])
      view = live_settings(conn)
      assert has_element?(view, "#settings-adapters-mode-none[checked]")

      submit(view, "#settings-adapters-form", %{"mode" => "all"})

      assert Settings.credential_watchdog_adapters() == nil
      assert has_element?(view, "#settings-adapters[data-override='false']")
      assert has_element?(view, "#settings-adapters-mode-all[checked]")
    end

    test "only with nothing ticked is refused rather than quietly becoming none", %{conn: conn} do
      {:ok, ["claude"]} = Settings.set_credential_watchdog_adapters(["claude"])
      view = live_settings(conn)

      # The form's current ticks are posted too; untick them all.
      submit(view, "#settings-adapters-form", %{"mode" => "only", "adapters" => []})

      assert has_element?(view, "#settings-adapters-field[data-invalid='true']")
      assert Settings.credential_watchdog_adapters() == ["claude"]
    end
  end

  for {id, label, getter, setter, default} <- [
        {"interval", "interval", :credential_watchdog_interval_ms,
         :set_credential_watchdog_interval_ms, :interval_ms},
        {"recovery", "recovery interval", :credential_watchdog_recovery_interval_ms,
         :set_credential_watchdog_recovery_interval_ms, :recovery_interval_ms}
      ] do
    describe "credential watchdog #{label}" do
      test "shows the default, marked as not overridden", %{conn: conn} do
        view = live_settings(conn)

        assert has_element?(view, "#settings-#{unquote(id)}[data-override='false']")
        default = Archeto.Agents.CredentialWatchdog.default_interval_ms(unquote(default))
        assert has_element?(view, "#settings-#{unquote(id)}-effective", to_string(default))
      end

      test "saving a positive integer persists it", %{conn: conn} do
        view = live_settings(conn)

        submit(view, "#settings-#{unquote(id)}-form", %{"value" => "1234"})

        assert apply(Settings, unquote(getter), []) == 1234
        assert has_element?(view, "#settings-#{unquote(id)}[data-override='true']")
        assert has_element?(view, "#settings-#{unquote(id)}-effective", "1234")
      end

      test "blank clears the override", %{conn: conn} do
        {:ok, 1234} = apply(Settings, unquote(setter), [1234])
        view = live_settings(conn)

        submit(view, "#settings-#{unquote(id)}-form", %{"value" => ""})

        assert apply(Settings, unquote(getter), []) == nil
        assert has_element?(view, "#settings-#{unquote(id)}[data-override='false']")
      end

      test "invalid input is refused inline and changes nothing", %{conn: conn} do
        {:ok, 1234} = apply(Settings, unquote(setter), [1234])
        view = live_settings(conn)

        for bad <- ["0", "-1", "soon", "2.5"] do
          submit(view, "#settings-#{unquote(id)}-form", %{"value" => bad})

          assert has_element?(
                   view,
                   "#settings-#{unquote(id)}-field[data-invalid='true']",
                   "positive whole number"
                 )

          assert apply(Settings, unquote(getter), []) == 1234
        end
      end
    end
  end

  describe "appearance" do
    test "has a theme switcher wired to the phx:set-theme event", %{conn: conn} do
      view = live_settings(conn)

      assert has_element?(view, "#settings-theme-toggle")
      assert has_element?(view, "#settings-theme-toggle [data-phx-theme='dark']")
      assert has_element?(view, "#settings-theme-toggle [data-phx-theme='light']")
      assert has_element?(view, "#settings-theme-toggle [data-phx-theme='system']")
    end
  end

  describe "about" do
    test "shows the cached version, the paths and the bind address", %{conn: conn} do
      view = live_settings(conn)

      version = ArchetoWeb.VersionHelper.get_version()
      assert has_element?(view, "#about-version", version.version)
      assert has_element?(view, "#about-version", version.sha)

      assert has_element?(
               view,
               "#about-path-worktree_root",
               Archeto.Config.Paths.worktree_root()
             )

      assert has_element?(
               view,
               "#about-path-output_log_root",
               Archeto.Config.Paths.output_log_root()
             )

      assert has_element?(
               view,
               "#about-path-sessions_root",
               Archeto.Config.Paths.sessions_root()
             )

      assert has_element?(view, "#about-bind-address")
    end

    test "links to Providers rather than duplicating them", %{conn: conn} do
      view = live_settings(conn)
      assert has_element?(view, ~s(#settings-providers-link[href="/providers"]))
    end

    test "carries no secret fields", %{conn: conn} do
      view = live_settings(conn)
      refute has_element?(view, ~s(input[type="password"]))
    end
  end

  describe "crash reporting" do
    setup do
      {:ok, _} = Settings.set_crash_reporting_enabled(nil)
      {:ok, _} = Settings.set_crash_reporting_install_id(nil)
      :ok
    end

    test "is hidden when no API key is configured", %{conn: conn} do
      put_app_env(:archeto, :crash_reporting,
        endpoint: "https://appsignal-endpoint.net/errors",
        api_key: nil
      )

      view = live_settings(conn)
      refute has_element?(view, "#settings-crash-reporting")
    end

    test "shows real example, schema link, opt-in/out and install id reset when key is configured",
         %{conn: conn} do
      tmp_dir =
        Path.join(System.tmp_dir!(), "arb-settings-cr-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      reports_dir = Path.join(tmp_dir, "crash-reports")
      state_path = Path.join(tmp_dir, "crash-reporting.json")
      on_exit(fn -> ArchetoWeb.TmpCleanup.rm_rf_settled(tmp_dir) end)

      put_app_env(:archeto, :crash_reporting,
        endpoint: "https://appsignal-endpoint.net/errors",
        api_key: "fe-test-key",
        reports_dir: reports_dir,
        state_path: state_path
      )

      view = live_settings(conn)
      assert has_element?(view, "#settings-crash-reporting")
      assert has_element?(view, "#settings-crash-reporting-state", "off")

      assert has_element?(
               view,
               ~s(#settings-crash-reporting-schema-link[href="/settings/crash-reporting/schema"])
             )

      assert has_element?(
               view,
               ~s(#settings-crash-reporting-privacy-link[href$="/docs/privacy-policy.md"])
             )

      # Real example payload conforms to published schema
      example_html =
        view
        |> element("#settings-crash-reporting-example")
        |> render()

      [_, example_json] = Regex.run(~r/<pre[^>]*>(.*?)<\/pre>/s, example_html)

      decoded_example =
        example_json
        |> String.replace("&quot;", "\"")
        |> String.replace("&amp;", "&")
        |> String.replace("&lt;", "<")
        |> String.replace("&gt;", ">")
        |> String.trim()
        |> Jason.decode!()

      assert :ok = Archeto.CrashReporting.Schema.validate_payload(decoded_example)

      # Opt in
      view |> element("#settings-crash-reporting-enable") |> render_click()
      assert Archeto.CrashReporting.enabled?()
      assert has_element?(view, "#settings-crash-reporting-state", "on")

      first_id = Archeto.CrashReporting.install_id()
      assert is_binary(first_id) and byte_size(first_id) > 10
      assert has_element?(view, "#settings-crash-reporting-install-id", first_id)

      # Reset install ID
      view |> element("#settings-crash-reporting-reset-id") |> render_click()
      second_id = Archeto.CrashReporting.install_id()
      assert second_id != first_id
      assert has_element?(view, "#settings-crash-reporting-install-id", second_id)

      # Seed an unsent report and opt out -> deletes unsent reports
      File.mkdir_p!(reports_dir)
      unsent = Path.join(reports_dir, "shell-panic-1.json")
      File.write!(unsent, ~s({"error":{"name":"RustPanic"}}))

      view |> element("#settings-crash-reporting-disable") |> render_click()
      refute Archeto.CrashReporting.enabled?()
      assert has_element?(view, "#settings-crash-reporting-state", "off")
      refute File.exists?(unsent)

      # Published schema route works
      schema_conn = get(conn, ~p"/settings/crash-reporting/schema")
      body = response(schema_conn, 200)
      assert body =~ "Crash Reporting Schema"
      assert body =~ "appsignal-endpoint.net"
    end
  end

  describe "pro waitlist" do
    test "shows a plain external anchor to the default waitlist URL with no query string", %{
      conn: conn
    } do
      view = live_settings(conn)
      assert has_element?(view, "#settings-pro-waitlist")

      [link] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#settings-pro-waitlist-link")
        |> Enum.to_list()

      assert LazyHTML.attribute(link, "href") == ["https://tally.so/r/0VMg0B"]
      assert LazyHTML.attribute(link, "target") == ["_blank"]
      assert LazyHTML.attribute(link, "rel") == ["noopener"]
      assert LazyHTML.attribute(link, "phx-click") == []
      assert LazyHTML.attribute(link, "phx-hook") == []
      assert LazyHTML.attribute(link, "data-phx-link") == []
      assert URI.parse("https://tally.so/r/0VMg0B").query == nil
    end

    test "follows the configured :pro_waitlist_url and hides when nil, blank or unset", %{
      conn: conn
    } do
      put_app_env(:archeto, :pro_waitlist_url, "https://example.org/waitlist")
      view = live_settings(conn)

      assert has_element?(
               view,
               ~s(#settings-pro-waitlist-link[href="https://example.org/waitlist"])
             )

      for hidden <- [nil, "", "   ", "javascript:alert(1)"] do
        put_app_env(:archeto, :pro_waitlist_url, hidden)
        view = live_settings(conn)
        refute has_element?(view, "#settings-pro-waitlist")
        refute has_element?(view, "#settings-pro-waitlist-link")
      end

      prior = Application.fetch_env(:archeto, :pro_waitlist_url)
      Application.delete_env(:archeto, :pro_waitlist_url)

      on_exit(fn ->
        case prior do
          {:ok, v} -> Application.put_env(:archeto, :pro_waitlist_url, v)
          :error -> Application.delete_env(:archeto, :pro_waitlist_url)
        end
      end)

      view = live_settings(conn)
      refute has_element?(view, "#settings-pro-waitlist")
      refute has_element?(view, "#settings-pro-waitlist-link")
    end

    test "rendering or having the waitlist link triggers no server-side HTTP call", %{conn: conn} do
      test_pid = self()

      plug = fn req_conn, _opts ->
        send(test_pid, {:http_hit, req_conn.request_path})
        Plug.Conn.send_resp(req_conn, 200, "ok")
      end

      listener =
        start_supervised!(
          Supervisor.child_spec(
            {Bandit, plug: plug, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
            id: :waitlist_probe_listener
          )
        )

      {:ok, {_addr, port}} = ThousandIsland.listener_info(listener)
      waitlist_url = "http://127.0.0.1:#{port}/waitlist"
      put_app_env(:archeto, :pro_waitlist_url, waitlist_url)

      handler_id = {:waitlist_no_http_test, System.unique_integer([:positive])}

      :telemetry.attach_many(
        handler_id,
        [[:finch, :request, :start], [:req, :request, :start]],
        fn event, _measurements, metadata, _config ->
          send(test_pid, {:outbound_telemetry, event, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      view = live_settings(conn)
      assert has_element?(view, ~s(#settings-pro-waitlist-link[href="#{waitlist_url}"]))

      assert {:error, {:redirect, %{to: ^waitlist_url}}} =
               view |> element("#settings-pro-waitlist-link") |> render_click()

      refute_receive {:http_hit, _}, 50
      refute_receive {:outbound_telemetry, _, _}, 50
    end
  end
end
