# Licensing Model

**Status:** Current. This document describes the licensing position as it stands today and nothing else. Earlier reasoning is kept in [`docs/history/licensing-decisions-2026.md`](history/licensing-decisions-2026.md).
**Companion to:** [Core/Pro Extension Seams](pro-extension-seams.md) (where the paid tier plugs into the core).

---

## 1. The core licence

The Archeto core, this repository, is licensed under the **Functional Source License, Version 1.1, ALv2 Future License**, SPDX id **`FSL-1.1-ALv2`**. The full text is in [`LICENSE`](../LICENSE); the copyright notice is in [`NOTICE`](../NOTICE). Archeto has a single copyright holder, and contributors grant relicensing rights through the CLA (§6).

GitHub shows the licence as "Other" (`NOASSERTION`) because its detector (Licensee) only matches the choosealicense.com list, which has no FSL-1.1-ALv2 entry; the SPDX id in the manifests below carries the name.

Every package manifest in the repository that carries a licence field uses the same id. Where a format has no licence field (the Homebrew cask, the Helm chart), a comment says so and points here.

## 2. What source-available means for users

The source is public. You may:

* use Archeto for any purpose except a competing use (below);
* read, modify and self-host it;
* redistribute it, with the licence, for permitted purposes.

You may **not** use it to offer a **competing commercial product or hosted service**: something that substitutes for Archeto, or that offers substantially similar functionality to what Archeto offers. `LICENSE` is the authority on the exact terms; this summary does not replace it.

Archeto is source-available, not OSI-approved open source, until a release converts (§3).

## 3. The two-year conversion

Each release converts automatically to **Apache-2.0** on the **second anniversary** of the date that release was made available. After that date, that release is plain Apache-2.0 with no competing-use restriction. The conversion is a term of the licence itself, so it needs no further action from us and cannot be withdrawn.

## 4. Earlier releases stay Apache-2.0 and forkable

Releases published before the relicense (#1361) were published under Apache-2.0, and that grant is irrevocable. They stay Apache-2.0 permanently and stay publicly forkable, including their history and tags. This includes the nodes code published from 2026-10-06 onward, before the relicense.

Likewise, **every published release stays forkable under the terms it was published with**. Removing a capability from future versions of this repository never withdraws a release that is already out.

## 5. The paid tier: a private repository plus a licence-keyed bundle

The paid tier is a **separate private repository**, built and shipped as a **compiled bundle**. It is enabled by an **offline licence key** that is verified locally, with no call to a licensing server. It is not published to Hex or npm.

* The repository has **no in-repo licence zoning** (no `ee/` directory, no per-file proprietary markers) and **no dual licensing**.
* The bundle plugs into the core through the extension seams documented in [Core/Pro Extension Seams](pro-extension-seams.md). Registration is install-global, selection stays per workspace, and an extension can add keys but can never shadow one the core already registers.
* The bundle is loaded per release, not per workspace.

### Protection levels

What protects each part, and why the choice differs. Copyright over largely agent-authored code is thin, so the paid tier does not rely on it.

| Level | What | Protection |
|---|---|---|
| Core | This repository | `FSL-1.1-ALv2`: the competing-use restriction, enforced by licence terms and copyright. Becomes Apache-2.0 per release after two years. |
| Pre-relicense releases | Releases published under Apache-2.0 | None needed or possible: irrevocably Apache-2.0 and forkable. |
| Paid tier | The private repository and its bundle | Contract (the customer licence terms), trade secret (the source is never distributed) and the licence key. Not copyright alone. |
| Licence key | The offline key that enables the bundle | A technical control, not a security boundary. It keeps honest customers honest; the contract is what binds. |

## 6. Contributor License Agreement (CLA)

External contributions require a signed **Contributor License Agreement**. A Developer Certificate of Origin (DCO) is not enough: a DCO only certifies the right to submit a contribution under the repository's licence, and grants the maintainer no right to relicense it.

The CLA grants the maintainer the rights to relicense and to use contributions in the paid tier. Without it, a contribution to the core would be locked to the licence it arrived under, and the maintainer could not adapt it into the paid tier or move it between licences. The CLA is what made the move to FSL possible. See [CONTRIBUTING.md](../CONTRIBUTING.md) for the signing process.

## 7. Tier boundary policy

### The free core

The free core is **the full core on one machine, for one person, self-hosted**.

The free tier includes the GitHub and GitLab integrations, plus **one** enterprise tracker workspace (Jira, Linear or Shortcut). Beyond that is Pro.

### Paid-tier features

**Pro** is for one developer who goes beyond one box:

* remote execution;
* account pools;
* tracker workspaces past the free limit.

**Team** is priced per seat and is for groups:

* users and SSO;
* merge policy;
* audit export;
* review engagements.

This list names the features. It states no prices, and no limits other than the single enterprise tracker workspace above; the rest are published with the tiers, not here.

### Moving a capability from core to a paid tier

A capability that moves from core to a paid tier:

1. gets a **60-day grandfather period**, during which existing users keep it;
2. gets an entry in the release notes of the release that announces the move.

Moves are the exception. Whatever is already published stays forkable (§4).

### The "never in core first" rule

A feature intended for the paid tier is **never shipped in the core repository first**. Once code is published here under any licence, a copy of it is public and cannot be withdrawn. Paid-tier features are built in the private repository from the start. A capability that already shipped in core is not covered by this rule; moving it to a paid tier follows "Moving a capability from core to a paid tier" above.
