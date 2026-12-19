# Archeto user guide

Archeto turns tickets into reviewed, merged code, and works with Elixir repos today (Go, TypeScript and Python are next). You file a ticket, a
**worker** (an AI coding agent) does the work in its own git worktree, a
**review gate** checks the result, and the **merge queue** lands it. You watch
from a dashboard in your browser or the desktop app, or from the `archeto`
command line.

This guide is for the person using Archeto. If you are setting up an AI
**coordinator** session that drives Archeto for you, run `archeto init` — it
writes the coordinator's own documents (`AGENTS.md` and `docs/*.md`) into the
directory you give it. Those are not part of this guide.

## Pages

| Page | Read it to |
| --- | --- |
| [Quick start](quick-start.md) | Go from install to your first merged ticket in about 15 minutes |
| [Free and Pro](free-and-pro.md) | See what the free core includes and what the paid tiers will add |
| [Install](install.md) | Put Archeto on a Mac, a Linux desktop, or a Linux server |
| [First run](first-run.md) | Walk the setup wizard from an empty install to your first ticket |
| [Repos and trackers](repos-and-trackers.md) | Register git repos and connect GitHub, GitLab, Jira, Linear or Shortcut |
| [Providers and accounts](providers-and-accounts.md) | Sign in to Claude, Codex and other agent CLIs, and manage accounts and limits |
| [Running and reviewing work](running-and-reviewing.md) | Dispatch tickets, watch workers, read reviews, land merges |
| [Backup and key recovery](backup-and-key-recovery.md) | Back up the database and the encryption key, and recover from a loss |
| [Upgrade](upgrade.md) | Move to a new version, and roll back |
| [Troubleshooting](troubleshooting.md) | Diagnose a server that will not start, a worker that will not run, a CLI that cannot connect |

## The ideas in one minute

| Term | Meaning |
| --- | --- |
| **Workspace** | A group of repos, tickets and settings. Most people have one. |
| **Repo** | A git checkout on the machine that runs Archeto. Workers get their own worktree of it; your checkout is not changed. |
| **Ticket** | A unit of work. States: Backlog, Blocked, Ready, In progress, Merging, Verifying, Closed. Only Ready tickets are started. |
| **Worker** | An agent run on a provider's CLI under your login. |
| **Provider / account** | The agent service (Claude, Codex, …) and the identity its quota and limits belong to. |
| **Review gate** | The automated review a worker's pull request must pass before it merges. |
| **Merge queue** | Lands approved pull requests, re-checking CI and conflicts. |

## Conventions

- `archeto` is the command line. `archeto help` prints every command, and every
  command accepts `--help`. Most accept `--json`.
- Dashboard page names (Board, Tickets, Workers, Providers, Settings, …) are
  the entries in the left-hand menu.
- The dashboard is at `http://127.0.0.1:4848` unless the desktop app chose
  another port (it opens the right one for you).
- Older installs use different file and service names;
  the one-time migration is in [Upgrade](upgrade.md#upgrading-older-installs).

## Going deeper

The reference runbooks next to this guide go further than a first-time user
needs: [self-update](../self-update.md), [secrets at rest](../secrets-at-rest.md),
[Cloak key rotation](../cloak-key-rotation.md), [remote access](../remote-access.md),
[running on macOS](../running-on-macos.md), [the desktop shell](../desktop-shell.md),
[worker security](../worker-security.md) and [external trackers](../external-trackers.md).
