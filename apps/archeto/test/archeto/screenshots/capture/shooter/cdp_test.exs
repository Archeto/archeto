defmodule Archeto.Screenshots.Capture.Shooter.CdpTest do
  # The CDP shooter (design N1). The first half needs no browser: spec building and the mapping of
  # the runner's answer, with a fake `node`. The second half drives the REAL runner (node +
  # playwright-core + Chromium) against `Archeto.Test.CdpFixtureApp`, a login-gated app on a
  # loopback port; it is skipped when any of the three is missing here (`Cdp.available/1` says
  # which), and `ARB_REQUIRE_CDP=1` turns that skip into a failure for CI images that ship them.
  use ExUnit.Case, async: false

  alias Archeto.Screenshots.Capture
  alias Archeto.Screenshots.Capture.Shooter.Auto
  alias Archeto.Screenshots.Capture.Shooter.Cdp
  alias Archeto.Screenshots.Capture.Shooter.Chromium
  alias Archeto.Screenshots.Config
  alias Archeto.Test.CaptureHostSandbox
  alias Archeto.Test.CaptureRecordingSandbox
  alias Archeto.Test.CaptureStubBooter
  alias Archeto.Test.CdpFixtureApp
  alias Archeto.Worker.ReviewGate.ScreenshotGate

  @moduletag :tmp_dir

  @login %{
    "kind" => "form",
    "path" => "/login",
    "username_selector" => "#email",
    "password_selector" => "#password",
    "submit_selector" => "#go",
    "default_persona" => "admin",
    "personas" => %{
      "admin" => %{"username" => "admin@example.com", "password" => "right"},
      "viewer" => %{"username" => "viewer@example.com", "password" => "nope"}
    }
  }

  defp entry(overrides) do
    Map.merge(
      %{
        id: "home",
        path: "/home",
        before_path: nil,
        as: nil,
        tenant: nil,
        seed: nil,
        viewport: "desktop",
        theme: "light",
        steps: [],
        wait_for: nil,
        target: nil,
        full_page: false,
        hide: [],
        allow_redirect: false
      },
      overrides
    )
  end

  defp shot(dir, overrides \\ %{}) do
    {entry_overrides, rest} = Map.pop(overrides, :entry, %{})
    {login, rest} = Map.pop(rest, :login, @login)
    {theme, rest} = Map.pop(rest, :theme, %{"color_scheme" => "light"})

    Map.merge(
      %{
        role: "after",
        base_url: "http://127.0.0.1:1",
        path: "/home",
        entry: entry(entry_overrides),
        out_file: Path.join(dir, "shot.png"),
        # The shooter only ever runs node and Chromium through the capture sandbox, in the
        # shot's own `scratch` (removed when the shot is done). This one passes the argv through
        # to the host; the sandbox seam itself is exercised with a recording one below.
        sandbox: CaptureHostSandbox,
        app: %{port: 1},
        scratch: Path.join(dir, "scratch-#{System.unique_integer([:positive])}"),
        config: struct!(Config, login: login),
        viewport: %{"width" => 800, "height" => 600, "device_scale_factor" => 1},
        theme: theme,
        timeout_s: 20,
        ctx: %{}
      },
      rest
    )
  end

  describe "selection (Auto)" do
    @plain %{config: %Config{}, theme: %{"color_scheme" => "light"}}

    defp pick(entry_overrides, rest \\ %{}) do
      Auto.shooter_for(Map.merge(%{entry: entry(entry_overrides)}, Map.merge(@plain, rest)))
    end

    test "the command-line shooter keeps what it can do" do
      assert pick(%{}) == Chromium

      assert pick(%{}, %{theme: %{"color_scheme" => "dark", "query" => %{"theme" => "dark"}}}) ==
               Chromium
    end

    test "the CDP shooter takes anything the command line cannot" do
      assert pick(%{steps: [%{"action" => "click", "selector" => "#a"}]}) == Cdp
      assert pick(%{wait_for: %{"selector" => "#a"}}) == Cdp
      assert pick(%{target: %{"selector" => "#a"}}) == Cdp
      assert pick(%{full_page: true}) == Cdp
      assert pick(%{hide: [".t"]}) == Cdp
      assert pick(%{}, %{theme: %{"local_storage" => %{"theme" => "dark"}}}) == Cdp
      assert pick(%{}, %{config: %Config{login: @login}}) == Cdp
      assert pick(%{as: "admin"}, %{config: %Config{login: @login}}) == Cdp
    end

    test "login.ready_selector and timeout_ms ride in the spec", %{tmp_dir: dir} do
      login = Map.merge(@login, %{"ready_selector" => "#ready", "timeout_ms" => 2000})
      spec = Cdp.build_spec(shot(dir, %{login: login}), "/c")
      assert spec["login"]["ready_selector"] == "#ready"
      assert spec["login"]["timeout_ms"] == 2000
    end

    test "login kind none does not need it" do
      assert pick(%{}, %{config: %Config{login: %{"kind" => "none"}}}) == Chromium
    end
  end

  describe "spec building" do
    test "carries the form login for the default persona, with its success condition", %{
      tmp_dir: dir
    } do
      spec = Cdp.build_spec(shot(dir), "/usr/bin/chromium")

      assert spec["chrome"] == "/usr/bin/chromium"
      assert spec["base_url"] == "http://127.0.0.1:1"
      assert spec["viewport"]["width"] == 800

      assert %{
               "kind" => "form",
               "path" => "/login",
               "username" => "admin@example.com",
               "password" => "right",
               "persona" => "admin",
               "success" => %{"path_not" => "/login"}
             } = spec["login"]
    end

    test "the shot's own persona and the configured success win", %{tmp_dir: dir} do
      login = Map.put(@login, "success", %{"url_not_contains" => "/sign-in"})
      spec = Cdp.build_spec(shot(dir, %{login: login, entry: %{as: "viewer"}}), "/c")

      assert spec["login"]["username"] == "viewer@example.com"
      assert spec["login"]["persona"] == "viewer"
      assert spec["login"]["success"] == %{"url_not_contains" => "/sign-in"}
    end

    test "post_login_path is rendered from the persona's fields and the shot's path", %{
      tmp_dir: dir
    } do
      login =
        @login
        |> Map.put(
          "post_login_path",
          "/switch-tenant/{{persona.tenant_id}}?return_to={{return_to}}"
        )
        |> put_in(["personas", "admin", "tenant_id"], "t 1")

      spec =
        Cdp.build_spec(shot(dir, %{login: login, path: "/reports?a=b"}), "/c")

      assert spec["login"]["post_login_path"] == "/switch-tenant/t+1?return_to=%2Freports%3Fa%3Db"
    end

    test "post_login_path naming a field the persona lacks refuses the shot", %{tmp_dir: dir} do
      login = Map.put(@login, "post_login_path", "/switch-tenant/{{persona.tenant_id}}")

      assert {:error, {:shot, msg}} = Cdp.shoot(shot(dir, %{login: login}))
      assert msg =~ "persona.tenant_id"
    end

    test "a persona's password is never a post_login_path value", %{tmp_dir: dir} do
      login = Map.put(@login, "post_login_path", "/x/{{persona.password}}")
      assert {:error, {:shot, msg}} = Cdp.shoot(shot(dir, %{login: login}))
      assert msg =~ "persona.password"
    end

    defp marker_shot(dir, marker, login \\ @login, overrides \\ %{}) do
      config = struct!(Config, login: login, fixture_check: %{"marker" => marker})
      shot(dir, Map.merge(%{config: config, login: login}, overrides))
    end

    test "with a login the fixture marker rides in the spec, to be checked after login", %{
      tmp_dir: dir
    } do
      marker = %{"path" => "/patients", "contains" => "Jordan Ellis"}
      spec = Cdp.build_spec(marker_shot(dir, marker), "/c")
      assert spec["fixture_marker"] == %{"path" => "/patients", "contains" => "Jordan Ellis"}
    end

    test "no marker in the spec without a login, without a marker, or with auth: false", %{
      tmp_dir: dir
    } do
      marker = %{"path" => "/patients", "contains" => "Jordan Ellis"}

      none = Cdp.build_spec(marker_shot(dir, marker, %{"kind" => "none"}), "/c")
      assert none["fixture_marker"] == nil

      off = Cdp.build_spec(marker_shot(dir, Map.put(marker, "auth", false)), "/c")
      assert off["fixture_marker"] == nil

      assert Cdp.build_spec(shot(dir), "/c")["fixture_marker"] == nil
    end

    test "no login block when the config has none", %{tmp_dir: dir} do
      spec = Cdp.build_spec(shot(dir, %{login: %{"kind" => "none"}}), "/c")
      assert spec["login"] == nil
    end

    test "carries the shot's steps, target, full_page, hide and the theme", %{tmp_dir: dir} do
      theme = %{"color_scheme" => "dark", "local_storage" => %{"theme" => "dark"}, "query" => %{}}

      e = %{
        steps: [%{"action" => "click", "selector" => "#open"}],
        target: %{"selector" => "#panel"},
        full_page: true,
        hide: ["#stamp"],
        wait_for: %{"selector" => "#panel"}
      }

      spec = Cdp.build_spec(shot(dir, %{entry: e, theme: theme}), "/c")

      assert spec["shot"]["steps"] == [%{"action" => "click", "selector" => "#open"}]
      assert spec["shot"]["target"] == %{"selector" => "#panel"}
      assert spec["shot"]["full_page"] == true
      assert spec["shot"]["hide"] == ["#stamp"]
      assert spec["shot"]["wait_for"] == %{"selector" => "#panel"}
      assert spec["theme"]["color_scheme"] == "dark"
      assert spec["theme"]["local_storage"] == %{"theme" => "dark"}
    end
  end

  @tenants %{"tenants" => ["harbor", "clinic"], "default_tenant" => "harbor"}
  @path_form "/c/{{tenant}}{{path}}"
  @visit_form "/switch-tenant/{{tenant}}?return_to={{return_to}}"

  defp tenant_login(url, login \\ @login),
    do: login |> Map.merge(@tenants) |> Map.put("tenant_url", url)

  describe "login.tenant_url in the spec (bd-pewd4l)" do
    test "with {{path}} the shot path, goto steps and marker path are rewritten", %{tmp_dir: dir} do
      login =
        @path_form
        |> tenant_login()
        |> Map.put("post_login_path", "/pick?return_to={{return_to}}")

      config =
        struct!(Config,
          login: login,
          fixture_check: %{"marker" => %{"path" => "/patients", "contains" => "Jordan"}}
        )

      steps = [%{"action" => "goto", "path" => "/beds"}]

      spec =
        Cdp.build_spec(
          shot(dir, %{config: config, login: login, path: "/ward", entry: %{steps: steps}}),
          "/c"
        )

      assert spec["path"] == "/c/harbor/ward"
      assert spec["shot"]["steps"] == [%{"action" => "goto", "path" => "/c/harbor/beds"}]
      assert spec["fixture_marker"]["path"] == "/c/harbor/patients"
      assert spec["login"]["post_login_path"] == "/pick?return_to=%2Fc%2Fharbor%2Fward"
      assert spec["tenant_path"] == nil
    end

    test "without {{path}} it is a one-time visit and nothing is rewritten", %{tmp_dir: dir} do
      login = tenant_login(@visit_form)

      config =
        struct!(Config,
          login: login,
          fixture_check: %{"marker" => %{"path" => "/patients", "contains" => "Jordan"}}
        )

      steps = [%{"action" => "goto", "path" => "/beds"}]
      entry = %{tenant: "clinic", steps: steps}

      spec =
        Cdp.build_spec(
          shot(dir, %{config: config, login: login, path: "/ward", entry: entry}),
          "/c"
        )

      assert spec["tenant_path"] == "/switch-tenant/clinic?return_to=%2Fward"
      assert spec["path"] == "/ward"
      assert spec["shot"]["steps"] == steps
      assert spec["fixture_marker"]["path"] == "/patients"
    end

    test "a marker failure names the path that was actually checked", %{tmp_dir: dir} do
      login = tenant_login(@path_form)
      out = ~s({"ok":false,"kind":"fixture_marker","problem":"missing"})

      config =
        struct!(Config,
          login: login,
          fixture_check: %{"marker" => %{"path" => "/patients", "contains" => "Jordan"}}
        )

      spec =
        shot(dir, %{
          config: config,
          login: login,
          ctx: %{node: fake_node(dir, out, 0), chrome: "/bin/sh"}
        })

      assert {:error, {:fixture_marker, reason}} = Cdp.shoot(spec)
      assert reason =~ "/c/harbor/patients"
    end

    test "the command-line shooter takes the path form; the visit form needs the CDP one" do
      none = %{"kind" => "none"}
      path_form = %Config{login: tenant_login(@path_form, none)}
      visit_form = %Config{login: tenant_login(@visit_form, none)}

      assert pick(%{}, %{config: path_form}) == Chromium
      assert pick(%{}, %{config: visit_form}) == Cdp
    end

    test "the command-line shooter opens the rewritten URL", %{tmp_dir: dir} do
      login = tenant_login(@path_form, %{"kind" => "none"})

      spec =
        shot(dir, %{
          login: login,
          path: "/ward",
          theme: %{"color_scheme" => "light", "query" => %{"theme" => "dark"}},
          entry: %{tenant: "clinic"}
        })

      assert List.last(Chromium.argv(spec, "/profile")) ==
               "http://127.0.0.1:1/c/clinic/ward?theme=dark"
    end
  end

  describe "the capture sandbox" do
    defp node_script(dir, name, body) do
      path = Path.join(dir, name)
      File.write!(path, "#!/bin/sh\n" <> body)
      File.chmod!(path, 0o755)
      path
    end

    defp capture_dir(dir) do
      capture_dir = Path.join(dir, "capture")
      File.mkdir_p!(capture_dir)
      File.write!(Path.join(capture_dir, "runner.mjs"), "")
      capture_dir
    end

    test "node and Chromium run through sandbox.browser/4, with only the scratch dir writable", %{
      tmp_dir: dir
    } do
      node =
        node_script(dir, "recording-node", ~s(echo "$@" > #{dir}/node-argv\necho '{"ok":true}'\n))

      capture_dir = capture_dir(dir)
      scratch = Path.join(dir, "scratch")
      app = %{port: 4321, socket: "/s/sock"}

      spec =
        shot(dir, %{
          sandbox: CaptureRecordingSandbox,
          app: app,
          scratch: scratch,
          ctx: %{node: node, capture_dir: capture_dir, chrome: "/bin/sh"}
        })

      # The runner "succeeds" but leaves no image: not a success.
      assert {:error, {:shot, msg}} = Cdp.shoot(spec)
      assert msg =~ "no image"

      assert_received {:sandbox_browser, [^node, runner, spec_file], ^app, [^scratch], readonly}
      assert runner == Path.join(capture_dir, "runner.mjs")
      assert Path.dirname(spec_file) == scratch
      # what the runner needs of the host: its own dir (node_modules) and the browser
      assert capture_dir in readonly
      assert "/bin/sh" in readonly
      # it really ran, inside the wrapper
      assert File.read!(Path.join(dir, "node-argv")) =~ "runner.mjs"
      refute File.exists?(scratch)
    end

    test "the runner writes the image into the scratch dir and it is copied out", %{tmp_dir: dir} do
      node =
        node_script(dir, "writing-node", """
        out=$(grep -o '"out_file":"[^"]*"' "$2" | cut -d'"' -f4)
        printf 'PNGDATA' > "$out"
        txt=$(grep -o '"text_file":"[^"]*"' "$2" | cut -d'"' -f4)
        printf '["page text"]' > "$txt"
        echo '{"ok":true}'
        """)

      spec =
        shot(dir, %{
          sandbox: CaptureRecordingSandbox,
          ctx: %{node: node, capture_dir: capture_dir(dir), chrome: "/bin/sh"}
        })

      assert {:ok, %{text: _}} = Cdp.shoot(spec)
      assert File.read!(spec.out_file) == "PNGDATA"
      refute File.exists?(spec.scratch)
    end

    test "a sandbox that cannot start the browser fails the shot with its reason", %{tmp_dir: dir} do
      spec =
        shot(dir, %{
          sandbox: CaptureRecordingSandbox,
          app: %{port: 1, fail: true},
          ctx: %{node: "/bin/sh", capture_dir: capture_dir(dir), chrome: "/bin/sh"}
        })

      assert {:error, {:shot, msg}} = Cdp.shoot(spec)
      assert msg =~ "could not start the browser"
      assert msg =~ ":boom"
    end

    test "a spec without a sandbox, a booted app or a scratch dir starts nothing", %{tmp_dir: dir} do
      ctx = %{node: "/bin/sh", chrome: "/bin/sh"}

      for overrides <- [%{sandbox: nil}, %{app: nil}, %{scratch: nil}] do
        assert {:error, {:shot, msg}} = Cdp.shoot(shot(dir, Map.merge(%{ctx: ctx}, overrides)))
        assert msg =~ "no capture sandbox"
      end

      no_keys = dir |> shot(%{ctx: ctx}) |> Map.drop([:sandbox, :app, :scratch])
      assert {:error, {:shot, msg}} = Cdp.shoot(no_keys)
      assert msg =~ "no capture sandbox"
      refute_received {:sandbox_browser, _, _, _, _}
    end
  end

  describe "refusals before any browser starts" do
    test "a login kind the runner cannot do is a clear shot error", %{tmp_dir: dir} do
      login = %{"kind" => "cmd", "cmd" => "x", "personas" => ["a"], "default_persona" => "a"}

      assert {:error, {:shot, msg}} = Cdp.shoot(shot(dir, %{login: login}))
      assert msg =~ "login.kind"
      assert msg =~ "cmd"
    end

    test "a login with no persona to use is a clear shot error", %{tmp_dir: dir} do
      login = Map.delete(@login, "default_persona")
      assert {:error, {:shot, msg}} = Cdp.shoot(shot(dir, %{login: login}))
      assert msg =~ "persona"
    end

    test "no node is a clear shot error", %{tmp_dir: dir} do
      assert {:error, {:shot, msg}} =
               Cdp.shoot(shot(dir, %{ctx: %{node: "/nonexistent/node", chrome: "/bin/sh"}}))

      assert msg =~ "node"
    end

    test "no Chromium is a clear shot error", %{tmp_dir: dir} do
      assert {:error, {:shot, msg}} =
               Cdp.shoot(shot(dir, %{ctx: %{node: "/bin/sh", chrome: "/nonexistent/chrome"}}))

      assert msg =~ "Chromium"
    end
  end

  describe "reading the runner's answer (fake node)" do
    # A "node" that ignores the runner and prints `out`, exiting with `code`.
    defp fake_node(dir, out, code) do
      path = Path.join(dir, "fake-node-#{System.unique_integer([:positive])}")
      # It also leaves an image where the spec says (an "ok" answer with none is a failure).
      File.write!(path, """
      #!/bin/sh
      img=$(grep -o '"out_file":"[^"]*"' "$2" | cut -d'"' -f4)
      printf PNG > "$img"
      txt=$(grep -o '"text_file":"[^"]*"' "$2" | cut -d'"' -f4)
      printf '["page text"]' > "$txt"
      cat <<'EOF'
      #{out}
      EOF
      exit #{code}
      """)

      File.chmod!(path, 0o755)
      path
    end

    defp run_fake(dir, out, code \\ 0) do
      Cdp.shoot(shot(dir, %{ctx: %{node: fake_node(dir, out, code), chrome: "/bin/sh"}}))
    end

    test "a redirected answer is {:redirected, requested, final}, paths only", %{tmp_dir: dir} do
      out = ~s({"ok":false,"kind":"redirected","requested":"/home","final":"/dashboard"})
      assert {:error, {:redirected, "/home", "/dashboard"}} = run_fake(dir, out)
    end

    test "the shot's allow_redirect reaches the runner spec", %{tmp_dir: dir} do
      spec = Cdp.build_spec(shot(dir, %{entry: %{allow_redirect: true}}), "chrome", nil)
      assert spec["shot"]["allow_redirect"] == true
      spec = Cdp.build_spec(shot(dir), "chrome", nil)
      assert spec["shot"]["allow_redirect"] == false
    end

    test "ok", %{tmp_dir: dir} do
      assert {:ok, %{text: _}} = run_fake(dir, ~s({"ok":true,"blocked":[]}))
    end

    test "the page text the runner wrote is what the shooter reports (bd-995svb)", %{tmp_dir: dir} do
      assert {:ok, %{text: ["page text"]}} = run_fake(dir, ~s({"ok":true}))
    end

    test "an ok answer with an image but no page text is a failed shot, not an unscanned one", %{
      tmp_dir: dir
    } do
      node =
        node_script(dir, "no-text-node", """
        out=$(grep -o '"out_file":"[^"]*"' "$2" | cut -d'"' -f4)
        printf 'PNGDATA' > "$out"
        echo '{"ok":true}'
        """)

      spec =
        shot(dir, %{
          sandbox: CaptureRecordingSandbox,
          ctx: %{node: node, capture_dir: capture_dir(dir), chrome: "/bin/sh"}
        })

      assert {:error, {:shot, msg}} = Cdp.shoot(spec)
      assert msg =~ "page text"
      refute File.exists?(spec.out_file)
    end

    test "noise before the answer is ignored; the last JSON line wins", %{tmp_dir: dir} do
      assert {:ok, %{text: _}} = run_fake(dir, "chatter\n{\"x\":1}\n{\"ok\":true}")
    end

    test "an http status answer", %{tmp_dir: dir} do
      assert {:error, {:http_status, 404}} =
               run_fake(dir, ~s({"ok":false,"kind":"http_status","status":404,"reason":"x"}))

      assert {:error, {:http_status, 500}} =
               run_fake(dir, ~s({"ok":false,"kind":"http_status","status":500}))
    end

    # bd-vfpug2: the runner says where a shot failed, and keeps what a strict-mode error matched.
    test "a failure the runner placed carries its stage, step, selector and matched lines", %{
      tmp_dir: dir
    } do
      out =
        Jason.encode!(%{
          ok: false,
          kind: "shot",
          reason: "step 2 (click \"#a\") failed: boom",
          stage: "step",
          step: 2,
          selector: "#a",
          matched: ["1) <td>a</td>", "2) <td>b</td>"]
        })

      assert {:error, {:shot, detail}} = run_fake(dir, out)

      assert detail == %{
               reason: "step 2 (click \"#a\") failed: boom",
               stage: "step",
               step: 2,
               selector: "#a",
               matched: ["1) <td>a</td>", "2) <td>b</td>"]
             }
    end

    test "an untrusted runner's matched lines are bounded again on the host", %{tmp_dir: dir} do
      out =
        Jason.encode!(%{
          ok: false,
          kind: "shot",
          reason: "x",
          stage: "step",
          step: "nope",
          matched: List.duplicate(String.duplicate("y", 2000), 50) ++ [%{"not" => "text"}]
        })

      assert {:error, {:shot, %{step: nil, selector: nil, matched: matched}}} = run_fake(dir, out)
      assert length(matched) <= 6
      assert Enum.all?(matched, &(String.length(&1) <= 250))
    end

    test "a shot failure keeps the runner's reason", %{tmp_dir: dir} do
      assert {:error, {:shot, "login as \"admin\" did not succeed"}} =
               run_fake(
                 dir,
                 ~s({"ok":false,"kind":"shot","reason":"login as \\"admin\\" did not succeed"})
               )
    end

    test "a fixture marker failure is its own error, worded here and never from the page", %{
      tmp_dir: dir
    } do
      marker = %{"path" => "/patients", "contains" => "Jordan Ellis"}

      node =
        fake_node(
          dir,
          ~s({"ok":false,"kind":"fixture_marker","problem":"status","status":302,"reason":"SECRET-BODY"}),
          0
        )

      ctx = %{node: node, chrome: "/bin/sh"}

      assert {:error, {:fixture_marker, reason}} =
               Cdp.shoot(marker_shot(dir, marker, @login, %{ctx: ctx}))

      assert reason =~ "fixture_check"
      assert reason =~ "/patients"
      assert reason =~ "302"
      refute reason =~ "SECRET-BODY"
      refute reason =~ "Jordan Ellis"

      for problem <- ~w(redirected missing) do
        node =
          fake_node(
            dir,
            ~s({"ok":false,"kind":"fixture_marker","problem":"#{problem}","reason":"SECRET-BODY"}),
            0
          )

        assert {:error, {:fixture_marker, reason}} =
                 Cdp.shoot(
                   marker_shot(dir, marker, @login, %{ctx: %{node: node, chrome: "/bin/sh"}})
                 )

        assert reason =~ "/patients"
        refute reason =~ "SECRET-BODY"
        refute reason =~ "Jordan Ellis"
      end
    end

    test "no answer at all is a shot error naming the exit status and output", %{tmp_dir: dir} do
      assert {:error, {:shot, msg}} = run_fake(dir, "Segmentation fault", 139)
      assert msg =~ "139"
      assert msg =~ "Segmentation fault"
    end

    test "exit 0 with no answer is never a success", %{tmp_dir: dir} do
      assert {:error, {:shot, msg}} = run_fake(dir, "all fine, trust me", 0)
      assert msg =~ "no answer"
    end

    test "the shot's scratch dir (it held the spec with a fixture password) is gone afterwards",
         %{tmp_dir: dir} do
      spec = shot(dir, %{ctx: %{node: fake_node(dir, ~s({"ok":false}), 0), chrome: "/bin/sh"}})
      assert {:error, {:shot, _}} = Cdp.shoot(spec)
      refute File.exists?(spec.scratch)
    end
  end

  describe "runner.mjs navigation with mock playwright-core" do
    @node_missing if(is_nil(System.find_executable("node")),
                    do: "node not installed",
                    else: false
                  )
    @describetag skip:
                   if(System.get_env("ARB_REQUIRE_CDP") == "1" or System.get_env("CI") == "true",
                     do: false,
                     else: @node_missing
                   )

    setup %{tmp_dir: dir} do
      if is_nil(System.find_executable("node")) do
        raise "node is required on PATH when ARB_REQUIRE_CDP=1 or CI=true"
      end

      tools = Path.join(dir, "mock-tools")
      pw_dir = Path.join([tools, "node_modules", "playwright-core"])
      File.mkdir_p!(pw_dir)

      File.cp!(
        Application.app_dir(:archeto, "priv/capture/runner.mjs"),
        Path.join(tools, "runner.mjs")
      )

      File.write!(
        Path.join(pw_dir, "package.json"),
        ~s({"name":"playwright-core","type":"module","main":"index.mjs"})
      )

      {:ok, tools: tools, pw_index: Path.join(pw_dir, "index.mjs")}
    end

    defp write_mock_pw!(pw_index, routes_js) do
      File.write!(pw_index, """
      export const chromium = {
        async launch() {
          let currentUrl = "about:blank";
          const routeMap = #{routes_js};
          const locator = () => ({
            async fill() {},
            async click() { currentUrl = routeMap.__afterSubmit || currentUrl; },
            async waitFor() {},
            async screenshot() {}
          });
          const page = {
            setDefaultNavigationTimeout() {},
            url() { return currentUrl; },
            async $(sel) { return null; },
            locator,
            async waitForSelector() {},
            async waitForURL(pred) { if (!pred(new URL(currentUrl))) throw new Error("timeout"); },
            async waitForLoadState() {},
            async waitForFunction() {},
            async evaluate(fn) {
              const fnStr = fn.toString();
              if (fnStr.includes("innerText")) return ["mock body"];
              return undefined;
            },
            async screenshot() {},
            context() { return { async cookies() { return [{ name: "_s", value: "v" }]; } }; },
            async goto(url) {
              const u = new URL(url);
              const key = u.pathname + u.search;
              const spec = routeMap[key] || routeMap[u.pathname] || { status: 200 };
              if (spec.throw) throw new Error(spec.throw + " at " + url);
              currentUrl = spec.finalUrl ? new URL(spec.finalUrl, u.origin).toString() : u.toString();
              return { status: () => spec.status ?? 200 };
            }
          };
          return {
            async newContext() {
              return {
                async route() {},
                async addInitScript() {},
                clock: { async setFixedTime() {} },
                async newPage() { return page; }
              };
            },
            async close() {}
          };
        }
      };
      """)
    end

    test "post_login_path redirecting to a 404 spec.path leaves the 404 to the shot as :http_status",
         %{tmp_dir: dir, tools: tools, pw_index: pw_index} do
      write_mock_pw!(pw_index, """
      {
        "__afterSubmit": "http://127.0.0.1:41234/pick-tenant",
        "/switch-tenant/t1?return_to=%2Fnew-route": { "finalUrl": "/new-route", "status": 404 },
        "/patients": { "status": 200 },
        "/new-route": { "status": 404 }
      }
      """)

      login = Map.put(@login, "post_login_path", "/switch-tenant/t1?return_to={{return_to}}")

      config =
        struct!(Config,
          login: login,
          fixture_check: %{"marker" => %{"path" => "/patients", "contains" => "Jordan"}}
        )

      spec =
        shot(dir, %{
          base_url: "http://127.0.0.1:41234",
          path: "/new-route",
          entry: entry(%{path: "/new-route"}),
          config: config,
          ctx: %{capture_dir: tools, chrome: "/bin/sh"}
        })

      assert {:error, {:http_status, 404}} = Cdp.shoot(spec)
    end

    test "post_login_path itself answering 404 still fails login", %{
      tmp_dir: dir,
      tools: tools,
      pw_index: pw_index
    } do
      write_mock_pw!(pw_index, """
      {
        "__afterSubmit": "http://127.0.0.1:41234/pick-tenant",
        "/switch-tenant/t1?return_to=%2Fhome": { "status": 404 }
      }
      """)

      login = Map.put(@login, "post_login_path", "/switch-tenant/t1?return_to={{return_to}}")
      config = struct!(Config, login: login)

      spec =
        shot(dir, %{
          base_url: "http://127.0.0.1:41234",
          path: "/home",
          entry: entry(%{path: "/home"}),
          config: config,
          ctx: %{capture_dir: tools, chrome: "/bin/sh"}
        })

      assert {:error, {:shot, %{reason: msg}}} = Cdp.shoot(spec)
      assert msg =~ "login.post_login_path"
      assert msg =~ "answered 404"
    end

    test "fixture marker transport failure surfaces as a :shot error instead of fixture_marker_mismatch",
         %{tmp_dir: dir, tools: tools, pw_index: pw_index} do
      write_mock_pw!(pw_index, """
      {
        "__afterSubmit": "http://127.0.0.1:41234/home",
        "/patients": { "throw": "page.goto: net::ERR_EMPTY_RESPONSE" }
      }
      """)

      config =
        struct!(Config,
          login: @login,
          fixture_check: %{"marker" => %{"path" => "/patients", "contains" => "Jordan"}}
        )

      spec =
        shot(dir, %{
          base_url: "http://127.0.0.1:41234",
          config: config,
          ctx: %{capture_dir: tools, chrome: "/bin/sh"}
        })

      assert {:error, {:shot, %{reason: msg}}} = Cdp.shoot(spec)
      assert msg =~ "net::ERR_EMPTY_RESPONSE"
      assert msg =~ "/patients"
    end

    test "login submit landing on chrome-error://chromewebdata/ fails instead of matching path_not",
         %{tmp_dir: dir, tools: tools, pw_index: pw_index} do
      write_mock_pw!(pw_index, """
      {
        "__afterSubmit": "chrome-error://chromewebdata/"
      }
      """)

      config = struct!(Config, login: @login)

      spec =
        shot(dir, %{
          base_url: "http://127.0.0.1:41234",
          config: config,
          ctx: %{capture_dir: tools, chrome: "/bin/sh"}
        })

      assert {:error, {:shot, %{reason: msg}}} = Cdp.shoot(spec)
      assert msg =~ "did not succeed"
      assert msg =~ "chrome-error://"
    end
  end

  describe "the real runner against the fixture app" do
    @availability Cdp.available(%{})
    @missing if(@availability == :ok, do: nil, else: elem(@availability, 1))
    @describetag skip: if(System.get_env("ARB_REQUIRE_CDP") == "1", do: false, else: @missing)

    setup %{tmp_dir: dir} do
      bandit = start_supervised!({Bandit, plug: CdpFixtureApp, port: 0, ip: :loopback})
      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
      {:ok, dir: dir, base: "http://127.0.0.1:#{port}"}
    end

    defp real(%{dir: dir, base: base}, overrides) do
      Cdp.shoot(shot(dir, Map.merge(%{base_url: base, ctx: tree_ctx(dir)}, overrides)))
    end

    defp png?(dir), do: File.read!(Path.join(dir, "shot.png")) =~ "PNG"

    # The default capture dir may hold an older runner; test the one in this tree.
    defp tree_ctx(dir) do
      tools = Path.join(dir, "tools")
      File.mkdir_p!(tools)

      File.cp!(
        Application.app_dir(:archeto, "priv/capture/runner.mjs"),
        Path.join(tools, "runner.mjs")
      )

      src =
        System.get_env("ARB_CAPTURE_DIR") || Application.app_dir(:archeto, "priv/capture")

      for sub <- ~w(node_modules bin),
          File.exists?(Path.join(src, sub)),
          not File.exists?(Path.join(tools, sub)),
          do: File.ln_s!(Path.join(src, sub), Path.join(tools, sub))

      %{capture_dir: tools}
    end

    test "a multi-tenant persona selects its tenant after login, then lands on the route", ctx do
      route = %{path: "/reports", entry: %{wait_for: %{"selector" => "#reports"}}}
      ctx_map = tree_ctx(ctx.dir)

      # Without the knob the shot is the tenant picker: #reports never shows.
      assert {:error, {:shot, %{reason: msg}}} = real(ctx, Map.put(route, :ctx, ctx_map))
      assert msg =~ "wait_for"

      login =
        @login
        |> Map.put(
          "post_login_path",
          "/switch-tenant/{{persona.tenant_id}}?return_to={{return_to}}"
        )
        |> put_in(["personas", "admin", "tenant_id"], "harbor")

      assert {:ok, %{text: _}} = real(ctx, Map.merge(route, %{login: login, ctx: ctx_map}))
      assert png?(ctx.dir)
    end

    test "a transient empty response on the post-login path is retried, not a failure", ctx do
      route = %{path: "/reports", entry: %{wait_for: %{"selector" => "#reports"}}}
      id = "flaky#{System.unique_integer([:positive])}"

      login =
        @login
        |> Map.put("post_login_path", "/flaky-switch/{{persona.tenant_id}}")
        |> put_in(["personas", "admin", "tenant_id"], id)

      assert {:ok, %{text: _}} =
               real(ctx, Map.merge(route, %{login: login, ctx: tree_ctx(ctx.dir)}))

      assert png?(ctx.dir)
    end

    test "a shot whose navigation is dropped on every attempt reports the request size on the first line (bd-b2e1ev)",
         ctx do
      assert {:error, {:shot, %{reason: msg}}} = real(ctx, %{path: "/always-drop"})
      [first | _] = String.split(msg, "\n")
      assert first =~ "ERR_EMPTY_RESPONSE"
      assert first =~ "(after 4 attempts)"
      assert first =~ ~r/\[request: url \d+ bytes, \d+ cookies = \d+ bytes of Cookie header\]/
    end

    # bd-vfpug2: every failure names its stage; a step also its index and selector.
    test "a strict-mode step failure reports the step, selector and matched elements (emr-7wg1ux)",
         ctx do
      selector = ~s|#tenants td:has-text("Sweep Demo Clinic")|

      entry = %{
        steps: [
          %{"action" => "wait_for", "selector" => "#title"},
          %{"action" => "click", "selector" => selector}
        ]
      }

      assert {:error, {:shot, detail}} = real(ctx, %{path: "/tenants", entry: entry})
      assert detail.stage == "step"
      assert detail.step == 2
      assert detail.selector == selector
      assert detail.reason =~ "step 2 (click"
      assert detail.reason =~ "strict mode violation"
      assert detail.reason =~ "resolved to 2 elements"
      assert [first, second] = detail.matched
      assert first =~ "1) <td>Sweep Demo Clinic</td>"
      assert second =~ "2) <td>Sweep Demo Clinic Two</td>"
    end

    test "a wait_for failure reports its stage and selector", ctx do
      entry = %{wait_for: %{"selector" => "#never", "timeout_ms" => 300}}

      assert {:error, {:shot, %{stage: "wait_for", selector: "#never", step: nil} = d}} =
               real(ctx, %{entry: entry})

      assert d.reason =~ "wait_for"
    end

    test "a target that matches twice is a capture-stage failure with its selector", ctx do
      entry = %{target: %{"selector" => "#tenants td"}}

      assert {:error, {:shot, %{stage: "capture", selector: "#tenants td"} = d}} =
               real(ctx, %{path: "/tenants", entry: entry})

      assert d.reason =~ "strict mode violation"
      assert length(d.matched) == 2
    end

    test "a failed login is the login stage, not a step", ctx do
      login = put_in(@login, ["personas", "admin", "password"], "wrong")
      entry = %{steps: [%{"action" => "click", "selector" => "#open"}]}

      assert {:error, {:shot, %{stage: "login", step: nil, selector: nil}}} =
               real(ctx, %{login: login, entry: entry})
    end

    test "a post-login path that fails is the tenant stage", ctx do
      login = Map.put(@login, "post_login_path", "/boom")
      assert {:error, {:shot, %{stage: "tenant"}}} = real(ctx, %{login: login})
    end

    test "a route that never answers is the navigate stage", ctx do
      assert {:error, {:shot, %{stage: "navigate"}}} = real(ctx, %{path: "/always-drop"})
    end

    # bd-vfpug2, end to end: the capture step, the real runner and Chromium, with a base page that
    # lacks the change's new control and a head page where emr-7wg1ux's selector matches twice.
    test "a capture keeps its good shots, calls the new control new and sends the bad selector back",
         %{dir: dir, base: base} do
      repo = Path.join(dir, "repo")
      File.mkdir_p!(Path.join(repo, "web"))
      git = fn args -> System.cmd("git", ["-C", repo | args], stderr_to_stdout: true) end
      {_, 0} = git.(["init", "-q", "-b", "main"])

      [base_sha, head_sha] =
        for version <- ["v1", "v2"] do
          File.write!(Path.join(repo, "web/page.txt"), version)
          {_, 0} = git.(["add", "-A"])

          {_, 0} =
            git.(["-c", "user.email=a@b.c", "-c", "user.name=t", "commit", "-qm", version])

          {sha, 0} = git.(["rev-parse", "HEAD"])
          String.trim(sha)
        end

      ready = %{"selector" => "#title"}
      sweep = ~s|#tenants td:has-text("Sweep Demo Clinic")|
      shot = fn id, extra -> Map.merge(%{"id" => id, "path" => "/tenants"}, extra) end

      plan = Path.join(dir, "screenshots.json")

      File.write!(
        plan,
        Jason.encode!(%{
          "version" => 1,
          "shots" => [
            shot.("list", %{"wait_for" => ready}),
            shot.("add", %{"steps" => [%{"action" => "click", "selector" => "#add-tenant"}]}),
            shot.("sweep", %{"steps" => [%{"action" => "click", "selector" => sweep}]})
          ]
        })
      )

      assert {:ok, result} =
               Capture.run(
                 %{
                   task_id: "bd-e2e",
                   repo_path: repo,
                   base_sha: base_sha,
                   head_sha: head_sha,
                   config: %Config{ui_paths: ["web/**"], start_cmd: "true"},
                   plan_path: plan,
                   out_dir: Path.join(dir, "out")
                 },
                 booter: CaptureStubBooter,
                 sandbox: CaptureHostSandbox,
                 ctx:
                   Map.merge(tree_ctx(dir), %{
                     test_pid: self(),
                     base_urls: %{"before" => base <> "/base-app", "after" => base}
                   })
               )

      by_id = Map.new(result.pairs, &{&1.id, &1})

      assert by_id["list"].kind == :changed
      assert File.read!(by_id["list"].before.file) =~ "PNG"

      assert by_id["add"].kind == :new
      assert by_id["add"].before.reason =~ "new at this commit"
      assert by_id["add"].before.reason =~ "#add-tenant"
      assert File.read!(by_id["add"].after.file) =~ "PNG"

      assert by_id["sweep"].kind == :failed
      assert by_id["sweep"].after.reason =~ "strict mode violation"

      assert [%{code: :step_failed, role: "after", shot: "sweep", stage: "step", step: 1} = f] =
               result.failures

      assert f.selector == sweep
      assert f.message =~ "<td>Sweep Demo Clinic Two</td>"

      assert {:send_back, findings} = ScreenshotGate.route({:ok, result})
      assert findings =~ "resolved to 2 elements"
      refute findings =~ "#add-tenant"
    end

    test "correct credentials reach the route and shoot it", ctx do
      assert {:ok, %{text: _}} = real(ctx, %{})
      assert png?(ctx.dir)
    end

    test "it reports the page's visible text for the data-safety scan (bd-995svb)", ctx do
      assert {:ok, %{text: texts}} = real(ctx, %{})
      assert Enum.join(texts, "\n") =~ "Dashboard"
    end

    test "the persona's credentials are the ones typed (a wrong password fails, never a picture)",
         ctx do
      login = put_in(@login, ["personas", "admin", "password"], "wrong")

      assert {:error, {:shot, %{reason: msg}}} = real(ctx, %{login: login})
      assert msg =~ "did not succeed"
      assert msg =~ "/login"
      # the final URL path and the visible alert text (first line only)
      assert msg =~ "still on /login"
      assert msg =~ "Invalid email or password"
      refute msg =~ "second line"
      refute File.exists?(Path.join(ctx.dir, "shot.png"))
    end

    test "a LiveView-style form that ignores input before it connects still logs in", ctx do
      login = Map.put(@login, "path", "/lv-login")
      assert {:ok, %{text: texts}} = real(ctx, %{login: login})
      assert Enum.join(texts, "\n") =~ "Dashboard"
    end

    test "an explicit login.ready_selector is awaited before filling", ctx do
      login =
        @login |> Map.put("path", "/lv-login") |> Map.put("ready_selector", "#main.phx-connected")

      assert {:ok, %{text: _}} = real(ctx, %{login: login})
    end

    test "a ready_selector that never appears fails naming it", ctx do
      login = @login |> Map.put("ready_selector", "#never") |> Map.put("timeout_ms", 1000)
      assert {:error, {:shot, %{reason: msg}}} = real(ctx, %{login: login})
      assert msg =~ "ready_selector"
      assert msg =~ "#never"
    end

    test "an unmet success condition fails the shot with the condition in the reason", ctx do
      # The login works, but ends on /login?ok=1, which this condition rejects.
      login =
        %{@login | "path" => "/login?stay=1"}
        |> Map.put("success", %{"url_not_contains" => "/login"})

      assert {:error, {:shot, %{reason: msg}}} = real(ctx, %{login: login})
      assert msg =~ "did not succeed"
      assert msg =~ "url_not_contains"
      refute File.exists?(Path.join(ctx.dir, "shot.png"))
    end

    test "url_not_contains is honoured", ctx do
      ok = Map.put(@login, "success", %{"url_not_contains" => "/login"})
      assert {:ok, %{text: _}} = real(ctx, %{login: ok})

      bad = Map.put(@login, "success", %{"url_not_contains" => "/home"})
      assert {:error, {:shot, _}} = real(ctx, %{login: bad})
    end

    test "a login that never leaves the login path fails under the default condition", ctx do
      login = Map.put(@login, "path", "/login?stay=1")
      assert {:error, {:shot, %{reason: msg}}} = real(ctx, %{login: login})
      assert msg =~ "did not succeed"
    end

    test "a success condition the sign-in page already satisfies is refused", ctx do
      login = Map.put(@login, "success", %{"url_not_contains" => "/nowhere"})
      assert {:error, {:shot, %{reason: msg}}} = real(ctx, %{login: login})
      assert msg =~ "cannot detect a failed login"
    end

    test "a route that bounces back to the sign-in page is not shot", ctx do
      assert {:error, {:shot, %{reason: msg}}} =
               real(ctx, %{path: "/expired", entry: %{path: "/expired"}})

      assert msg =~ "redirected to /login"
      refute File.exists?(Path.join(ctx.dir, "shot.png"))
    end

    test "a route that redirects to another page is reported, not shot (bd-92wtof)", ctx do
      assert {:error, {:redirected, "/moved", "/home"}} =
               real(ctx, %{path: "/moved", entry: %{path: "/moved"}})

      refute File.exists?(Path.join(ctx.dir, "shot.png"))
    end

    test "allow_redirect keeps the redirect target's shot", ctx do
      assert {:ok, _} =
               real(ctx, %{path: "/moved", entry: %{path: "/moved", allow_redirect: true}})

      assert png?(ctx.dir)
    end

    test "a missing login field names the selector", ctx do
      login = Map.put(@login, "username_selector", "#nope")
      assert {:error, {:shot, %{reason: msg}}} = real(ctx, %{login: login})
      assert msg =~ "#nope"
    end

    # The marker path is login-gated (/home bounces an anonymous request to /login), as tonic's
    # /patients is: only the logged-in browser can see it.
    defp real_marker(ctx, marker, overrides \\ %{}) do
      config = struct!(Config, login: @login, fixture_check: %{"marker" => marker})
      real(ctx, Map.merge(%{config: config}, overrides))
    end

    test "a login-gated marker passes once the browser is logged in, before the shot", ctx do
      assert {:ok, %{text: _}} =
               real_marker(ctx, %{"path" => "/home", "contains" => "Dashboard"})

      assert png?(ctx.dir)
    end

    test "the marker is checked after post_login_path", ctx do
      login =
        @login
        |> Map.put("post_login_path", "/switch-tenant/{{persona.tenant_id}}?return_to=%2Fhome")
        |> put_in(["personas", "admin", "tenant_id"], "harbor")

      config =
        struct!(Config,
          login: login,
          fixture_check: %{
            "marker" => %{"path" => "/reports", "contains" => "Reports for harbor"}
          }
        )

      assert {:ok, %{text: _}} = real(ctx, %{login: login, config: config})
    end

    test "a marker missing after login blocks the shot and never names the page", ctx do
      assert {:error, {:fixture_marker, reason}} =
               real_marker(ctx, %{"path" => "/home", "contains" => "Not On This Page"})

      assert reason =~ "/home"
      refute reason =~ "Dashboard"
      refute File.exists?(Path.join(ctx.dir, "shot.png"))
    end

    test "a marker path that redirects away after login blocks the shot", ctx do
      assert {:error, {:fixture_marker, reason}} =
               real_marker(ctx, %{"path" => "/expired", "contains" => "Sign in"})

      assert reason =~ "/expired"
      refute File.exists?(Path.join(ctx.dir, "shot.png"))
    end

    test "a marker path that errors blocks the shot", ctx do
      assert {:error, {:fixture_marker, reason}} =
               real_marker(ctx, %{"path" => "/boom", "contains" => "boom"})

      assert reason =~ "500"
    end

    defp tenant_shot(ctx, url, overrides) do
      login = tenant_login(url)

      {marker, overrides} = Map.pop(overrides, :marker)
      fixture = if marker, do: %{"marker" => marker}
      config = struct!(Config, login: login, fixture_check: fixture)

      real(ctx, Map.merge(%{config: config, login: login}, overrides))
    end

    defp saw?({:ok, %{text: texts}}, needle), do: Enum.any?(texts, &(&1 =~ needle))

    test "tenant_url with {{path}}: the shot, its goto steps and the marker use the tenant's URL",
         ctx do
      marker = %{"path" => "/patients", "contains" => "Jordan Ellis of clinic"}

      result =
        tenant_shot(ctx, @path_form, %{
          marker: marker,
          path: "/reports",
          entry: %{tenant: "clinic", wait_for: %{"selector" => "#reports"}}
        })

      assert saw?(result, "Reports for clinic")

      stepped =
        tenant_shot(ctx, @path_form, %{
          path: "/reports",
          entry: %{steps: [%{"action" => "goto", "path" => "/patients"}]}
        })

      assert saw?(stepped, "Jordan Ellis of harbor")
    end

    test "tenant_url with {{path}}: a redirect is judged against the rewritten path", ctx do
      assert {:error, {:redirected, "/c/harbor/moved", "/c/harbor/home"}} =
               tenant_shot(ctx, @path_form, %{path: "/moved"})

      marker = %{"path" => "/moved", "contains" => "Home of harbor"}

      assert {:error, {:fixture_marker, reason}} =
               tenant_shot(ctx, @path_form, %{path: "/reports", marker: marker})

      assert reason =~ "redirected away from /c/harbor/moved"
    end

    test "tenant_url without {{path}}: visited once after login, before the marker and the shot",
         ctx do
      marker = %{"path" => "/reports", "contains" => "Reports for clinic"}

      result =
        tenant_shot(ctx, @visit_form, %{
          marker: marker,
          path: "/reports",
          entry: %{tenant: "clinic", wait_for: %{"selector" => "#reports"}}
        })

      assert saw?(result, "Reports for clinic")
      assert png?(ctx.dir)
    end

    test "tenant_url without {{path}}: a redirect is judged against the shot's own path", ctx do
      assert {:error, {:redirected, "/moved", "/home"}} =
               tenant_shot(ctx, @visit_form, %{path: "/moved"})
    end

    test "a tenant visit that errors fails the shot naming it, at the tenant stage", ctx do
      assert {:error, {:shot, %{stage: "tenant", reason: reason}}} =
               tenant_shot(ctx, "/boom?t={{tenant}}", %{path: "/reports"})

      assert reason =~ "login.tenant_url /boom?t=harbor answered 500"
      refute File.exists?(Path.join(ctx.dir, "shot.png"))
    end

    test "a tenant visit that errors with no login is still the tenant stage", ctx do
      url = "/boom?t={{tenant}}"
      login = tenant_login(url, %{"kind" => "none"})

      assert {:error, {:shot, %{stage: "tenant"}}} =
               real(ctx, %{
                 config: struct!(Config, login: login),
                 login: login,
                 path: "/open-reports"
               })
    end

    test "a tenant visit landing on a 404 shot path leaves the 404 to the shot", ctx do
      assert {:error, {:http_status, 404}} =
               tenant_shot(ctx, @visit_form, %{path: "/brand-new"})
    end

    test "tenant_url without {{path}} works with no login too", ctx do
      url = "/open-switch/{{tenant}}?return_to={{return_to}}"
      login = tenant_login(url, %{"kind" => "none"})

      result =
        real(ctx, %{
          login: login,
          path: "/open-reports",
          entry: %{tenant: "clinic", wait_for: %{"selector" => "#reports"}}
        })

      assert saw?(result, "Reports for clinic")
    end

    test "404 and 500 routes map to http_status", ctx do
      assert {:error, {:http_status, 404}} = real(ctx, %{path: "/missing"})
      assert {:error, {:http_status, 500}} = real(ctx, %{path: "/boom"})
    end

    test "steps run in order and a failing step names itself", ctx do
      steps = [
        %{"action" => "click", "selector" => "#open"},
        %{"action" => "wait_for", "selector" => "#panel", "state" => "visible"}
      ]

      assert {:ok, %{text: _}} = real(ctx, %{entry: %{steps: steps}})

      assert {:error, {:shot, %{reason: msg}}} =
               real(ctx, %{entry: %{steps: [%{"action" => "click", "selector" => "#absent"}]}})

      assert msg =~ "step 1"
      assert msg =~ "#absent"
    end

    test "wait_for, target and hide", ctx do
      steps = [%{"action" => "click", "selector" => "#open"}]

      assert {:ok, %{text: _}} =
               real(ctx, %{
                 entry: %{
                   steps: steps,
                   wait_for: %{"selector" => "#panel"},
                   target: %{"selector" => "#panel"},
                   hide: ["#stamp"]
                 }
               })

      # An element shot is smaller than the 800x600 viewport.
      assert png_size(ctx.dir) |> elem(0) < 800

      assert {:error, {:shot, %{reason: msg}}} =
               real(ctx, %{entry: %{wait_for: %{"selector" => "#never", "timeout_ms" => 300}}})

      assert msg =~ "wait_for"
    end

    test "full_page captures the whole page, clipped to 8000 px", ctx do
      assert {:ok, %{text: _}} =
               real(ctx, %{path: "/tall", entry: %{path: "/tall", full_page: true}})

      {w, h} = png_size(ctx.dir)
      assert w == 800
      assert h > 3000

      assert {:ok, %{text: _}} = real(ctx, %{path: "/tall", entry: %{path: "/tall"}})
      assert {800, 600} = png_size(ctx.dir)
    end

    test "theme local_storage, colour scheme, UTC and en-US are applied", ctx do
      theme = %{"color_scheme" => "dark", "local_storage" => %{"theme" => "dark"}, "query" => %{}}

      assert {:ok, %{text: _}} =
               real(ctx, %{
                 theme: theme,
                 entry: %{target: %{"selector" => "#theme"}}
               })

      # Pixel-compare against the same element with the light theme: they must differ in text.
      first = File.read!(Path.join(ctx.dir, "shot.png"))

      assert {:ok, %{text: _}} =
               real(ctx, %{
                 theme: %{"color_scheme" => "light"},
                 entry: %{target: %{"selector" => "#theme"}}
               })

      refute File.read!(Path.join(ctx.dir, "shot.png")) == first
    end

    test "the same shot twice is byte-identical (the page shows a millisecond clock, frozen)",
         ctx do
      opts = %{entry: %{hide: []}}
      assert {:ok, %{text: _}} = real(ctx, opts)
      first = File.read!(Path.join(ctx.dir, "shot.png"))
      assert {:ok, %{text: _}} = real(ctx, opts)
      assert File.read!(Path.join(ctx.dir, "shot.png")) == first
    end

    test "a request to a non-loopback host is blocked, not made", ctx do
      assert {:ok, %{text: _}} =
               real(ctx, %{
                 path: "/outside",
                 entry: %{path: "/outside"},
                 login: %{"kind" => "none"}
               })
    end

    test "a non-loopback base_url is refused by the runner", ctx do
      assert {:error, {:shot, msg}} = real(ctx, %{base_url: "http://203.0.113.7"})
      assert msg =~ "loopback"
    end
  end

  # width, height of the PNG written to `dir`.
  defp png_size(dir) do
    <<_sig::binary-size(16), w::32, h::32, _::binary>> = File.read!(Path.join(dir, "shot.png"))
    {w, h}
  end
end
