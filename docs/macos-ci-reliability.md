# macOS CI reliability: never-acquired runners (bd-2mccm6, #1921)

`.github/workflows/macos.yml` runs on every push to main. GitHub sometimes
ends a macOS job with "job was not acquired by Runner". The mechanism that
keeps that from reddening main is in the header of `macos.yml`; the pieces are
`scripts/macos_ci_classify.exs` (classifier), `macos-retry.yml` (one retry) and
`macos-stale.yml` (3-day alarm). Tests: `apps/archeto/test/scripts/macos_ci_classify_test.exs`
with job JSON under `apps/archeto/test/fixtures/macos_ci/`.

## Recorded job data (coordinator, 2026-12-19)

Source: `gh api repos/Archeto/archeto/actions/runs/<id>/jobs` over the last 38
failed `macos.yml` runs, non-success jobs only.

**Never acquired: 48 jobs, all the same shape**

| field | value |
| --- | --- |
| conclusion | `cancelled` (never `failure`) |
| status | `completed` |
| runner_name | `""` (empty string, not null) |
| runner_id | `0` |
| runner_group_name | `""` |
| steps | `[]` |
| started_at -> completed_at | ~15-30 min apart (the queue timeout) |
| labels | `["macos-15"]` |

Example: run 50376560988, job "macOS test (archeto_web 2/2)": cancelled,
runner_name "", runner_id 0, 0 steps, 20:04:27Z -> 20:28:57Z.

**Real failures: 33 jobs**: conclusion `failure`, runner_name
`GitHub Actions <id>`, non-zero runner_id, 3 or 12 steps. No never-acquired job
was `failure`; no real failure had an empty runner.

## Classification

Never acquired = completed, not success, no runner (`runner_id == 0` or empty
runner_name) and no steps, whatever the conclusion. Neutral and retried once
(one run-level `gh run rerun --failed`, which re-runs cancelled jobs too and is
refused per-job while a run is in progress). A `cancelled` job that had a runner (user or concurrency cancel) is
neutral but not retried. Any other failure is real: red, never retried.

Because the matrix jobs are `cancelled`, the run can conclude `success` (the
`always()` aggregate is neutral), so `macos-retry.yml` does not gate on the run
conclusion; the classifier decides.

Note: the individual cancelled check runs still show on the commit until the
retry replaces them. Not verifiable without a live run.
