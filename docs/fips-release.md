# FIPS-Capable Release Build (`archeto-<ver>-fips`)

Archeto ships an optional FIPS-capable Linux x86_64 release variant (`archeto-<tag>-fips.tar.gz` and `ghcr.io/<owner>/archeto-controller:<ver>-fips`; the legacy-named `wardmast-<tag>-fips.tar.gz` and `wardmast-controller` twins are published too) whose BEAM `:crypto` NIF links OpenSSL 3 statically (`--disable-dynamic-ssl-lib`, `no-shared`) and bundles the OpenSSL 3 FIPS provider (`fips.so`) so FIPS mode can be enabled at boot with `WARDMAST_FIPS=1`.

The standard non-FIPS release (`archeto-<tag>-linux.tar.gz` and `archeto-controller:<ver>`) is unchanged.

## Expected Validated Module and Deployer Responsibility

- **Expected module**: OpenSSL 3.5.9 FIPS Provider (`openssl/ossl-modules/fips.so`, built from upstream `openssl-3.5.9.tar.gz` via `scripts/build-release-otp.sh --fips`).
- **Expected CMVP validation**: OpenSSL FIPS Provider 3.5.9 corresponds to NIST CMVP FIPS 140-3 Certificate #5586.
- **Deployer responsibility**: Confirming the active CMVP certificate, validating that the module binary hash/HMAC (`openssl/fipsmodule.cnf`), host OS/architecture coverage, and runtime operational environment satisfy your compliance boundary is the **deployer's** responsibility.

## Building

1. Build OTP 29 with OpenSSL 3.5.9 FIPS support:

       bash scripts/build-release-otp.sh --fips --prefix /opt/otp-fips

2. Assemble the release with `WARDMAST_FIPS_BUILD=1`:

       WARDMAST_FIPS_BUILD=1 WARDMAST_FIPS_OPENSSL_DIR=/opt/otp-fips/openssl MIX_ENV=prod mix release archeto

This bundles:
- `openssl/ossl-modules/fips.so` (the OpenSSL 3 FIPS provider module, ELF `NEEDED` glibc-only)
- `openssl/openssl.cnf` (portable self-contained config with `fipsmodule.cnf` `[fips_sect]` inlined)
- `openssl/fipsmodule.cnf` (the `fipsinstall` output for auditing)

### Pre-release CI verification

`.github/workflows/fips.yml` runs the full `build-fips` pipeline (OTP + OpenSSL 3.5.9 FIPS build, verification probe, release assembly, tarball/glibc/shared-lib checks, `WARDMAST_FIPS=1` smoke boot, and a local `wardmast-controller` image build/eval) without publishing on any PR or `main` push touching FIPS/release files, and via `workflow_dispatch`.

## Booting in FIPS Mode

Set `WARDMAST_FIPS=1` (or `true`) in the service environment:

```sh
export WARDMAST_FIPS=1
```

At boot:
1. `rel/env.sh.eex` (and `bin/ward`) detects `WARDMAST_FIPS=1`, exports `OPENSSL_CONF=$RELEASE_ROOT/openssl/openssl.cnf` and `OPENSSL_MODULES=$RELEASE_ROOT/openssl/ossl-modules`, and adds `-crypto fips_mode true` to `ELIXIR_ERL_OPTIONS` before the BEAM starts. If the release does not bundle the FIPS provider, `env.sh` exits immediately with a clear error.
2. `config/runtime.exs` and `Archeto.Application.start/2` call `Archeto.Fips.enforce_from_env!/0`, which verifies `:crypto.info_fips() == :enabled` and `fips_provider_available == true`, failing fast with a clear error if FIPS is unavailable (for example, `:not_supported` on a non-FIPS OTP build).

## Doctor Verification

`arb server doctor` (`GET /api/server/fips`, `Archeto.Fips.status/0`) reports:
- `[ ok ] FIPS cryptography` when `crypto:info_fips() == enabled`, including the OpenSSL FIPS provider version (`fips_provider_buildinfo`) and linked OpenSSL version.
- `[fail]` if `WARDMAST_FIPS=1` was requested while FIPS mode is not enabled.
- `[n/a ]` when running a standard non-FIPS build or a FIPS-capable build without `WARDMAST_FIPS=1`.

## TLS Restrictions Under FIPS Mode

When `Archeto.Fips.enabled?/0` is true:
- **Phoenix Endpoint (`ArchetoWeb.Endpoint`)** `:https` (if configured), **Pod Channel listeners** (`Archeto.NodeAgent.PodChannel.Tls` on `:9443` and `:9444`), **outbound `Req` / `Finch` HTTP** (`Archeto.Fips.ReqPlugin` on the server/agent, `ArchetoCli.FipsReqPlugin` on the `archeto`/`arb` CLI escript, and `ArchetoWeb.Finch`), and **Node Agent WebSocket** (`Archeto.NodeAgent.WsClient`) restrict TLS to:
  - Protocols: TLS 1.3 and TLS 1.2 (or TLS 1.2-only when `ARCHETO_BRIDGE_TLS12_ONLY=true`)
  - Ciphers: AES-256-GCM and AES-128-GCM with ECDHE/DHE-RSA (`TLS_AES_256_GCM_SHA384`, `TLS_AES_128_GCM_SHA256`, `ECDHE-{ECDSA,RSA}-AES{256,128}-GCM-SHA{384,256}`, `DHE-RSA-AES{256,128}-GCM-SHA{384,256}`) — `chacha20_poly1305`, `dhe_dss`, static `ecdh_*`, CBC, 3DES, and RC4 are excluded
  - Curves / Groups: NIST P-384, P-256, P-521 (`:secp384r1`, `:secp256r1`, `:secp521r1`) — `x25519`, `x448`, and `brainpool*` are excluded
  - Signature algorithms: NIST ECDSA, RSA-PSS, RSA-PKCS1 with SHA-256/384/512
  - **`Req` `plugins:` caveat**: `Req.default_options/1` registers the FIPS TLS plugin globally, and `Req.new/2` merges options via `Keyword.merge/2`. Any `Req` call site that passes its own `plugins:` option replaces the global list and skips FIPS TLS unless it explicitly includes `Archeto.Fips.ReqPlugin` (or `ArchetoCli.FipsReqPlugin`).

## Cryptographic Primitive Audit

| Call Site | Primitive | Disposition Under FIPS |
|---|---|---|
| `Archeto.Vault` (`Cloak` / `AshCloak`) | `Cloak.Ciphers.AES.GCM` (`:aes_256_gcm`, 32-byte key, 12-byte random IV) | **Approved** — `Archeto.Vault.init/1` enforces `:aes_256_gcm` + 32-byte key + 12-byte IV when FIPS is active. |
| `ArchetoWeb.Endpoint` (`Plug.Session` cookie) | `Plug.Crypto.MessageVerifier` (HMAC-SHA256) + `Plug.Crypto.KeyGenerator` (PBKDF2-HMAC-SHA256) | **Approved (FIPS-gated salt length)** — OpenSSL FIPS PBKDF2 requires salts >= 16 bytes (128 bits). `ArchetoWeb.Endpoint.session_signing_salt/1` returns a 17-byte salt (`"RokS/WOw-fips-16b"`) under FIPS and keeps the 8-byte `"RokS/WOw"` salt when FIPS is inactive. `encryption_salt` (ChaCha20-Poly1305) is unused. |
| `ArchetoWeb.Endpoint` (`Phoenix.LiveView` tokens & flash) | `Phoenix.Token` / `Plug.Crypto` (HMAC-SHA256 + PBKDF2-HMAC-SHA256) | **Approved (FIPS-gated salt length)** — `Phoenix.LiveView.Utils.salt!/1` requires a binary `:signing_salt`, so `config/runtime.exs` and `ArchetoWeb.Application.apply_fips_live_view/2` upgrade the 8-byte `"0ekr3cZr"` salt to `"0ekr3cZr-fips-16b"` (17 bytes, making `"flash:" <> salt` 23 bytes) when FIPS is active. |
| `Archeto.MCP` scope tokens | `Plug.Crypto.sign/4` + `Plug.Crypto.verify/4` (HMAC-SHA256 + PBKDF2-HMAC-SHA256) | **Approved** — Uses 20-byte salt `"arbiter.mcp.scope.v1"` (>= 16 bytes). |
| `Archeto.NodeAgent.PodChannel.Cert` | ECDSA P-256 (`:secp256r1`) + SHA-256 signatures; RFC 7093 Method 1 truncated SHA-256 (`binary_part(:crypto.hash(:sha256, pub), 0, 20)`) for SKI/AKI | **Approved** — Replaced legacy SHA-1 key-id derivation. |
| `Archeto.Worker.CliFetcher.Integrity` | `:sha256` / `:sha384` / `:sha512` | **Approved** — Rejects SHA-1 manifests. |
| `ArchetoCli.Cmd.ReleaseDeploy.AppUpdate` | SHA-256 digest + Ed25519 signature verification | **Approved** (OpenSSL 3.5+ FIPS Ed25519 / SHA-256). |
| `Archeto.Worker.GitCredential` (GitHub App JWT) | RS256 (`:public_key.sign(..., :sha256, key)`) | **Approved**. |
| Non-security hashes / fingerprints / IDs | `:crypto.hash(:sha256, ...)` and `:crypto.strong_rand_bytes/1` | **Approved / Non-security** — All direct `:crypto.hash/2` calls in `apps/` use `:sha256`. `Bandit.WebSocket.Handshake` uses SHA-1 solely for RFC 6455 `Sec-WebSocket-Accept` protocol framing (permitted by OpenSSL 3 FIPS). |

## Database encryption at rest (SQLCipher)

`docs/database-encryption.md` covers full-database encryption (BND-8): SQLCipher's cipher suite (AES-256-CBC, HMAC-SHA512, PBKDF2-HMAC-SHA512) is OpenSSL-provided and approved, so it can run on this build's FIPS provider when its libcrypto is the same OpenSSL 3.5.x line; that has **not** been exercised under the FIPS provider yet (see the "FIPS (BND-7) compatibility" section there). `GET /api/server/db_encryption` reports `fips_mode` beside the cipher.
