#!/usr/bin/env bash
# =============================================================================
# VIMS Agent Shell Runtime Updater
# -----------------------------------------------------------------------------
# Clones / pulls source for every supported agent shell, builds it, and copies
# the resulting binary into cmd/server/runtimes/binaries/{name} which is the
# canonical embedded-binary location (go:embed in embedded_runtimes.go).
#
# Supported shells (8):
#   openclaw  — Node / pnpm       github.com/openclaw/openclaw
#   zeroclaw  — Rust / cargo      github.com/zeroclaw-labs/zeroclaw
#   nanoclaw  — Node / npm        github.com/qwibitai/nanoclaw
#   nemoclaw  — Node / npm        github.com/nvidia/nemoclaw
#   mirofish  — Python / pyinst.  github.com/HelloVIMS/MiroFish
#   picoclaw  — Go                github.com/sipeed/picoclaw
#   hermes    — Python CLI        github.com/NousResearch/hermes-agent
#   openfang  — Rust / cargo      github.com/RightNow-AI/openfang
#
# Usage:
#   scripts/update-runtimes.sh                      # update all 8
#   scripts/update-runtimes.sh --only openclaw,hermes
#   scripts/update-runtimes.sh --skip openfang
#   scripts/update-runtimes.sh --fresh              # rm -rf sources + reclone
#   scripts/update-runtimes.sh --no-build           # clone/pull only
#   scripts/update-runtimes.sh --list               # list shells and exit
#   scripts/update-runtimes.sh --dry-run            # print plan, don't execute
#
# Cross-platform targeting:
#   scripts/update-runtimes.sh --target linux-amd64         # build for one target
#   scripts/update-runtimes.sh --target darwin-arm64,darwin-amd64
#
#   Supported targets: darwin-arm64 darwin-amd64 linux-amd64 linux-arm64
#                      windows-amd64
#   Default: the build host's GOOS-GOARCH (auto-detected).
#
#   Cross-compile feasibility varies by shell:
#     - picoclaw (Go)        : cross-compiles anywhere
#     - openclaw/nemoclaw/nanoclaw (JS via bun --compile): cross-compiles
#     - zeroclaw/openfang (Rust): needs `rustup target add` + C toolchain
#     - mirofish (PyInstaller): CANNOT cross-compile; must run on target OS
#     - hermes (launcher)    : bash script on unix, .bat needed on windows
#   Script will WARN and skip shells that cannot be cross-compiled for --target;
#   use --strict to fail instead.
#
# Environment:
#   VIMS_ROOT            override repo root (default: auto-detect)
#   RUNTIME_LOG          log file (default: /tmp/vims-runtime-update.log)
#   KEEP_BAK             if set, keep *.bak-TIMESTAMP backups on --fresh
# =============================================================================
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

# Prevent git from blocking on interactive credential / host-key prompts.
export GIT_TERMINAL_PROMPT=0
export GIT_ASKPASS=/bin/true
export GIT_SSH_COMMAND='ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new'

# Ensure toolchain bin dirs are on PATH (cross-compile linkers, rustup/cargo,
# bun). Defensive: when invoked from non-interactive contexts (CI, other
# scripts) the shell may have a minimal PATH that omits these locations.
for p in /usr/bin /bin /usr/sbin /sbin /opt/homebrew/bin /usr/local/bin \
         "$HOME/.cargo/bin" "$HOME/.bun/bin" "$HOME/.local/bin"; do
  [[ -d "$p" && ":$PATH:" != *":$p:"* ]] && PATH="$p:$PATH"
done
export PATH

# Detect Python command. On Linux/macOS `python3` is standard; on Windows
# Git Bash, actions/setup-python installs `python.exe` but not `python3`.
# Resolve once at startup — fail loudly if neither is found.
if command -v python3 &>/dev/null; then
  PYTHON=python3
elif command -v python &>/dev/null; then
  PYTHON=python
else
  echo "[fatal] no python3 or python found on PATH" >&2
  exit 1
fi

# Python on Windows defaults to the ANSI code page (cp1252) for text I/O, not
# UTF-8, so reading an upstream source file that contains any byte outside that
# map dies with UnicodeDecodeError. That is what silently broke nanoclaw on
# windows-amd64: the better-sqlite3 → bun:sqlite patch aborted, the unpatched
# import survived, and both the bun and esbuild bundlers then failed to resolve
# it. Forcing UTF-8 mode fixes the whole class rather than one open() call.
export PYTHONUTF8=1

# npm runs lifecycle scripts through cmd.exe on Windows. Upstream shells write
# their scripts for POSIX sh — `find ... | grep -q .`, `command -v tsc`,
# `if ...; then ...; fi` — all of which cmd.exe rejects. nemoclaw's build:cli is
# one of these, and when it failed the fallback chain masked it as a missing
# script and produced no dist/, leaving nothing to bundle. Every Windows runner
# here is Git Bash, so pointing npm at bash makes upstream scripts behave the
# way their authors intended.
if [[ "${OS:-}" == "Windows_NT" || "$(uname -s 2>/dev/null)" == MINGW* || "$(uname -s 2>/dev/null)" == MSYS* ]]; then
  export npm_config_script_shell="${npm_config_script_shell:-bash}"
fi

# -------- colors --------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[0;31m'; C_GRN=$'\033[0;32m'; C_YEL=$'\033[0;33m'
  C_BLU=$'\033[0;34m'; C_CYA=$'\033[0;36m'; C_BLD=$'\033[1m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_CYA=""; C_BLD=""; C_RST=""
fi

log()   { echo "${C_CYA}[$(date +%H:%M:%S)]${C_RST} $*" | tee -a "$RUNTIME_LOG"; }
info()  { echo "${C_BLU}[info]${C_RST} $*" | tee -a "$RUNTIME_LOG"; }
ok()    { echo "${C_GRN}[ ok ]${C_RST} $*" | tee -a "$RUNTIME_LOG"; }
warn()  { echo "${C_YEL}[warn]${C_RST} $*" | tee -a "$RUNTIME_LOG" >&2; }
err()   { echo "${C_RED}[FAIL]${C_RST} $*" | tee -a "$RUNTIME_LOG" >&2; }
banner(){ echo ""; echo "${C_BLD}${C_CYA}══ $* ══${C_RST}" | tee -a "$RUNTIME_LOG"; }

# -------- paths ---------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VIMS_ROOT="${VIMS_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
SRC_DIR="$VIMS_ROOT/runtimes"
# BIN_DIR_ROOT is the directory under which per-target subdirs live.
# BIN_DIR (per-target) is set once --target is resolved.
BIN_DIR_ROOT="$VIMS_ROOT/cmd/server/runtimes/binaries"
# Legacy mirror (kept in sync for tools that still read from here, host-only):
LEGACY_BIN_DIR="$VIMS_ROOT/runtimes/binaries"
RUNTIME_LOG="${RUNTIME_LOG:-/tmp/vims-runtime-update.log}"

mkdir -p "$SRC_DIR" "$BIN_DIR_ROOT" "$LEGACY_BIN_DIR"
: > "$RUNTIME_LOG"

# -------- shell registry -----------------------------------------------------
# name | repo_url | branch | build_fn | output_path_relative_to_src
MIROFISH_REV=42b2bb611397d096ce6e58fd067a743aa6166520
REGISTRY=(
  "openclaw|https://github.com/openclaw/openclaw.git|master|build_openclaw|dist/index.js"
  "zeroclaw|https://github.com/zeroclaw-labs/zeroclaw.git|master|build_zeroclaw|target/release/zeroclaw"
  "nanoclaw|https://github.com/qwibitai/nanoclaw.git|main|build_nanoclaw|dist/index.js"
  "nemoclaw|https://github.com/nvidia/nemoclaw.git|main|build_nemoclaw|bin/nemoclaw.js"
  "mirofish|https://github.com/HelloVIMS/MiroFish.git|$MIROFISH_REV|build_mirofish|mirofish"
  "picoclaw|https://github.com/sipeed/picoclaw.git|main|build_picoclaw|picoclaw"
  "hermes|https://github.com/NousResearch/hermes-agent.git|main|build_hermes|hermes"
  "openfang|https://github.com/RightNow-AI/openfang.git|main|build_openfang|target/release/openfang"
)

ALL_NAMES=()
for entry in "${REGISTRY[@]}"; do ALL_NAMES+=("${entry%%|*}"); done

# -------- CLI flags -----------------------------------------------------------
FRESH=0
NO_BUILD=0
DRY_RUN=0
STRICT=0
ONLY=""
SKIP=""
TARGET=""

# Detect host target in GOOS-GOARCH form.
host_target() {
  local goos goarch
  case "$(uname -s)" in
    Darwin)  goos=darwin ;;
    Linux)   goos=linux ;;
    MINGW*|MSYS*|CYGWIN*) goos=windows ;;
    *)       goos="$(uname -s | tr '[:upper:]' '[:lower:]')" ;;
  esac
  case "$(uname -m)" in
    arm64|aarch64) goarch=arm64 ;;
    x86_64|amd64)  goarch=amd64 ;;
    *)             goarch="$(uname -m)" ;;
  esac
  echo "${goos}-${goarch}"
}

SUPPORTED_TARGETS=(darwin-arm64 darwin-amd64 linux-amd64 linux-arm64 windows-amd64)
is_supported_target() {
  local t="$1"
  for s in "${SUPPORTED_TARGETS[@]}"; do [[ "$s" == "$t" ]] && return 0; done
  return 1
}

usage() { sed -n '2,32p' "$0"; exit 0; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fresh)      FRESH=1 ;;
    --no-build)   NO_BUILD=1 ;;
    --dry-run)    DRY_RUN=1 ;;
    --only)       ONLY="${2:-}"; shift ;;
    --only=*)     ONLY="${1#*=}" ;;
    --skip)       SKIP="${2:-}"; shift ;;
    --skip=*)     SKIP="${1#*=}" ;;
    --target)     TARGET="${2:-}"; shift ;;
    --target=*)   TARGET="${1#*=}" ;;
    --strict)     STRICT=1 ;;
    --list)       printf '%s\n' "${ALL_NAMES[@]}"; exit 0 ;;
    --print-shas)
      # Resolve each shell's upstream HEAD SHA via `git ls-remote` (no clone).
      # Output format: `<name>=<sha>` per line. Used by CI to build per-shell
      # cache keys so unchanged shells skip their (potentially 30+ minute)
      # rebuild on subsequent tag releases.
      for entry in "${REGISTRY[@]}"; do
        IFS='|' read -r _name _url _branch _fn _out <<< "$entry"
        if [[ "$_name" == mirofish ]]; then
          printf 'mirofish=%s\n' "$MIROFISH_REV"
          continue
        fi
        # Try the configured branch; fall back to HEAD if the remote uses a
        # different default (e.g. master vs main). `awk` extracts the SHA
        # column; tail -1 picks the last match (HEAD wins over branch tip
        # only when both are listed).
        _sha="$(git ls-remote "$_url" "$_branch" 2>/dev/null | awk '{print $1}' | head -1)"
        if [[ -z "$_sha" ]]; then
          _sha="$(git ls-remote "$_url" HEAD 2>/dev/null | awk '{print $1}' | head -1)"
        fi
        if [[ -z "$_sha" ]]; then
          # Fail closed: emit a stable sentinel so the cache key changes every
          # run (forces rebuild) rather than silently caching with empty SHA.
          _sha="unresolved-$(date +%s)"
          echo "warn: could not resolve $_name@$_branch ($_url); cache will miss" >&2
        fi
        printf '%s=%s\n' "$_name" "$_sha"
      done
      exit 0
      ;;
    -h|--help)    usage ;;
    *)            err "unknown flag: $1"; usage ;;
  esac
  shift
done

# -------- tool detection ------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

require_tool() {
  local tool="$1" hint="${2:-}"
  if ! have "$tool"; then
    err "missing required tool: $tool ${hint:+— $hint}"
    return 1
  fi
}

# -------- helpers -------------------------------------------------------------
should_run() {
  local name="$1"
  if [[ -n "$ONLY" ]]; then
    [[ ",${ONLY}," == *",${name},"* ]] || return 1
  fi
  if [[ -n "$SKIP" ]]; then
    [[ ",${SKIP}," == *",${name},"* ]] && return 1
  fi
  return 0
}

sync_source() {
  local name="$1" url="$2" branch="$3"
  local dir="$SRC_DIR/$name"

  # Never reuse a checkout of the old upstream or substitute a moving branch.
  if [[ "$name" == mirofish ]]; then
    MIROFISH_SRC="$SRC_DIR/mirofish-$MIROFISH_REV"
    if [[ "$FRESH" -eq 1 && -e "$MIROFISH_SRC" ]]; then
      mv "$MIROFISH_SRC" "$MIROFISH_SRC.bak-$(date +%s)-$$" || return 1
    fi
    if [[ -d "$MIROFISH_SRC/.git" ]]; then
      [[ "$(git -C "$MIROFISH_SRC" rev-parse HEAD)" == "$MIROFISH_REV" ]] &&
        git -C "$MIROFISH_SRC" diff --quiet HEAD -- &&
        [[ -z "$(git -C "$MIROFISH_SRC" ls-files --others --exclude-standard -- backend/app backend/scripts locales)" ]]
      return $?
    fi
    mkdir "$MIROFISH_SRC" || return 1
    git -C "$MIROFISH_SRC" init -q &&
      git -C "$MIROFISH_SRC" fetch --depth=1 "$url" "$MIROFISH_REV" &&
      git -C "$MIROFISH_SRC" checkout -q --detach FETCH_HEAD &&
      [[ "$(git -C "$MIROFISH_SRC" rev-parse HEAD)" == "$MIROFISH_REV" ]]
    return $?
  fi

  if [[ "$FRESH" -eq 1 && -d "$dir" ]]; then
    local ts="$(date +%Y%m%d-%H%M%S)"
    if [[ -n "${KEEP_BAK:-}" ]]; then
      mv "$dir" "$dir.bak-$ts"
      info "backed up $dir → $dir.bak-$ts"
    else
      rm -rf "$dir"
      info "removed existing $dir (set KEEP_BAK=1 to preserve)"
    fi
  fi

  if [[ ! -d "$dir/.git" ]]; then
    if [[ -d "$dir" ]]; then
      # has files but no .git — move aside and clone fresh
      local ts="$(date +%Y%m%d-%H%M%S)"
      mv "$dir" "$dir.nogit-$ts"
      info "no .git in $dir — moved to $dir.nogit-$ts"
    fi
    info "cloning $url → $dir"
    if ! git clone --depth=50 --branch "$branch" "$url" "$dir" 2>&1 | tee -a "$RUNTIME_LOG"; then
      warn "clone with branch=$branch failed, retrying default branch"
      rm -rf "$dir"
      git clone --depth=50 "$url" "$dir" 2>&1 | tee -a "$RUNTIME_LOG"
    fi
  else
    info "updating $dir"
    # Clear stale lock files from previously-killed git operations
    rm -f "$dir/.git/index.lock" "$dir/.git"/index.stash.*.lock \
          "$dir/.git/refs/heads/*.lock" 2>/dev/null || true
    (
      cd "$dir"
      # Only stash if there are tracked+modified files (ignore untracked junk)
      if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
        warn "$name has modified tracked files — stashing"
        git stash push -m "vims-update-stash-$(date +%s)" >/dev/null || \
          warn "$name: stash failed, continuing anyway"
      fi
      # timeout prevents indefinite hangs on auth / network issues
      local git_timeout="${GIT_FETCH_TIMEOUT:-120}"
      if have timeout; then
        TIMEOUT="timeout ${git_timeout}"
      elif have gtimeout; then
        TIMEOUT="gtimeout ${git_timeout}"
      else
        TIMEOUT=""
      fi
      $TIMEOUT git fetch --depth=50 origin "$branch" 2>&1 | tee -a "$RUNTIME_LOG" || \
        warn "$name: git fetch timed out or failed"
      git checkout "$branch" 2>/dev/null || true
      $TIMEOUT git pull --ff-only origin "$branch" 2>&1 | tee -a "$RUNTIME_LOG" || \
        warn "$name: fast-forward pull failed (possible diverged history)"
    )
  fi
}

# run a command, mirror its stdout/stderr into the log, and preserve the exit
# status of the command (not the tee, which always returns 0).
run_logged() {
  # usage: run_logged <cmd> [args...]
  local status
  set -o pipefail
  { "$@" 2>&1; echo "__RC__=$?"; } | tee -a "$RUNTIME_LOG" | grep -v '^__RC__=' || true
  status="$(grep '^__RC__=' "$RUNTIME_LOG" | tail -1 | sed 's/__RC__=//')"
  [[ -n "$status" ]] && return "$status" || return 0
}

# Bundle a Node/TS entrypoint into a single self-contained binary.
# Prefers `bun build --compile` (native executable w/ embedded runtime).
# Falls back to esbuild CJS bundle + shebang if bun is unavailable.
# Args: $1=repo_dir $2=entry_file $3=output_path
bundle_node_entry() {
  local dir="$1" entry="$2" out="$3"

  if have bun; then
    local bun_target_flag=""
    # Only pass --target when cross-compiling; native bun compile picks host automatically.
    if [[ -n "${CURRENT_TARGET:-}" && "$CURRENT_TARGET" != "$HOST_TARGET" ]]; then
      local bt; bt="$(bun_target_for "$CURRENT_TARGET")" || bt=""
      [[ -n "$bt" ]] && bun_target_flag="--target=$bt"
    fi
    info "compiling $entry → $out (bun --compile ${bun_target_flag:-native})"
    (
      cd "$dir"
      # shellcheck disable=SC2086
      bun build --compile --minify --sourcemap=none $bun_target_flag \
        --outfile "$out" "$entry" 2>&1 | tee -a "$RUNTIME_LOG"
    )
    local rc="${PIPESTATUS[0]}"
    # bun --compile appends .exe to --outfile on Windows. Check both paths
    # and normalize so callers can use $out regardless of platform.
    if [[ "$rc" -eq 0 && ! -f "$out" && -f "${out}.exe" ]]; then
      cp -f "${out}.exe" "$out"
    fi
    if [[ "$rc" -eq 0 && -f "$out" ]]; then
      chmod +x "$out"
      return 0
    fi
    warn "bun compile failed (rc=$rc), falling back to esbuild bundle"
  fi

  info "bundling $entry → $out (esbuild CJS)"
  (
    cd "$dir"
    npx -y esbuild "$entry" \
      --bundle \
      --platform=node \
      --target=node22 \
      --format=cjs \
      --legal-comments=none \
      --outfile="$out" 2>&1 | tee -a "$RUNTIME_LOG"
  ) || return 1
  # Strip any existing shebangs, then prepend exactly one.
  local tmp="$out.tmp.$$"
  awk 'NR==1 && /^#!/ { next } { print }' "$out" > "$tmp"
  printf '#!/usr/bin/env node\n' > "$out"
  cat "$tmp" >> "$out"
  rm -f "$tmp"
  chmod +x "$out"
}

install_binary() {
  local name="$1" src_path="$2"
  if [[ ! -f "$src_path" ]]; then
    err "$name: expected build output not found at $src_path"
    return 1
  fi
  local dest_name="$name"
  # Windows convention: .exe suffix.
  if [[ "$CURRENT_TARGET" == windows-* ]]; then
    case "$name" in
      *.exe) ;;             # already has it
      *)     dest_name="${name}.exe" ;;
    esac
  fi
  mkdir -p "$BIN_DIR"
  cp -f "$src_path" "$BIN_DIR/$dest_name"
  chmod +x "$BIN_DIR/$dest_name"
  # Mirror to legacy location ONLY when building for the host — other targets
  # would clobber host binaries the launcher expects.
  if [[ "$CURRENT_TARGET" == "$HOST_TARGET" ]]; then
    cp -f "$src_path" "$LEGACY_BIN_DIR/$name"
    chmod +x "$LEGACY_BIN_DIR/$name"
  fi
  local size; size="$(du -h "$BIN_DIR/$dest_name" | awk '{print $1}')"
  ok "$name → $BIN_DIR/$dest_name ($size)"
}

# -------- cross-compile capability matrix ------------------------------------
# Returns 0 if $shell can be built on $HOST_TARGET for $target_goos-$target_goarch.
# Returns 1 (with warn) if not supported for cross-compile.
can_build_for_target() {
  local shell="$1" target="$2"
  # NanoClaw runs on Linux and macOS only (Unix sockets, bash container scripts).
  if [[ "$shell" == nanoclaw && "$target" == windows-* ]]; then
    warn "nanoclaw: not a Windows runtime"
    return 1
  fi
  # Native builds are always fine.
  if [[ "$target" == "$HOST_TARGET" ]]; then return 0; fi
  case "$shell" in
    picoclaw)
      # Go cross-compiles to any target trivially.
      return 0 ;;
    nanoclaw)
      # A built source tree whose node_modules holds per-platform optional
      # deps — native builds only (handled above).
      warn "nanoclaw: the runtime tree is built natively only, not for $target"
      return 1 ;;
    openclaw|nemoclaw)
      # bun --compile supports cross-targets (bun-<os>-<arch>[-musl]).
      have bun || { warn "$shell: bun required for cross-compile to $target"; return 1; }
      return 0 ;;
    hermes)
      # Launcher script is bash-only; windows needs separate .bat.
      [[ "$target" == windows-* ]] && return 1
      return 0 ;;
    zeroclaw|openfang)
      # Rust cross-compile requires `rustup target add <triple>` and a C
      # cross-linker. Check both.
      local triple; triple="$(rust_triple_for "$target")" || return 1
      local rustup_bin
      rustup_bin="$(command -v rustup || echo "$HOME/.cargo/bin/rustup")"
      if [[ ! -x "$rustup_bin" ]]; then
        warn "$shell: rustup not found (install: https://rustup.rs)"
        return 1
      fi
      if ! "$rustup_bin" target list --installed 2>/dev/null | grep -qx "$triple"; then
        warn "$shell: rust target '$triple' not installed (run: rustup target add $triple)"
        return 1
      fi
      # Check for C cross-linker per target (Apple targets don't need one).
      case "$target" in
        darwin-*) ;;  # Apple host → clang handles Apple cross targets.
        linux-amd64)
          have x86_64-linux-gnu-gcc || [[ -x /opt/homebrew/bin/x86_64-linux-gnu-gcc ]] || {
            warn "$shell: missing x86_64-linux-gnu-gcc (brew install messense/macos-cross-toolchains/x86_64-unknown-linux-gnu)"; return 1; } ;;
        linux-arm64)
          have aarch64-linux-gnu-gcc || [[ -x /opt/homebrew/bin/aarch64-linux-gnu-gcc ]] || {
            warn "$shell: missing aarch64-linux-gnu-gcc (brew install messense/macos-cross-toolchains/aarch64-unknown-linux-gnu)"; return 1; } ;;
        windows-amd64)
          have x86_64-w64-mingw32-gcc || [[ -x /opt/homebrew/bin/x86_64-w64-mingw32-gcc ]] || {
            warn "$shell: missing x86_64-w64-mingw32-gcc (brew install mingw-w64)"; return 1; } ;;
      esac
      return 0 ;;
    mirofish)
      # PyInstaller normally cannot cross-compile (it bundles the host's live
      # Python interpreter + native libs). HOWEVER, on Apple Silicon hosts we
      # can use Rosetta 2 to run an x86_64 Python under emulation, and
      # PyInstaller running under x86_64 Python produces a real darwin-amd64
      # binary. CI is responsible for installing Rosetta + x86_64 Python and
      # exporting X86_PYTHON to the path of that interpreter.
      if [[ "$HOST_TARGET" == "darwin-arm64" && "$target" == "darwin-amd64" ]]; then
        if [[ -n "${X86_PYTHON:-}" && -x "${X86_PYTHON}" ]]; then
          return 0
        fi
        warn "mirofish: darwin-arm64 → darwin-amd64 cross requires X86_PYTHON env var pointing to an x86_64 Python (CI: actions/setup-python with architecture: x64, run under Rosetta 2)"
      fi
      return 1 ;;
    *)
      warn "$shell: unknown cross-compile capability"
      return 1 ;;
  esac
}

# Map GOOS-GOARCH → Rust target triple.
rust_triple_for() {
  case "$1" in
    darwin-arm64)  echo "aarch64-apple-darwin" ;;
    darwin-amd64)  echo "x86_64-apple-darwin" ;;
    linux-amd64)   echo "x86_64-unknown-linux-gnu" ;;
    linux-arm64)   echo "aarch64-unknown-linux-gnu" ;;
    windows-amd64) echo "x86_64-pc-windows-gnu" ;;
    *) return 1 ;;
  esac
}

# Map GOOS-GOARCH → bun --target flag value.
bun_target_for() {
  case "$1" in
    darwin-arm64)  echo "bun-darwin-arm64" ;;
    darwin-amd64)  echo "bun-darwin-x64" ;;
    linux-amd64)   echo "bun-linux-x64" ;;
    linux-arm64)   echo "bun-linux-arm64" ;;
    windows-amd64) echo "bun-windows-x64" ;;
    *) return 1 ;;
  esac
}

# Map GOOS-GOARCH → Go GOOS and GOARCH env vars.
go_env_for() {
  local t="$1"
  local goos="${t%-*}" goarch="${t#*-}"
  echo "GOOS=$goos GOARCH=$goarch"
}

# -------- per-shell builders --------------------------------------------------
build_openclaw() {
  local dir="$SRC_DIR/openclaw" out="$1"
  require_tool pnpm "install: npm i -g pnpm" || return 1

  # Phase 1: install. Failure here is fatal (no chance of useful output).
  ( cd "$dir" && pnpm install --frozen-lockfile=false 2>&1 ) | tee -a "$RUNTIME_LOG"
  [[ "${PIPESTATUS[0]}" -ne 0 ]] && { err "openclaw: pnpm install failed"; return 1; }

  # Phase 2: build. Tolerate non-zero exit IFF the runtime entry file exists,
  # because openclaw's `pnpm build` runs many sub-tasks (canvas:a2ui:bundle,
  # tsdown, runtime-postbuild, build-stamp, build:plugin-sdk:dts) and only the
  # first three are needed to produce dist/entry.js (the actual runtime). The
  # plugin-sdk dts emit is only used by external plugin authors and frequently
  # breaks on upstream `main` from API drift — we don't ship .d.ts so we don't
  # care. See FAIL: TS2554 on src/plugins/command-specs.ts (apr 2026).
  ( cd "$dir" && pnpm build 2>&1 ) | tee -a "$RUNTIME_LOG"
  local build_status="${PIPESTATUS[0]}"

  # dist/entry.js uses static imports of chunk-siblings — bun --compile can
  # follow these and inline into a single binary. openclaw.mjs is a thin
  # loader that uses runtime dynamic import() which bun cannot bundle.
  local entry=""
  for c in "$dir/dist/entry.js" "$dir/dist/index.js" "$dir/openclaw.mjs" "$dir/src/index.ts"; do
    [[ -f "$c" ]] && { entry="$c"; break; }
  done
  if [[ -z "$entry" ]]; then
    err "openclaw: pnpm build exited $build_status and produced no usable entry"
    return 1
  fi
  if [[ "$build_status" -ne 0 ]]; then
    warn "openclaw: pnpm build exited $build_status but $entry exists; continuing"
  fi
  bundle_node_entry "$dir" "$entry" "$dir/openclaw.bundle.mjs" || return 1
  install_binary openclaw "$dir/openclaw.bundle.mjs"
}

build_zeroclaw() {
  local dir="$SRC_DIR/zeroclaw" out="$1"
  require_tool cargo "install: https://rustup.rs" || return 1
  local target_args="" triple=""
  if [[ "$CURRENT_TARGET" != "$HOST_TARGET" ]]; then
    triple="$(rust_triple_for "$CURRENT_TARGET")" || { err "zeroclaw: unsupported target $CURRENT_TARGET"; return 1; }
    target_args="--target $triple"
  fi
  ( cd "$dir" && cargo build --release --bin zeroclaw $target_args 2>&1 ) | tee -a "$RUNTIME_LOG"
  [[ "${PIPESTATUS[0]}" -ne 0 ]] && { err "zeroclaw: cargo build failed"; return 1; }
  # Output path differs for cross targets: target/<triple>/release/zeroclaw
  local src="$dir/$out"
  if [[ -n "$triple" ]]; then
    src="$dir/target/$triple/release/zeroclaw"
    [[ "$CURRENT_TARGET" == windows-* ]] && src="$src.exe"
  fi
  install_binary zeroclaw "$src"
}

build_nanoclaw() {
  local dir="$SRC_DIR/nanoclaw" out="$1"
  require_tool pnpm "install: npm install -g pnpm" || return 1
  require_tool node "install: https://nodejs.org" || return 1

  # NanoClaw v2 is a checkout-rooted app, not a single binary: at startup it
  # reads package.json, templates/, container/agent-runner and
  # container/skills from its working directory, keeps its state there, and
  # builds its agent image from container/. A bundled onefile exits at once
  # ("ENOENT … package.json"). So the published nanoclaw-<target> asset is a
  # gzip'd tar of the built tree — dist/ plus production node_modules — that
  # VIMS unpacks and stages one root per instance from.
  #
  # node_modules carries per-platform optional dependencies, so the tree is
  # built natively only (can_build_for_target). Windows is not a NanoClaw
  # platform (Unix sockets, bash container scripts).

  # VIMS patches (patches/nanoclaw): VIMS as the credential gateway, and
  # reply correlation on the CLI channel VIMS drives turns over.
  apply_runtime_patches nanoclaw "$dir" || return 1

  # NanoClaw is a pnpm project (packageManager, pnpm-lock.yaml, and the
  # minimumReleaseAge supply-chain gate in pnpm-workspace.yaml); npm
  # resolving its secondary package-lock died on linux-arm64 with
  # "Cannot read properties of null (reading 'edgesOut')".
  ( cd "$dir" && pnpm install --frozen-lockfile 2>&1 && pnpm run build 2>&1 ) | tee -a "$RUNTIME_LOG"
  [[ "${PIPESTATUS[0]}" -ne 0 ]] && { err "nanoclaw: pnpm install/build failed"; return 1; }
  [[ -f "$dir/dist/index.js" && -f "$dir/dist/gateway-providers/vims.js" ]] \
    || { err "nanoclaw: build output incomplete (dist/index.js, dist/gateway-providers/vims.js)"; return 1; }

  # Written beside the checkout: tar fails ("file changed as we read it")
  # when its output grows inside the tree it is reading. Leftovers of the
  # retired onefile build are not part of the tree.
  rm -f "$dir/nanoclaw.bundle.mjs" "$dir/index.js.map"
  local tarball="$dir.tree.tar.gz"
  tar -C "$dir" --exclude=./.git --exclude=./data --exclude=./groups --exclude=./store \
      --exclude=./logs --exclude=./.env -czf "$tarball" . \
    || { err "nanoclaw: packaging the runtime tree failed"; return 1; }
  install_binary nanoclaw "$tarball"
}

build_nemoclaw() {
  local dir="$SRC_DIR/nemoclaw" out="$1"
  require_tool npm || return 1

  # Before tsc + bun compile, bake the package.json version into
  # src/lib/version.ts. Upstream getVersion() tries `git describe`, then
  # reads .version or package.json at runtime from `join(__dirname,'..','..')`
  # — inside a bun --compile bundle __dirname is `/$bunfs/root` which has
  # no package.json, so the fallback throws ENOENT and the CLI dies at
  # startup. Stamp the version statically so getVersion() never touches fs.
  if [[ -f "$dir/package.json" && -f "$dir/src/lib/version.ts" ]]; then
    local ver
    ver="$("$PYTHON" -c "import json,sys; print(json.load(open('$dir/package.json')).get('version','0.0.0'))" 2>/dev/null || echo 0.0.0)"
    info "nemoclaw: stamping version.ts with package.json version=$ver"
    "$PYTHON" - "$dir/src/lib/version.ts" "$ver" <<'PY'
import sys, re
path, ver = sys.argv[1], sys.argv[2]
src = open(path).read()
# Replace the entire getVersion() body with a constant return. Regex matches
# `export function getVersion(opts: VersionOptions = {}): string { ... }`
pat = re.compile(
    r'export function getVersion\(opts:\s*VersionOptions\s*=\s*\{\}\):\s*string\s*\{[\s\S]*?\n\}',
    re.MULTILINE,
)
new = f'export function getVersion(_opts: VersionOptions = {{}}): string {{\n  return {ver!r};\n}}'
if not pat.search(src):
    # Not fatal — upstream may have refactored; tsc will fail noisily if so.
    sys.stderr.write('nemoclaw: getVersion() pattern not found; skipping stamp\n')
    sys.exit(0)
open(path, 'w').write(pat.sub(new, src))
PY
  fi

  # --ignore-scripts: nemoclaw's package.json `prepare` script uses bash
  # syntax (`command -v tsc`, `[ -x ... ]`) which crashes under cmd.exe on
  # Windows with `-v was unexpected at this time`. We skip lifecycle scripts
  # at install time and explicitly run build:cli ourselves below (which is
  # just `tsc -p ...` and works cross-platform).
  ( cd "$dir" && npm install --no-audit --no-fund --ignore-scripts 2>&1 && (npm run build:cli 2>&1 || npm run build 2>&1 || true) ) \
    | tee -a "$RUNTIME_LOG"
  [[ "${PIPESTATUS[0]}" -ne 0 ]] && { err "nemoclaw: npm install failed"; return 1; }
  local entry=""
  for c in "$dir/bin/nemoclaw.js" "$dir/dist/index.js" "$dir/src/index.ts"; do
    [[ -f "$c" ]] && { entry="$c"; break; }
  done
  [[ -z "$entry" ]] && { err "nemoclaw: no entry found"; return 1; }
  bundle_node_entry "$dir" "$entry" "$dir/nemoclaw.bundle.mjs" || return 1
  install_binary nemoclaw "$dir/nemoclaw.bundle.mjs"
}

# apply_runtime_patches <shell> <source-dir>
# Applies patches/<shell>/*.patch (lexical order) to a fresh upstream
# checkout. A patch that no longer applies but reverses cleanly is already
# in upstream (merged) and is skipped; one that does neither means upstream
# changed under it, and the build fails rather than ship an unpatched or
# half-patched runtime. The checkout is stashed before the next update, so
# patches are re-applied on every build.
apply_runtime_patches() {
  local name="$1" dir="$2"
  local patch_dir="$SCRIPT_DIR/../patches/$name"
  [[ -d "$patch_dir" ]] || return 0
  local p created
  for p in "$patch_dir"/*.patch; do
    [[ -e "$p" ]] || continue
    # sync_source stashes tracked edits only, so files a patch creates
    # survive from the previous build as untracked leftovers and block both
    # the forward and the reverse check. Untracked copies of those paths are
    # ours; drop them so the patch applies to the fresh checkout.
    while read -r created; do
      if [[ -e "$dir/$created" ]] && ! git -C "$dir" ls-files --error-unmatch -- "$created" >/dev/null 2>&1; then
        rm -f "$dir/$created"
      fi
    done < <(git -C "$dir" apply --summary "$p" | awk '$1 == "create" {print $4}')
    if git -C "$dir" apply --check "$p" 2>/dev/null; then
      git -C "$dir" apply "$p" || { err "$name: applying $(basename "$p") failed"; return 1; }
      info "$name: applied $(basename "$p")"
    elif git -C "$dir" apply --reverse --check "$p" 2>/dev/null; then
      info "$name: $(basename "$p") already upstream — skipped"
    else
      err "$name: $(basename "$p") no longer applies to upstream — review the patch"
      return 1
    fi
  done
}

build_mirofish() {
  local dir="${MIROFISH_SRC:?missing pinned MiroFish checkout}" out="$1"

  # Detect whether we need to run under Rosetta 2 to produce a darwin-amd64
  # binary from a darwin-arm64 host. When set, ARCH_PREFIX wraps every Python /
  # PyInstaller invocation with `arch -x86_64`, and PY_BIN points to an
  # x86_64-native Python interpreter (CI installs this; X86_PYTHON env var).
  local arch_prefix=()
  local py_bin=""
  if [[ "$HOST_TARGET" == "darwin-arm64" && "$CURRENT_TARGET" == "darwin-amd64" ]]; then
    if [[ -z "${X86_PYTHON:-}" || ! -x "${X86_PYTHON}" ]]; then
      err "mirofish: cross-build requires X86_PYTHON pointing to x86_64 python (got: '${X86_PYTHON:-unset}')"
      return 1
    fi
    arch_prefix=(arch -x86_64)
    py_bin="$X86_PYTHON"
    info "mirofish: cross-building darwin-amd64 via Rosetta 2 using $py_bin"
  else
    require_tool uv "install: curl -LsSf https://astral.sh/uv/install.sh | sh" || return 1
  fi

  # --add-data separator is ':' on POSIX, ';' on Windows. CI only runs the
  # native path on host==target, so for windows-amd64 we're on Windows Git
  # Bash where pyinstaller still prefers ';'. Detect by CURRENT_TARGET.
  local ps=":"
  [[ "$CURRENT_TARGET" == windows-* ]] && ps=";"
  # SimulationRunner starts sys.executable with a script path. The frozen
  # executable must run that worker, not start a second copy of Flask.
  local entry="$SCRIPT_DIR/../patches/mirofish/entry.py"
  local mirofish_args=(
    --paths .
    --add-data "../locales${ps}locales"
    --add-data "scripts${ps}scripts"
    --add-data "encodings-cache${ps}encodings-cache"
    --hidden-import tiktoken_ext.openai_public
    --hidden-import camel.models --hidden-import camel.types
    --hidden-import oasis --collect-data oasis
  )

  (
    cd "$dir/backend"
    export TIKTOKEN_CACHE_DIR=encodings-cache
    local warm_encodings='import tiktoken; [tiktoken.get_encoding(n) for n in ("o200k_base","cl100k_base")]'
    local pyinst pyexec
    local arch_args=()
    if [[ ${#arch_prefix[@]} -gt 0 ]]; then
      # Rosetta cross path: use plain pip + venv with the x86_64 Python so all
      # native wheel resolutions land on x86_64 darwin variants. uv has known
      # quirks under Rosetta arch-wrapping; pip is rock-solid.
      "${arch_prefix[@]}" "$py_bin" -m venv .venv-x86 2>&1 \
        || { err "mirofish: failed to create x86_64 venv"; return 1; }
      "${arch_prefix[@]}" .venv-x86/bin/pip install --upgrade pip pyinstaller 2>&1 \
        || { err "mirofish: failed to install pip+pyinstaller in x86_64 venv"; return 1; }
      if [[ -f requirements.txt ]]; then
        "${arch_prefix[@]}" .venv-x86/bin/pip install -r requirements.txt 2>&1 \
          || { err "mirofish: pip install -r requirements.txt failed (likely Python version constraint — mirofish needs <3.12 due to camel-oasis)"; return 1; }
      elif [[ -f pyproject.toml ]]; then
        "${arch_prefix[@]}" .venv-x86/bin/pip install . 2>&1 \
          || { err "mirofish: pip install . failed"; return 1; }
      fi
      pyinst=.venv-x86/bin/pyinstaller
      pyexec=.venv-x86/bin/python
      arch_args=(--target-arch x86_64)
    else
      if [[ "$CURRENT_TARGET" == darwin-amd64 ]]; then
        # 2.2.2 is the last torch wheel for Intel Macs. Its NumPy bridge
        # needs the 1.x ABI; newer transformers require newer torch APIs.
        uv venv --python 3.11 .venv || return 1
        uv pip install --python .venv/bin/python -r pyproject.toml \
          --only-binary torch,numpy,transformers,scipy,cryptography,pymupdf \
          'torch==2.2.2' 'numpy==1.26.4' 'transformers==4.49.0' 'pymupdf==1.28.2' \
          'mcp==1.24.0' || return 1
      else
        uv sync --frozen 2>&1 || return 1
      fi
      # On linux, torch pulls in ~2-3GB of nvidia-cu12-* CUDA wheels which
      # PyInstaller's stdhooks (hook-nvidia.cublas.py, hook-nvidia.cudnn.py,
      # ...) sweep into the bundle. The resulting PKG TOC overflows the 4GB
      # 'I' struct.pack limit:
      #   struct.error: 'I' format requires 0 <= number <= 4294967295
      # The gateway handles inference. Switch CUDA torch to its matching CPU
      # build before removing GPU libraries or even `import torch` fails.
      # Install pyinstaller into the synced venv. uv 0.4+ stopped seeding
      # pip into venvs by default, so `.venv/bin/pip` no longer exists out
      # of `uv sync`. Use `uv pip install` against the active venv instead
      # (UV_PROJECT_ENVIRONMENT=.venv is the uv default for the current
      # project root). This is NOT `uv run --with pyinstaller` — that form
      # re-resolves the lockfile and reinstalls the nvidia-cu12-* wheels we
      # strip below, defeating the 4GB PKG-TOC mitigation. `uv pip install`
      # is a thin wrapper over the synced venv's site-packages.
      uv pip install --quiet pyinstaller 2>&1 \
        || { err "mirofish: uv pip install pyinstaller failed"; return 1; }
      if [[ "$CURRENT_TARGET" == linux-* ]]; then
        if [[ "$CURRENT_TARGET" == linux-amd64 ]]; then
          local torch_version
          torch_version="$(.venv/bin/python -c 'from importlib.metadata import version; print(version("torch").split("+")[0])')" || return 1
          uv pip install --no-deps --index-url https://download.pytorch.org/whl/cpu \
            "torch==${torch_version}+cpu" || return 1
        fi
        uv pip uninstall \
          nvidia-cublas-cu12 nvidia-cuda-cupti-cu12 nvidia-cuda-nvrtc-cu12 \
          nvidia-cuda-runtime-cu12 nvidia-cudnn-cu12 nvidia-cufft-cu12 \
          nvidia-curand-cu12 nvidia-cusolver-cu12 nvidia-cusparse-cu12 \
          nvidia-nccl-cu12 nvidia-nvjitlink-cu12 nvidia-nvtx-cu12 \
          nvidia-cusparselt-cu12 nvidia-cufile-cu12 \
          triton 2>&1 || true
        .venv/bin/python -c 'import torch; from mcp.server import FastMCP' || return 1
        # Sanity-check: list any remaining nvidia/triton packages so the log
        # makes the cause obvious if a future torch upgrade adds new ones.
        echo "[mirofish] residual GPU wheels after strip:"
        uv pip list 2>/dev/null | grep -Ei '^(nvidia-|triton)' || echo "  (none)"
      fi
      # PyInstaller's CLI lands in the venv as `.venv/bin/pyinstaller` even
      # when installed via `uv pip` — it's a console_scripts entry that
      # always materialises to disk. Run it directly to avoid `uv run`
      # lockfile re-resolution semantics.
      pyinst=".venv/bin/pyinstaller"
      [[ -x "$pyinst" ]] || pyinst=".venv/Scripts/pyinstaller.exe"  # windows venv layout
      [[ -x "$pyinst" ]] || { err "mirofish: pyinstaller binary missing after uv pip install"; return 1; }
      pyexec="$(dirname "$pyinst")/python"
    fi
    # Always regenerate the spec: an earlier build's spec can omit workers.
    # macOS Bash 3.2 treats empty arrays as unset under nounset.
    ${arch_prefix[@]+"${arch_prefix[@]}"} "$pyexec" -c "$warm_encodings" || return 1
    ${arch_prefix[@]+"${arch_prefix[@]}"} "$pyinst" "$entry" \
      --name mirofish --onefile --noconfirm --clean \
      ${arch_args[@]+"${arch_args[@]}"} --collect-all app "${mirofish_args[@]}" \
      --copy-metadata transformers --copy-metadata torch \
      --copy-metadata tokenizers --copy-metadata sentence-transformers 2>&1 || return 1
    # Fail the build if a worker or its dynamically loaded tokenizer is missing.
    local exe=dist/mirofish
    [[ "$CURRENT_TARGET" == windows-* ]] && exe+=.exe
    ${arch_prefix[@]+"${arch_prefix[@]}"} "$exe" --check-workers || return 1
    cp -f "$exe" "$dir/$out"
  ) | tee -a "$RUNTIME_LOG"
  [[ "${PIPESTATUS[0]}" -ne 0 ]] && { err "mirofish: build failed"; return 1; }
  install_binary mirofish "$dir/$out"
}

build_picoclaw() {
  local dir="$SRC_DIR/picoclaw" out="$1"
  require_tool go "install: https://go.dev/dl" || return 1
  # Cross-compile via GOOS/GOARCH; bypass Makefile in that case (Makefile uses
  # host arch only). Native builds go through Makefile for correct ldflags.
  local goos="${CURRENT_TARGET%-*}" goarch="${CURRENT_TARGET#*-}"
  local binname="picoclaw"; [[ "$CURRENT_TARGET" == windows-* ]] && binname="picoclaw.exe"
  (
    cd "$dir"
    if [[ "$CURRENT_TARGET" == "$HOST_TARGET" ]] && [[ -f Makefile ]] && grep -qE '^build:' Makefile; then
      make build 2>&1
      local produced
      produced="$(find build -maxdepth 3 -type f \( -name 'picoclaw' -o -name 'picoclaw-*' \) -perm -u+x 2>/dev/null | head -1)"
      [[ -n "$produced" ]] && cp -f "$produced" "$dir/$binname"
    else
      # Cross-compile: run `go generate` first (workspace copy) then build.
      go generate ./... 2>&1 || warn "picoclaw: go generate failed, build may fail"
      local target_dir="./cmd/picoclaw"
      [[ -d "$target_dir" ]] || target_dir="./..."
      CGO_ENABLED=0 GOOS="$goos" GOARCH="$goarch" go build \
        -tags goolm,stdjson \
        -ldflags "-s -w" \
        -o "$binname" "$target_dir" 2>&1
    fi
  ) | tee -a "$RUNTIME_LOG"
  [[ "${PIPESTATUS[0]}" -ne 0 ]] && { err "picoclaw: build failed"; return 1; }
  install_binary picoclaw "$dir/$binname"
}

# hermes_extras: what the API server VIMS drives needs — aiohttp for
# gateway/platforms/api_server.py, plus cron and mcp. Without aiohttp the
# binary started but logged "No adapter available for api_server" and
# served nothing. Upstream moves aiohttp between extras (homeassistant,
# later sms), so take the ones the checked-out pyproject defines.
hermes_extras() {
  python3 - "$1" <<'PY'
import sys, tomllib
opt = tomllib.load(open(sys.argv[1], "rb"))["project"].get("optional-dependencies", {})
want = [e for e in ("cron", "mcp") if e in opt]
http = next((e for e in ("sms", "homeassistant") if e in opt and any(d.startswith("aiohttp") for d in opt[e])), None)
if http is None:
    sys.exit("hermes: no optional extra provides aiohttp (API server)")
print(",".join(want + [http]))
PY
}

# hermes_pyinstaller_collect: PyInstaller args that bundle every package the
# upstream wheel ships. Hermes reaches much of its code by module name at run
# time (tools.connectors maps tool names to modules through strings, plugins
# and providers are discovered), which static analysis never sees: collecting
# only hermes_cli and gateway shipped a binary whose tool calls failed with
# "No module named 'tools.connectors.dispatch'". The package list is the one
# pyproject gives setuptools, and the root single-file modules are the ones
# upstream's setup.py derives from the tree, so both follow upstream's layout.
hermes_pyinstaller_collect() {
  python3 - "$1" <<'PY'
import os, sys, tomllib
root = sys.argv[1]
cfg = tomllib.load(open(os.path.join(root, "pyproject.toml"), "rb"))
include = cfg.get("tool", {}).get("setuptools", {}).get("packages", {}).get("find", {}).get("include", [])
pkgs = sorted({p.split(".")[0] for p in include if p and not p.startswith("tests")})
if not pkgs:
    sys.exit("hermes: pyproject lists no packages to bundle")
mods = sorted(f[:-3] for f in os.listdir(root)
              if f.endswith(".py") and f not in ("setup.py", "conftest.py") and not f.startswith("test_"))
args = []
for p in pkgs:
    args += ["--collect-all", p]
for m in mods:
    args += ["--hidden-import", m]
# Bytes, not print(): Windows Python's text-mode stdout turns \n into \r\n.
sys.stdout.buffer.write("\n".join(args).encode() + b"\n")
PY
}

build_hermes() {
  local dir="$SRC_DIR/hermes" out="$1"

  # Hermes is a Python CLI (hermes_cli.main:main entry point). We bundle it
  # into a standalone PyInstaller binary on every platform so end-users get
  # a shippable executable — no pipx or system Python required.
  #
  # Upstream installs only through uv + uv.lock (its setup.py refuses
  # wheel/sdist builds outside Nix, and its pins target CPython 3.14), so
  # every target uses `uv sync`. The darwin-amd64 cross build on an arm64
  # host runs the same flow with a uv-managed x86_64 interpreter and runs
  # PyInstaller under Rosetta 2.
  require_tool uv "install: curl -LsSf https://astral.sh/uv/install.sh | sh" || return 1
  local arch_prefix=() uv_python="" target_arch_args=()
  if [[ "$HOST_TARGET" == "darwin-arm64" && "$CURRENT_TARGET" == "darwin-amd64" ]]; then
    arch_prefix=(arch -x86_64)
    uv_python="cpython-3.14-macos-x86_64-none"
    target_arch_args=(--target-arch x86_64)
    info "hermes: cross-building darwin-amd64 via Rosetta 2 with $uv_python"
  fi

  (
    cd "$dir"
    rm -rf .vims-out
    local extras
    # Windows Python ends lines with \r\n; a trailing \r rides into every
    # argument (PyInstaller rejected "--collect-all\r").
    extras="$(hermes_extras pyproject.toml | tr -d '\r')" || { err "hermes: cannot resolve extras"; return 1; }
    info "hermes: extras $extras"
    local sync_args=()
    IFS=',' read -ra _ex <<< "$extras"
    for e in "${_ex[@]}"; do sync_args+=(--extra "$e"); done
    if [[ -n "$uv_python" ]]; then
      rm -rf .venv
      sync_args+=(--python "$uv_python")
    fi
    uv sync "${sync_args[@]}" 2>&1 || { err "hermes: uv sync failed"; return 1; }
    uv pip install --quiet --python .venv pyinstaller 2>&1 \
      || { err "hermes: uv pip install pyinstaller failed"; return 1; }
    local pyinst=".venv/bin/pyinstaller"
    [[ -x "$pyinst" ]] || pyinst=".venv/Scripts/pyinstaller.exe"
    [[ -x "$pyinst" ]] || { err "hermes: pyinstaller binary missing after uv pip install"; return 1; }
    local collect=()
    while IFS= read -r a; do a="${a//$'\r'/}"; [[ -n "$a" ]] && collect+=("$a"); done < <(hermes_pyinstaller_collect .)
    [[ ${#collect[@]} -gt 0 ]] || { err "hermes: no packages to bundle"; return 1; }
    info "hermes: bundling $(printf '%s ' "${collect[@]}" | grep -o -- '--collect-all [^ ]*' | cut -d' ' -f2 | tr '\n' ' ')"
    ${arch_prefix[@]+"${arch_prefix[@]}"} "$pyinst" \
      --name hermes \
      --onefile \
      --noconfirm \
      --clean \
      ${target_arch_args[@]+"${target_arch_args[@]}"} \
      "${collect[@]}" \
      --collect-all aiohttp \
      --copy-metadata hermes-agent \
      --hidden-import hermes_cli.main \
      --paths . \
      -c hermes_cli/main.py 2>&1 || { err "hermes: pyinstaller failed"; return 1; }
    # onefile output: dist/hermes (or dist/hermes.exe on Windows)
    local out_name="hermes"
    [[ "$CURRENT_TARGET" == windows-* ]] && out_name="hermes.exe"
    [[ -f "dist/$out_name" ]] || { err "hermes: pyinstaller produced no dist/$out_name"; return 1; }
    mkdir -p .vims-out && cp -f "dist/$out_name" .vims-out/hermes && chmod +x .vims-out/hermes 2>/dev/null
  ) | tee -a "$RUNTIME_LOG"
  [[ "${PIPESTATUS[0]}" -ne 0 ]] && { err "hermes: build failed"; return 1; }
  # Not "$dir/hermes": upstream ships its own launcher script there, and a
  # failed build used to install that 273-byte script as the binary.
  local built="$dir/.vims-out/hermes"
  [[ -s "$built" ]] || { err "hermes: no binary produced at $built"; return 1; }
  install_binary hermes "$built"
}

build_openfang() {
  local dir="$SRC_DIR/openfang" out="$1"
  require_tool cargo "install: https://rustup.rs" || return 1
  # VIMS patches (patches/openfang): trust the system certificate store as
  # well as the bundled roots, so HTTPS works behind VIMS' egress proxy.
  apply_runtime_patches openfang "$dir" || return 1
  local target_args="" triple="" release_dir="$dir/target/release"
  if [[ "$CURRENT_TARGET" != "$HOST_TARGET" ]]; then
    triple="$(rust_triple_for "$CURRENT_TARGET")" || { err "openfang: unsupported target $CURRENT_TARGET"; return 1; }
    target_args="--target $triple"
    release_dir="$dir/target/$triple/release"
  fi
  ( cd "$dir" && cargo build --release $target_args 2>&1 ) | tee -a "$RUNTIME_LOG"
  [[ "${PIPESTATUS[0]}" -ne 0 ]] && { err "openfang: cargo build failed"; return 1; }
  local bin_name="openfang"; [[ "$CURRENT_TARGET" == windows-* ]] && bin_name="openfang.exe"
  if [[ -f "$release_dir/$bin_name" ]]; then
    install_binary openfang "$release_dir/$bin_name"
  else
    local found
    found="$(find "$release_dir" -maxdepth 1 -type f -perm -u+x \
              ! -name '*.d' ! -name '*.rlib' ! -name '*.rmeta' \
              -print 2>/dev/null | head -1)"
    if [[ -n "$found" ]]; then
      warn "openfang: no ./$bin_name — using $(basename "$found")"
      install_binary openfang "$found"
    else
      err "openfang: no release binary produced in $release_dir"
      return 1
    fi
  fi
}

# -------- orchestration -------------------------------------------------------
FAILED=()
SUCCEEDED=()
SKIPPED=()
FAILED_LOGS=()

HOST_TARGET="$(host_target)"
# Resolve target list. Default = host.
if [[ -z "$TARGET" ]]; then
  TARGETS=("$HOST_TARGET")
else
  IFS=',' read -r -a TARGETS <<< "$TARGET"
fi

# Validate all provided targets.
for t in "${TARGETS[@]}"; do
  if ! is_supported_target "$t"; then
    err "unsupported --target value: $t (supported: ${SUPPORTED_TARGETS[*]})"
    exit 2
  fi
done

banner "VIMS Runtime Update"
info "VIMS_ROOT:     $VIMS_ROOT"
info "HOST_TARGET:   $HOST_TARGET"
info "TARGETS:       ${TARGETS[*]}"
info "BIN_DIR_ROOT:  $BIN_DIR_ROOT"
info "LOG:           $RUNTIME_LOG"
info "flags:         FRESH=$FRESH NO_BUILD=$NO_BUILD DRY_RUN=$DRY_RUN STRICT=$STRICT ONLY=${ONLY:-all} SKIP=${SKIP:-none}"

for CURRENT_TARGET in "${TARGETS[@]}"; do
  banner "target: $CURRENT_TARGET"
  BIN_DIR="$BIN_DIR_ROOT/$CURRENT_TARGET"
  mkdir -p "$BIN_DIR"

  for entry in "${REGISTRY[@]}"; do
    IFS='|' read -r name url branch fn out <<< "$entry"
    if ! should_run "$name"; then
      SKIPPED+=("$name@$CURRENT_TARGET")
      continue
    fi

    if ! can_build_for_target "$name" "$CURRENT_TARGET"; then
      if [[ "$STRICT" -eq 1 ]]; then
        err "$name: cannot cross-compile for $CURRENT_TARGET (strict mode → fail)"
        FAILED+=("$name@$CURRENT_TARGET")
      else
        warn "$name: skipping (cannot cross-compile for $CURRENT_TARGET)"
        SKIPPED+=("$name@$CURRENT_TARGET")
      fi
      continue
    fi

    banner "$name → $CURRENT_TARGET"
    info "repo:   $url (branch: $branch)"
    info "build:  $fn → $out"

    if [[ "$DRY_RUN" -eq 1 ]]; then
      ok "[dry-run] would sync + build $name for $CURRENT_TARGET"
      continue
    fi

    if ! sync_source "$name" "$url" "$branch"; then
      err "$name: source sync failed"
      FAILED+=("$name@$CURRENT_TARGET")
      continue
    fi

    if [[ "$NO_BUILD" -eq 1 ]]; then
      info "$name: --no-build set, skipping build"
      continue
    fi

    # Snapshot RUNTIME_LOG line count so we can extract just THIS shell's
    # output if it fails. Without this, CI logs require scrolling through
    # hundreds of lines of every prior shell's compile output to find the
    # actual error message.
    local_log_start=$(wc -l < "$RUNTIME_LOG" 2>/dev/null || echo 0)

    if "$fn" "$out"; then
      SUCCEEDED+=("$name@$CURRENT_TARGET")
    else
      err "$name: build failed (see $RUNTIME_LOG)"
      FAILED+=("$name@$CURRENT_TARGET")

      # Persist this shell's failure tail to a per-shell file so the post-loop
      # summary section can re-emit them grouped together.
      local_fail_log="/tmp/vims-fail-${name}-${CURRENT_TARGET}.log"
      sed -n "$((local_log_start + 1)),\$p" "$RUNTIME_LOG" 2>/dev/null \
        | tail -120 > "$local_fail_log" || true
      FAILED_LOGS+=("$local_fail_log|$name|$CURRENT_TARGET")

      # Print the tail inline immediately so it lives next to the failure.
      echo ""
      echo "--- last 80 lines of $name@$CURRENT_TARGET log ---" >&2
      tail -80 "$local_fail_log" >&2
      echo "--- end of $name@$CURRENT_TARGET log ---" >&2
      echo ""
    fi
  done
done

# -------- summary -------------------------------------------------------------
banner "Summary"
[[ ${#SUCCEEDED[@]} -gt 0 ]] && ok   "succeeded: ${SUCCEEDED[*]}"
[[ ${#SKIPPED[@]}   -gt 0 ]] && info "skipped:   ${SKIPPED[*]}"
[[ ${#FAILED[@]}    -gt 0 ]] && err  "failed:    ${FAILED[*]}"

# Re-emit per-shell failure tails grouped together at the end of the run so
# CI viewers don't have to scroll through every prior shell's compile output.
if [[ ${#FAILED_LOGS[@]} -gt 0 ]]; then
  echo ""
  banner "Failure logs (last 80 lines each)"
  for entry in "${FAILED_LOGS[@]}"; do
    IFS='|' read -r logpath fname ftarget <<< "$entry"
    echo ""
    echo "═══ $fname @ $ftarget ═══"
    tail -80 "$logpath" 2>/dev/null || echo "(no log captured)"
  done
fi

echo ""
for t in "${TARGETS[@]}"; do
  info "Installed binaries for $t ($BIN_DIR_ROOT/$t):"
  ls -lh "$BIN_DIR_ROOT/$t" 2>/dev/null | tail -n +2 | awk '{printf "  %-14s %8s  %s\n", $9, $5, $6" "$7" "$8}'
done

if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo ""
  err "One or more shells failed to build."
  exit 1
fi

echo ""
ok "All requested runtimes up to date."
echo ""
info "Next step: rebuild VIMS server to re-embed binaries (native host):"
echo "    cd $VIMS_ROOT && go build ./cmd/server"
echo ""
info "For cross-platform server builds:"
echo "    GOOS=linux   GOARCH=amd64 go build -o vims-server.linux-amd64   ./cmd/server"
echo "    GOOS=windows GOARCH=amd64 go build -o vims-server.windows-amd64 ./cmd/server"
