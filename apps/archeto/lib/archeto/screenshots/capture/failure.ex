defmodule Archeto.Screenshots.Capture.Failure do
  @moduledoc """
  Why a capture did not produce its before/after pairs. `code` is the stable, machine-readable
  reason (the ReviewGate and the PR section act on it); `message` is the human sentence.

  | code | meaning |
  |---|---|
  | `:manifest_missing` | the worker's `.arbiter/screenshots.json` is not there |
  | `:manifest_invalid` | it is there but does not validate (`detail` = the errors) |
  | `:diff_failed` | git could not say which files changed |
  | `:checkout_failed` | a commit's source tree could not be extracted |
  | `:boot_failed` | the app did not boot at `role` (`detail` = phase and output; for a capture service that did not come up, phase `:services` with the service, reason and its log tail) |
  | `:deps_failed` | the offline Mix deps cache (`deps.mix`) could not be built (bd-3glf2a) |
  | `:fixture_marker_mismatch` | the booted app did not pass `fixture_check.marker` (it may be running on real data); nothing was shot (bd-995svb) |
  | `:app_not_ready` | the booted app stopped answering before the side's first navigation (`server_log` has its output tail) |
  | `:route_error` | a route answered with an error status (or was missing at both commits) |
  | `:step_failed` | a `steps`, `wait_for` or `target` selector of the plan failed in the browser at `role` (bd-vfpug2); at the head it is the worker's to fix, at the base alone the shot is new |
  | `:shot_failed` | the browser failed some other way (login, navigation, a crash, a hang) |
  | `:budget_exceeded` | the pass ran out of its `budget_seconds` |
  | `:config_invalid` | the repo's `screenshots` config does not validate, so nothing was attempted (`detail` = the errors; bd-bimkot) |
  | `:no_checkout` | the ReviewGate had no worktree, head or merge-base to capture from, so nothing was attempted (bd-bimkot) |

  A browser failure the runner could place also carries `stage` (`login`, `tenant`, `marker`,
  `navigate`, `step`, `wait_for`, `capture`), the 1-based `step` index and the `selector`.
  A capture that ran to the end records each failed shot in the result's `failures`; `others` holds
  the further failures when the whole capture fails.
  """

  @enforce_keys [:code, :message]
  defstruct [
    :code,
    :message,
    :role,
    :shot,
    :detail,
    :server_log,
    :stage,
    :step,
    :selector,
    others: []
  ]

  @type code ::
          :manifest_missing
          | :manifest_invalid
          | :diff_failed
          | :checkout_failed
          | :boot_failed
          | :deps_failed
          | :app_not_ready
          | :fixture_marker_mismatch
          | :route_error
          | :step_failed
          | :shot_failed
          | :budget_exceeded
          | :config_invalid
          | :no_checkout

  @type t :: %__MODULE__{
          code: code(),
          message: String.t(),
          role: String.t() | nil,
          shot: String.t() | nil,
          detail: term(),
          server_log: String.t() | nil,
          stage: String.t() | nil,
          step: pos_integer() | nil,
          selector: String.t() | nil,
          others: [t()]
        }

  @doc "Build a failure; `fields` are `:role`, `:shot`, `:detail`, `:stage`, `:step`, `:selector`."
  @spec new(code(), String.t(), keyword()) :: t()
  def new(code, message, fields \\ []),
    do: struct!(__MODULE__, [code: code, message: message] ++ fields)

  @doc "A JSON-safe map of the failure."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = f) do
    base = %{
      "code" => Atom.to_string(f.code),
      "message" => String.replace_invalid(f.message),
      "role" => f.role,
      "shot" => f.shot,
      "detail" => json(f.detail),
      "server_log" => json(f.server_log)
    }

    [{"stage", f.stage}, {"step", f.step}, {"selector", f.selector}]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.into(base)
  end

  @error_line_regex ~r/\*\* \(|\(EXIT\)|\berror\b|\bfailed\b|eaddrinuse|econnrefused|connection refused|socket closed|exited with status/i
  @stacktrace_frame_regex ~r/\A\([^)]+\)\s+\S+:\d+:/

  @doc """
  The last non-stacktrace error line in `text`, or `nil` when none matches.

  Skips Elixir/Erlang stacktrace frame lines (like `(plug 1.16.0) lib/plug/error.ex:12: ...`)
  so a frame referencing an `error.ex` file never shadows the exception header above it.
  """
  @spec last_error_line(term()) :: String.t() | nil
  def last_error_line(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or &1 =~ @stacktrace_frame_regex))
    |> Enum.filter(&(&1 =~ @error_line_regex))
    |> List.last()
  end

  def last_error_line(_), do: nil

  # An app's or a service's output need not be UTF-8 (and a tail can cut a character in two):
  # what goes into `capture.json` always is.
  defp json(nil), do: nil
  defp json(v) when is_binary(v), do: String.replace_invalid(v)

  defp json(v) when is_list(v),
    do: if(Enum.all?(v, &is_binary/1), do: Enum.map(v, &json/1), else: inspect(v))

  defp json(v), do: String.replace_invalid(inspect(v))
end
