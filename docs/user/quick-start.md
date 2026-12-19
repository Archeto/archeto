# Quick start

From a fresh Mac to your first merged ticket in about 15 minutes. Archeto
works with **Elixir repos today**; Go, TypeScript and Python are next. Each
step below links the page that covers it in full.

You need: a Mac (macOS 13+, Apple silicon), `git`, an agent CLI such as Claude
Code that you are already signed in to, and an Elixir git repository you can
safely try a small change on, with its remote on GitHub or GitLab.

## 1. Install

```sh
brew tap archeto/tap
brew install --cask archeto-desktop    # desktop app
brew install archeto                   # the archeto CLI
```

Open the app. A build marked unsigned needs right-click > **Open** the first
time. Not on a Mac, or no Homebrew? See [Install](install.md).

## 2. Walk the setup wizard

A new install opens the setup wizard: workspace, repo, tracker, provider and
first ticket. Create a workspace, then continue. The full walk-through is
[First run](first-run.md).

## 3. Register your Elixir repo

In the wizard's **Repo** step, give the path to your checkout and press
**Check**. Archeto reads the remote, the default branch and `.tool-versions`.
For the tracker step, choose **None** to start, or connect GitHub or GitLab;
the options are in [Repos and trackers](repos-and-trackers.md). Check that
your agent CLI is signed in on the **Provider** step
([Providers and accounts](providers-and-accounts.md)).

## 4. File a small ticket

Pick a change you can judge at a glance, such as fixing a typo in the README.

```sh
archeto ticket create "Fix the typo in the README" --repo my-project \
  --acceptance "README says 'receive'"
archeto ticket promote <id>
```

Use the name you gave the repo in place of `my-project`. A Ready ticket is
started by the autopilot; [Running and reviewing work](running-and-reviewing.md#file-and-start-a-ticket)
covers dispatching one by hand.

## 5. Watch it go through review and merge

Open the dashboard (the app does this for you, or browse to
`http://127.0.0.1:4848`). Follow the worker on **Workers**; when it finishes,
the review gate reads its pull request against your acceptance criteria, and
the merge queue lands it once CI passes. See
[Watch a worker](running-and-reviewing.md#watch-a-worker),
[Review](running-and-reviewing.md#review) and
[Merging](running-and-reviewing.md#merging).

When the ticket reaches Closed, your change is on the default branch.

## Where to go next

- [Free and Pro](free-and-pro.md): what the free core includes.
- [Backup and key recovery](backup-and-key-recovery.md): do this before you rely on the install.
- [Troubleshooting](troubleshooting.md): if a step above does not go as written.
