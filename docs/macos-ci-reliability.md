# macOS CI reliability: never-acquired runners (bd-2mccm6, #1921)

`.github/workflows/macos.yml` runs on every push to main. GitHub sometimes
ends a macOS job with "job was not acquired by Runner". The mechanism that
keeps that from reddening main is in the header of `macos.yml`; the pieces are
`scripts/macos_ci_classify.exs` (classifier), `macos-retry.yml` (one retry) and
`macos-stale.yml` (3-day alarm). Tests: `apps/archeto/test/scripts/macos_ci_classify_test.exs`
with job JSON under `apps/archeto/test/fixtures/macos_ci/`.

Classification: a completed job with conclusion `failure` or `cancelled`, no
`runner_name` and no `steps` is *never acquired* (neutral, retried once). A job
that had a runner or steps and failed is a *real failure* (red, never retried).

## Recorded job data from past runs: NOT YET RECORDED

The task asked for the conclusion/steps/runner_name of at least two past
never-acquired runs. The worker that wrote this had no `gh` and no GitHub API
access, so it could not fetch them, and the fixtures are written to the shape
the task describes, not copied from a real run. Fill this in by running, for
each red run:

    gh api repos/OWNER/REPO/actions/runs/RUN_ID/jobs --jq '.jobs[] | {name, conclusion, runner_name, runner_id, steps}'

and, if a never-acquired job turns out to be `cancelled` or to carry a
`runner_name`, adjust `MacosCiClassify.class/1`.
