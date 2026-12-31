# VIMS Runtimes

Pre-compiled, cross-platform binaries and container images for VIMS agent shells, keyed
on each upstream project's commit SHA. Built weekly on this public repo's
GitHub Actions; consumed by [VIMS](https://vims.com)
and anyone else who wants reproducible shell runtimes without a 90-minute
cold compile.

## Shells

| Shell      | Upstream                                         | Language              |
|------------|--------------------------------------------------|-----------------------|
| openclaw   | https://github.com/openclaw/openclaw             | TypeScript / Node     |
| zeroclaw   | https://github.com/zeroclaw-labs/zeroclaw        | Rust                  |
| nanoclaw   | https://github.com/qwibitai/nanoclaw             | TypeScript / Node     |
| nemoclaw   | https://github.com/nvidia/nemoclaw               | Python (NeMo)         |
| noca       | https://github.com/NVIDIA/NOCA                  | Go CLI / OpenShell   |
| mirofish   | https://github.com/HelloVIMS/MiroFish            | Python (PyInstaller)  |
| picoclaw   | https://github.com/sipeed/picoclaw               | Go                    |
| hermes     | https://github.com/nousresearch/hermes-agent     | Python (pipx)         |
| openfang   | https://github.com/openfang/openfang             | Rust (Tauri)          |
| freehand   | https://github.com/microsoft/FreeHand            | Python (Docker only)  |

Freehand runs bash without per-command approval. It ships separately as
`ghcr.io/hellovims/runtimes/freehand:0.1.6` for Linux amd64 and arm64.
Build locally with `docker build -t ghcr.io/hellovims/runtimes/freehand:0.1.6 freehand`.
Use it through the confined VIMS Docker launcher, never with a host shell
or provider key. It accepts non-streaming text turns only, with history
supplied by VIMS. Each request starts a fresh CLI session in the instance workspace.

### NVIDIA NOCA

Run `python3 scripts/install-noca.py` on the VIMS daemon host. It checks
NVIDIA's pinned v0.0.2 archive and installs the operator CLI only. Add
`$HOME/.vims/runtimes/noca` to PATH for the
[upstream setup](https://github.com/NVIDIA/NOCA/blob/v0.0.2/hosted_docs/docs/quickstart/index.mdx).
Use Linux or macOS (Windows operators need WSL2); the controller target
must be a separate, isolated VM. Configure the NOCA router and link a
native sandbox with image verification enabled. Leave tool approvals on.
In VIMS, select Agents > Runtimes > NVIDIA NOCA > Find sandboxes.
The CLI, not VIMS, manages VM provisioning, credentials and tool approval.

## Simulation runtimes

### NVIDIA Isaac Sim

The optional [Isaac Sim 6.3.0 installer](scripts/install-isaac-sim.py) targets
DGX Spark with DGX OS 7, Linux ARM64 and Python 3.11+. It downloads the
standalone archive from NVIDIA, not GitHub. No Isaac Sim binary or asset pack
is mirrored here. Allow at least 50 GiB free and GPU capacity for warmup.

```sh
python3 scripts/install-isaac-sim.py
```

Review the dry run and [NVIDIA license](https://docs.omniverse.nvidia.com/eula).
Only if you accept, append `--accept-eula --execute`. To reuse an official
ZIP, add `--archive /path/to/isaac.zip`. Combine that option with
`--verify-only` to check the pinned SHA-256 without installing.

The installer refuses to overwrite `~/isaacsim` or an existing desktop
launcher. It runs NVIDIA's compatibility checker, post-install and shader
warmup, not the interactive editor. On failure, inspect the output and
`~/isaacsim/install-warmup.log` if warmup started. In VIMS, check
**Coder or Game Studio > Environment > NVIDIA Isaac Sim**. Other platforms:
use [NVIDIA's workstation guide](https://docs.isaacsim.omniverse.nvidia.com/latest/installation/install_workstation.html).

## Agent shell targets

`darwin-arm64` · `darwin-amd64` · `linux-amd64` · `linux-arm64` · `windows-amd64`

**NanoClaw is the exception.** NanoClaw v2 is a checkout-rooted app (it reads
`package.json`, `templates/` and `container/` from its working directory and
builds its agent image from that tree), so a single-file binary cannot run it.
Its `nanoclaw-<target>` asset is a gzip'd tar of the built tree (`dist/` plus
`node_modules`), which VIMS unpacks and stages one root per instance from.
`node_modules` holds per-platform optional dependencies, so the tree is built
natively only: `linux-amd64`, `linux-arm64`, `darwin-arm64`. NanoClaw does not
run on Windows, and there is no `darwin-amd64` build.

## Layout

Each release is `<shell>-<sha12>` where `<sha12>` is the first 12 chars of
the upstream commit. The release contains one asset per platform:

```
openclaw-a3b2c1d4e5f6
├── openclaw-darwin-arm64
├── openclaw-darwin-amd64
├── openclaw-linux-amd64
├── openclaw-linux-arm64
└── openclaw-windows-amd64.exe
```

## Usage

### Resolve current upstream SHAs

```bash
git ls-remote https://github.com/openclaw/openclaw HEAD | cut -f1 | head -c 12
```

### Download a specific binary

```bash
SHA12=a3b2c1d4e5f6
curl -fL -o openclaw \
  https://github.com/HelloVIMS/Runtimes/releases/download/openclaw-$SHA12/openclaw-linux-amd64
chmod +x openclaw
```

### Or with `gh`:

```bash
gh release download openclaw-$SHA12 \
  --repo HelloVIMS/Runtimes \
  --pattern 'openclaw-linux-amd64'
```

## Building

The full build matrix runs on schedule a weekly schedule and on manual
dispatch. Per-shell SHA-keyed cache means re-runs against unchanged
upstreams are near-instant.

```bash
gh workflow run build-runtimes.yml --repo HelloVIMS/Runtimes
gh workflow run build-runtimes.yml --repo HelloVIMS/Runtimes \
  -f only=mirofish,openfang   # rebuild a subset
```

## Patches

Most shells are built from upstream unmodified. Where VIMS needs a change
upstream hasn't taken, the build applies `patches/<shell>/*.patch` to the
fresh checkout (`apply_runtime_patches` in `scripts/update-runtimes.sh`). A
patch upstream has merged is skipped automatically; one that stops applying
fails the build instead of shipping an unpatched runtime.

| Shell | Patch | Why |
|-------|-------|-----|
| `mirofish` | `entry.py` | Packaging only. The fork includes the changes from patches 0001-0003. They are retained for historical builds and no longer applied. |
| `nanoclaw` | `0001-vims-gateway-provider.patch` | A `vims` credential-gateway provider (`NANOCLAW_GATEWAY_PROVIDER=vims`): agent containers reach models only through the VIMS daemon's Anthropic route with the instance's VIMS token, and VIMS picks the model (local vLLM or a Key Manager key). Inert unless selected |
| `nanoclaw` | `0002-cli-turn-ack.patch` | The CLI channel acknowledges each chat line with its inbound id (`{"accepted": …}`) and marks edits with `operation`/`messageId`, so a programmatic client (VIMS) can tell an edit of an earlier message from a reply to the one it sent. Extra lines/fields only; terminal clients ignore them |

For MiroFish, update `MIROFISH_REV` in `scripts/update-runtimes.sh` only
after testing the fork. The SHA used for caching and release tags must
match the detached build checkout. Never fall back to upstream HEAD.
To verify the five versioned assets before replacing `latest`, run:

```sh
gh workflow run build-runtimes.yml --ref main -f only=mirofish -F stage_only=true
```

Release tags still name the source commit; a patched shell's binary is
that commit plus its patches.

## Licensing

Binaries are redistributed under each upstream project's original license.
This repo's workflow + scripts are MIT (see `LICENSE`). Verify the license
of the specific shell you redistribute.

## Trust model

These binaries are reproducible from the commit SHA referenced in the
release tag. Build provenance is recorded in each release's notes (CI run
URL + timestamp). 
