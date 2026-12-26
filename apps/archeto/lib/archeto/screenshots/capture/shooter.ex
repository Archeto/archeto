defmodule Archeto.Screenshots.Capture.Shooter do
  @moduledoc """
  Takes one screenshot of one running route.

  `spec` is `%{role:, base_url:, path:, entry:, out_file:, config:, viewport:, theme:,
  timeout_s:, sandbox:, app:, scratch:, ctx:}`: `path` is the route for this role (`before_path` at
  the base), as the plan wrote it (a shooter applies `config.login`'s `tenant_url` to it itself,
  `Archeto.Screenshots.Tenant`), `entry` the `Archeto.Screenshots.Plan` entry (steps, wait_for,
  target, tenant, ...),
  `viewport` / `theme` the resolved config maps. `sandbox` is the capture's
  `Archeto.Screenshots.Capture.Sandbox` and `app` the booter's handle on the app inside it: a
  shooter that starts a browser runs it through `sandbox.browser/3` and reaches the app with
  `sandbox.reach/1`, or refuses. `scratch` is a fresh directory for this shot alone (the only
  place a browser should write). On success the shooter has written the image to `out_file` and returns
  `{:ok, %{text: [String.t()]}}`: the page's visible text and its `alt`/`title` values, which the
  capture step scans for data that must not leave (`Capture.Safety`, bd-995svb). A bare `:ok`
  reports no text, so the shot is withheld (`scan-unavailable`): an unscanned page is never trusted.

  A route that does not exist returns `{:error, {:http_status, 404}}`; the capture step reads that
  as "absent at this commit" (a new or removed route). Any other status is a route error. Anything
  else that goes wrong is `{:error, {:shot, detail}}`, where `detail` is a reason string or, when
  the shooter can place the failure (bd-vfpug2), `%{reason:, stage:, step:, selector:, matched:}`:
  `stage` one of `"login"`, `"tenant"`, `"marker"`, `"navigate"`, `"step"`, `"wait_for"`,
  `"capture"`; `step` 1-based; `matched` the elements a strict-mode selector matched.

  A shooter that checks `config.fixture_check.marker` inside its logged-in browser session
  (`Config.marker_in_session?/1`, bd-ckriya) returns `{:error, {:fixture_marker, reason}}` when the
  marker is not there, **before** it takes the shot; the capture step reads that as the
  `:fixture_marker_mismatch` failure, so nothing is shot. `reason` names the path and the problem
  and never any page content.
  """

  @callback shoot(map()) ::
              :ok
              | {:ok, %{required(:text) => [String.t()]}}
              | {:error,
                 {:http_status, integer()} | {:shot, term()} | {:fixture_marker, String.t()}}
end
