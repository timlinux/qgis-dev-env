#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kartoza (Pty) Ltd <tim@kartoza.com>
# SPDX-License-Identifier: MIT
#
# qgis-dev — the single task implementation behind both `nix run .#<task>`
# and the Neovim <leader>p project menu (SRS FR-N4, NFR-M1).
set -euo pipefail

die() {
  printf 'qgis-dev: error: %s\n' "$*" >&2
  exit 1
}
note() { printf '▸ %s\n' "$*" >&2; }

# Shared palette for `help`/`explain` tables (NO_COLOR-aware, same hues as
# the devshell's activation banner). Plain assignment, not a function with
# `local`: both consumers are top-level `cmd_*` functions, not nested.
if [[ -z "${NO_COLOR:-}" && -t 1 ]]; then
  QD_BLUE=$'\033[38;2;84;162;204m'
  QD_AMBER=$'\033[38;2;238;179;72m'
  QD_GREY=$'\033[38;2;138;139;139m'
  QD_BOLD=$'\033[1m'
  QD_RESET=$'\033[0m'
else
  QD_BLUE="" QD_AMBER="" QD_GREY="" QD_BOLD="" QD_RESET=""
fi

_qd_heading() { printf '\n  %s%s%s\n' "$QD_AMBER" "$1" "$QD_RESET"; }
# Pads the plain command string to a fixed width *before* wrapping it in
# colour, so the invisible ANSI escapes never throw off column alignment.
_qd_row() {
  local padded
  printf -v padded '%-28s' "$1"
  printf '    %s%s%s%s %s%s%s\n' "$QD_BOLD" "$QD_BLUE" "$padded" "$QD_RESET" "$QD_GREY" "$2" "$QD_RESET"
}

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/qgis-dev-env"
BUILD_LOG="$STATE_HOME/build-log.tsv"
mkdir -p "$STATE_HOME"

ROOT=""
SIDECAR=""
BUILD=""
STATE=""

init() {
  ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" ||
    die "not inside a git checkout (run from a QGIS worktree)"
  [[ -f "$ROOT/CMakeLists.txt" && -d "$ROOT/src/core" ]] ||
    die "'$ROOT' does not look like a QGIS checkout"
  if [[ -n "${QGIS_DEV_SIDECAR:-}" ]]; then
    SIDECAR="$QGIS_DEV_SIDECAR"
  elif [[ -f "$ROOT/.dev-env/sidecar" ]]; then
    SIDECAR="$(cat "$ROOT/.dev-env/sidecar")"
  elif [[ -L "$ROOT/.envrc" ]]; then
    SIDECAR="$(dirname "$(dirname "$(readlink -f "$ROOT/.envrc")")")"
  else
    die "cannot locate the qgis-dev-env sidecar (re-run bootstrap.sh)"
  fi
  BUILD="$ROOT/build"
  STATE="$ROOT/.dev-env"
  mkdir -p "$STATE"
}

current_profile() { cat "$STATE/profile" 2>/dev/null || echo debug; }
current_linker() { cat "$STATE/linker" 2>/dev/null || echo default; }

# ---------------------------------------------------------------- perf mode
perf_tool() { command -v powerprofilesctl || true; }

perf_set() {
  local tool
  tool="$(perf_tool)"
  if [[ -z "$tool" ]]; then
    note "powerprofilesctl not found — performance mode unavailable on this host"
    return 0
  fi
  "$tool" set "$1" 2>/dev/null || note "could not set power profile '$1'"
}

perf_get() {
  local tool
  tool="$(perf_tool)"
  if [[ -n "$tool" ]]; then "$tool" get 2>/dev/null || echo unknown; else echo unavailable; fi
}

cmd_perf() {
  local marker="$STATE_HOME/perf-during-build"
  case "${1:-status}" in
  on)
    perf_set performance
    note "power profile now: $(perf_get)"
    ;;
  off)
    perf_set balanced
    note "power profile now: $(perf_get)"
    ;;
  build-toggle)
    if [[ -f "$marker" ]]; then
      rm -f "$marker"
      note "build-time performance boost: OFF"
    else
      touch "$marker"
      note "build-time performance boost: ON (performance profile during builds, restored after)"
    fi
    ;;
  status)
    note "power profile now: $(perf_get)"
    if [[ -f "$marker" ]]; then note "build-time boost: on"; else note "build-time boost: off"; fi
    ;;
  *) die "usage: qgis-dev perf [on|off|build-toggle|status]" ;;
  esac
}

# ------------------------------------------------------------- ccache delta
ccache_counters() { # prints "<hits> <misses>"
  local hits=0 misses=0 key value
  if command -v ccache >/dev/null; then
    while read -r key value _; do
      case "$key" in
      direct_cache_hit | preprocessed_cache_hit) hits=$((hits + value)) ;;
      cache_miss) misses=$((misses + value)) ;;
      esac
    done < <(ccache --print-stats 2>/dev/null || true)
  fi
  echo "$hits $misses"
}

# ------------------------------------------------------------ configure/build
cmd_configure() {
  local prof pf
  prof="$(current_profile)"
  pf="$SIDECAR/profiles/$prof.profile"
  [[ -f "$pf" ]] || die "unknown build profile '$prof' (available: $(cmd_profile list | tr '\n' ' '))"
  local -a CMAKE_ARGS=(-G Ninja)
  # Base flags come straight from the live QGIS checkout's flake
  # (QGIS_DEV_UPSTREAM_CMAKE_FLAGS_FILE — see flake.nix), so configure
  # always matches whatever this exact revision's nix/*.nix says it needs
  # (new WITH_* deps, moved Qt/Python paths, …) with no hand-kept list to
  # drift out of sync. Older/non-nix activations fall back to the
  # individually-pinned QGIS_DEV_QT_* vars.
  if [[ -n "${QGIS_DEV_UPSTREAM_CMAKE_FLAGS_FILE:-}" && -s "$QGIS_DEV_UPSTREAM_CMAKE_FLAGS_FILE" ]]; then
    while IFS= read -r flag; do
      [[ -n "$flag" ]] && CMAKE_ARGS+=("$flag")
    done <"$QGIS_DEV_UPSTREAM_CMAKE_FLAGS_FILE"
  else
    note "upstream QGIS cmake flags unavailable — falling back to pinned paths"
    [[ -n "${QGIS_DEV_QT_PLUGINS_DIR:-}" ]] && CMAKE_ARGS+=(-DQT_PLUGINS_DIR="$QGIS_DEV_QT_PLUGINS_DIR")
    [[ -n "${QGIS_DEV_QSCI_SIP_DIR:-}" ]] && CMAKE_ARGS+=(-DQSCI_SIP_DIR="$QGIS_DEV_QSCI_SIP_DIR")
    [[ -n "${QGIS_DEV_QSCI_DIST_INFO:-}" ]] && CMAKE_ARGS+=(-DQSCI_DIST_INFO="$QGIS_DEV_QSCI_DIST_INFO")
    [[ -n "${QGIS_DEV_PYQT6_DIST_INFO:-}" ]] && CMAKE_ARGS+=(-DPYQT6_DIST_INFO="$QGIS_DEV_PYQT6_DIST_INFO")
  fi
  CMAKE_ARGS+=(
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON
    -DCMAKE_C_COMPILER_LAUNCHER=ccache
    -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    -DCMAKE_INSTALL_PREFIX="$BUILD/app"
  )
  # shellcheck source=/dev/null
  source "$pf" # profile fragments append/override CMAKE_ARGS (cmake keeps the last -DVAR for any repeated name)
  # Linker is opt-in, not profile-specific: default is the toolchain's own
  # choice, same as the upstream QGIS flake build. `qgis-dev linker mold`
  # switches it on for faster incremental links; see cmd_linker. The -U
  # branch matters on an existing build/ tree: once CMAKE_LINKER_TYPE=MOLD
  # is cached, simply not passing it again would NOT revert it — CMake
  # keeps a cached value until something explicitly unsets or overwrites
  # it. -U actually removes the cache entry.
  if [[ "$(current_linker)" == mold ]]; then
    CMAKE_ARGS+=(-DCMAKE_LINKER_TYPE=MOLD)
  else
    CMAKE_ARGS+=(-UCMAKE_LINKER_TYPE)
  fi
  note "configuring profile '$prof' → $BUILD"
  cmake -S "$ROOT" -B "$BUILD" "${CMAKE_ARGS[@]}" "$@"
}

cmd_linker() {
  local f="$STATE/linker"
  case "${1:-}" in
  "")
    if [[ -f "$f" ]]; then cat "$f"; else echo "default (toolchain's own choice — matches the upstream QGIS flake build)"; fi
    ;;
  mold)
    echo mold >"$f"
    note "linker set to 'mold' — reconfiguring"
    cmd_configure
    note "run 'qgis-dev relink' to re-link under mold without a full rebuild"
    ;;
  default)
    rm -f "$f"
    note "linker set to 'default' (matches the upstream QGIS flake build) — reconfiguring"
    cmd_configure
    note "run 'qgis-dev relink' to re-link under the default linker without a full rebuild"
    ;;
  *) die "usage: qgis-dev linker [mold|default]" ;;
  esac
}

log_build() { # ts host worktree branch profile targets jobs duration hitpct result hits misses
  if [[ ! -s "$BUILD_LOG" ]]; then
    printf 'timestamp\thost\tworktree\tbranch\tprofile\ttargets\tjobs\tduration_s\tccache_hit_pct\tresult\tccache_hits\tccache_misses\n' >"$BUILD_LOG"
  elif ! head -1 "$BUILD_LOG" | grep -q 'ccache_hits'; then
    # migrate pre-hits/misses logs: extend header, pad old rows
    local tmp
    tmp="$(mktemp)"
    awk 'NR == 1 { print $0 "\tccache_hits\tccache_misses"; next }
         { print $0 "\t-\t-" }' "$BUILD_LOG" >"$tmp"
    mv "$tmp" "$BUILD_LOG"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" >>"$BUILD_LOG"
}

cmd_build() {
  local -a ninja_args=() targets=()
  local jobs=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -j)
      jobs="$2"
      ninja_args+=(-j "$2")
      shift
      ;;
    -j*)
      jobs="${1#-j}"
      ninja_args+=("$1")
      ;;
    *) targets+=("$1") ;;
    esac
    shift
  done
  [[ -n "$jobs" ]] || jobs="$(nproc)" # ninja defaults to all cores (FR: all-cores builds)
  [[ -f "$BUILD/build.ninja" ]] || cmd_configure

  local prof boost=0 prev_power=""
  prof="$(current_profile)"
  if [[ -f "$STATE_HOME/perf-during-build" ]]; then
    boost=1
    prev_power="$(perf_get)"
    perf_set performance
    note "performance boost active (was: $prev_power)"
  fi
  restore_power() {
    if [[ "$boost" -eq 1 ]]; then perf_set "${prev_power:-balanced}"; fi
  }
  trap restore_power EXIT

  local h0 m0 h1 m1 t0 t1 rc=0
  read -r h0 m0 <<<"$(ccache_counters)"
  t0="$(date +%s)"
  # asan-ubsan binaries include build-time tools ninja runs as custom
  # commands (e.g. the SRS db generator) — LeakSanitizer's default
  # detect_leaks=1 can fail the build over trivial toolchain-internal
  # leaks (e.g. the C++ demangler's one-time cache). Real leak hunting
  # happens via `qgis-dev run`, which sets its own ASAN_OPTIONS with
  # detect_leaks=1 deliberately.
  local -a asan_env=()
  [[ "$prof" == "asan-ubsan" ]] && asan_env=(ASAN_OPTIONS="detect_leaks=0")
  CCACHE_NAMESPACE="$prof" env "${asan_env[@]}" ninja -C "$BUILD" "${ninja_args[@]}" "${targets[@]}" || rc=$?
  t1="$(date +%s)"
  read -r h1 m1 <<<"$(ccache_counters)"

  local dh=$((h1 - h0)) dm=$((m1 - m0)) pct="-" dur=$((t1 - t0)) result=ok branch
  ((dh + dm > 0)) && pct=$((100 * dh / (dh + dm)))
  [[ "$rc" -eq 0 ]] || result=fail
  branch="$(git -C "$ROOT" branch --show-current 2>/dev/null || echo -)"
  log_build "$(date -Is)" "$(hostname)" "$ROOT" "$branch" "$prof" \
    "${targets[*]:-all}" "$jobs" "$dur" "$pct" "$result" "$dh" "$dm"
  note "build $result: ${dur}s, ccache ${pct}% (${dh} hits / ${dm} misses) — log: $BUILD_LOG"
  trap - EXIT
  restore_power
  return "$rc"
}

cmd_stats() {
  [[ -s "$BUILD_LOG" ]] || die "no builds logged yet"
  local n="${1:-20}" graph=0
  [[ "${1:-}" == "--graph" ]] && {
    graph=1
    n=200
  }
  {
    head -1 "$BUILD_LOG"
    tail -n "+2" "$BUILD_LOG" | tail -n "$n"
  } | cut -f1,4,5,6,7,8,9,10,11,12 | column -t -s"$(printf '\t')"
  echo
  tail -n "+2" "$BUILD_LOG" | tail -n "$n" | awk -F'\t' '
    { d[NR]=$8; sum+=$8; if (min==""||$8<min) min=$8; if ($8>max) max=$8 }
    END {
      if (NR==0) exit
      split("▁▂▃▄▅▆▇█", blocks, "")
      printf "trend  "
      for (i=1; i<=NR; i++) {
        idx = (max>min) ? int(((d[i]-min)/(max-min))*7)+1 : 1
        printf "%s", blocks[idx]
      }
      printf "\nbuilds %d   avg %.0fs   min %ds   max %ds\n", NR, sum/NR, min, max
    }'
  if [[ "$graph" -eq 1 ]]; then
    command -v gnuplot >/dev/null || die "gnuplot not available (enter the devshell)"
    local out="$STATE_HOME/build-times.svg"
    gnuplot <<EOF
set terminal svg size 1000,400 background rgb "white"
set output "$out"
set title "QGIS build times"
set ylabel "seconds"
set xlabel "build #"
set grid
plot "<tail -n +2 '$BUILD_LOG'" using 8 with linespoints title "duration (s)"
EOF
    note "graph written: $out"
  fi
}

fmt_hms() { # seconds -> "1h2m3s" / "2m3s" / "45s"
  local s="${1:-0}" h m
  s=${s%.*}
  h=$((s / 3600))
  m=$(((s % 3600) / 60))
  s=$((s % 60))
  if [[ "$h" -gt 0 ]]; then printf '%dh%dm%ds' "$h" "$m" "$s"; elif [[ "$m" -gt 0 ]]; then printf '%dm%ds' "$m" "$s"; else printf '%ds' "$s"; fi
}

cmd_report() {
  [[ -s "$BUILD_LOG" ]] || die "no builds logged yet — run 'qgis-dev build' first"
  command -v gnuplot >/dev/null || die "gnuplot not available (enter the devshell)"

  local fmt=pdf open=0 a
  for a in "$@"; do
    case "$a" in
    --pdf) fmt=pdf ;;
    --svg) fmt=svg ;;
    --png) fmt=png ;;
    --open) open=1 ;;
    *) die "usage: qgis-dev report [--pdf|--svg|--png] [--open]" ;;
    esac
  done

  local work clean prof
  work="$(mktemp -d)"
  clean="$work/clean.tsv"
  prof="$work/prof.tsv"

  # One awk pass: emit per-build numeric rows (clean.tsv), accumulate per-profile
  # averages (prof.tsv), and print scalar summary as KEY=VALUE lines.
  local vars
  vars="$(awk -F'\t' -v clean="$clean" -v prof="$prof" '
    NR == 1 { next }
    {
      idx++
      dur = $8 + 0
      ok = ($10 == "ok") ? 1 : 0
      hit = ($9 == "-" || $9 == "") ? "-" : $9
      printf "%d\t%d\t%s\t%d\n", idx, dur, hit, ok > clean
      sum += dur; durs[idx] = dur
      if (min == "" || dur < min) min = dur
      if (dur > max) max = dur
      if (ok) okc++; else failc++
      if ($9 != "-" && $9 != "") { hsum += $9; hn++ }
      hits += ($11 == "-" ? 0 : $11); miss += ($12 == "-" ? 0 : $12)
      pd[$5] += dur; pc[$5]++
      last = dur
    }
    END {
      if (idx == 0) { print "EMPTY=1"; exit }
      # per-profile file (index, avg, count, name)
      pi = 0
      for (p in pd) { pi++; printf "%d\t%.0f\t%d\t%s\n", pi, pd[p]/pc[p], pc[p], p > prof }
      # median
      n = asorti_simple(durs, sorted)
      if (n % 2) med = durs_sorted[(n+1)/2]; else med = (durs_sorted[n/2] + durs_sorted[n/2+1]) / 2
      printf "RPT_TOTAL=%d\n", idx
      printf "RPT_SUM=%d\n", sum
      printf "RPT_AVG=%d\n", sum/idx
      printf "RPT_MIN=%d\n", min
      printf "RPT_MAX=%d\n", max
      printf "RPT_MED=%d\n", med
      printf "RPT_OK=%d\n", okc
      printf "RPT_FAIL=%d\n", failc
      printf "RPT_HIT=%.1f\n", (hn ? hsum/hn : 0)
      printf "RPT_HITS=%d\n", hits
      printf "RPT_MISS=%d\n", miss
      printf "RPT_LAST=%d\n", last
      # log-scale the duration panel when a cold build dwarfs incrementals
      printf "RPT_YLOG=%d\n", (med > 0 && max > 15 * med) ? 1 : 0
    }
    # mawk-safe numeric sort of values in a[] -> global durs_sorted[1..n]
    function asorti_simple(arr, _tmp,   i, j, k, n, v) {
      n = 0
      for (i in arr) { n++; vals[n] = arr[i] }
      for (i = 2; i <= n; i++) { v = vals[i]; j = i - 1
        while (j >= 1 && vals[j] > v) { vals[j+1] = vals[j]; j-- }
        vals[j+1] = v }
      for (k = 1; k <= n; k++) durs_sorted[k] = vals[k]
      return n
    }
  ' "$BUILD_LOG")"
  eval "$vars"
  [[ "${EMPTY:-0}" == 1 ]] && die "no completed builds to report on"

  local cache="unknown"
  if command -v ccache >/dev/null; then
    cache="$(ccache -s 2>/dev/null | awk -F': *' '/Cache size/ {gsub(/ +/," ",$2); print $2; exit}')"
    [[ -n "$cache" ]] || cache="empty"
  fi

  local ext="$fmt" out
  out="$STATE_HOME/build-report.$ext"
  local host gendate
  host="$(hostname)"
  gendate="$(date '+%Y-%m-%d %H:%M')"

  gnuplot \
    -e "infile='$clean'" -e "proffile='$prof'" -e "outfile='$out'" -e "term='$fmt'" \
    -e "host='$host'" -e "gendate='$gendate'" \
    -e "rtotal=$RPT_TOTAL" -e "ravg='$(fmt_hms "$RPT_AVG")'" -e "rmed='$(fmt_hms "$RPT_MED")'" \
    -e "rmin='$(fmt_hms "$RPT_MIN")'" -e "rmax='$(fmt_hms "$RPT_MAX")'" -e "rlast='$(fmt_hms "$RPT_LAST")'" \
    -e "rhit=$RPT_HIT" -e "rhits=$RPT_HITS" -e "rmisses=$RPT_MISS" \
    -e "rok=$RPT_OK" -e "rfail=$RPT_FAIL" -e "rcache='$cache'" -e "ylog=$RPT_YLOG" \
    "${QGIS_DEV_REPORT_GNUPLOT:-$SIDECAR/lib/report.gnuplot}"

  rm -rf "$work"
  note "build report written: $out"
  note "$RPT_TOTAL builds · avg $(fmt_hms "$RPT_AVG") · median $(fmt_hms "$RPT_MED") · ccache ${RPT_HIT}%"
  if [[ "$open" -eq 1 ]]; then
    (xdg-open "$out" >/dev/null 2>&1 &) || note "could not open $out"
  fi
}

cmd_debugprep() {
  # Prepare a debug launch: self-heal the build-tree marker, warn if PyQGIS
  # staging is absent, and print the binary path on stdout for the DAP config.
  local bin="$BUILD/output/bin/qgis"
  [[ -x "$bin" ]] || die "no built binary at $bin — run 'qgis-dev build' first"
  ensure_build_marker
  [[ -f "$BUILD/output/python/qgis/PyQt/__init__.py" ]] ||
    note "python staging missing — run 'qgis-dev configure' if you need PyQGIS in the debugger"
  printf '%s\n' "$bin"
}

ensure_build_marker() {
  # qgisbuildpath.txt tells QGIS binaries they run from a build tree (PyQGIS
  # and resources then resolve against the build output, not the install
  # prefix). CMake writes it at configure time only; restore it if lost.
  local marker="$BUILD/output/bin/qgisbuildpath.txt"
  if [[ -d "$BUILD/output/bin" && ! -f "$marker" ]]; then
    printf '%s\n%s\n' "$ROOT" "$BUILD/output" >"$marker"
    note "restored qgisbuildpath.txt (running-from-build-tree marker)"
  fi
}

cmd_distclean() {
  local wipe_ccache=0 arg
  for arg in "$@"; do
    case "$arg" in
    --ccache) wipe_ccache=1 ;;
    *) die "usage: qgis-dev distclean [--ccache]" ;;
    esac
  done
  note "removing $BUILD (CMakeCache, CMakeFiles, compile_commands.json, every compiled object)"
  rm -rf "$BUILD"
  if [[ -e "$ROOT/CMakeUserPresets.json" ]]; then
    note "removing stale $ROOT/CMakeUserPresets.json ('qgis-dev qtcreator' regenerates it)"
    rm -f "$ROOT/CMakeUserPresets.json"
  fi
  if [[ "$wipe_ccache" -eq 1 ]]; then
    if command -v ccache >/dev/null; then
      note "clearing ccache at ${CCACHE_DIR:-?} (shared across all worktrees/profiles — everyone's next build recompiles from scratch)"
      ccache --clear >/dev/null
    else
      note "ccache not on PATH — nothing to clear"
    fi
  fi
  note "distclean done — 'qgis-dev configure' (or 'qgis-dev build') starts completely fresh"
}

cmd_relink() {
  # Force every target to relink (e.g. after a linker/toolchain change)
  # WITHOUT losing compiled objects. A bare `rm -rf build/output` is a trap:
  # configure-time files (qgisbuildpath.txt) live there too, so we must
  # reconfigure after clearing it.
  [[ -f "$BUILD/build.ninja" ]] || die "not configured yet — nothing to relink"
  note "clearing linked artifacts ($BUILD/output) — compiled objects are kept"
  rm -rf "$BUILD/output"
  cmd_configure
  note "now run 'qgis-dev build' — it will relink from cached objects"
}

# --------------------------------------------------------------- run / test
cmd_run() {
  local bin="$BUILD/output/bin/qgis"
  [[ -x "$bin" ]] || die "no built binary at $bin — run 'qgis-dev build' first"
  ensure_build_marker
  # The qgis.PyQt shim is staged at configure time under build/output —
  # if it is gone, PyQGIS dies with "No module named 'qgis.PyQt'".
  if [[ ! -f "$BUILD/output/python/qgis/PyQt/__init__.py" ]]; then
    note "python staging incomplete (qgis.PyQt missing) — reconfiguring to restore it"
    cmd_configure
  fi
  mkdir -p "$STATE/profiles"
  note "launching $bin (isolated profile under .dev-env/profiles — your real QGIS profile is safe)"
  # No QGIS_PREFIX_PATH: the qgisbuildpath.txt marker drives path discovery;
  # a prefix env var selects install-layout paths and breaks PyQGIS.
  "$bin" --profiles-path "$STATE" "$@"
}

cmd_designer() {
  command -v designer >/dev/null || die "Qt Designer not available (enter the devshell)"
  local arg="${1:-}" uifile="" f base hdr uibase b
  if [[ "$arg" == *.ui && -f "$arg" ]]; then
    uifile="$arg"
  elif [[ -n "$arg" && -f "$arg" ]]; then
    # QGIS links a dialog to its .ui via an `#include "ui_<name>.h"` — often
    # in the paired header, so scan the file and its .cpp/.h counterpart.
    base="${arg%.*}"
    for f in "$arg" "${base}.h" "${base}.cpp"; do
      [[ -f "$f" ]] || continue
      hdr="$(grep -hoE 'ui_[a-zA-Z0-9_]+\.h' "$f" | head -1 || true)"
      if [[ -n "$hdr" ]]; then
        uibase="${hdr#ui_}"
        uibase="${uibase%.h}"
        uifile="$(find "$ROOT/src" -name "${uibase}.ui" 2>/dev/null | head -1)"
        [[ -n "$uifile" ]] && break
      fi
    done
    if [[ -z "$uifile" ]]; then # basename fallback (…base.ui or ….ui)
      b="$(basename "$base")"
      uifile="$(find "$ROOT/src" \( -iname "${b}base.ui" -o -iname "${b}.ui" \) 2>/dev/null | head -1)"
    fi
  fi
  if [[ -n "$uifile" && -f "$uifile" ]]; then
    note "Qt Designer: $uifile"
    setsid designer "$uifile" >/dev/null 2>&1 </dev/null &
  else
    [[ -n "$arg" ]] && note "no .ui found for $(basename "$arg") — launching Qt Designer"
    setsid designer >/dev/null 2>&1 </dev/null &
  fi
  disown 2>/dev/null || true
}

cmd_qtcreator() {
  command -v qtcreator >/dev/null || die "Qt Creator not available (enter the devshell)"
  # Configure for real BEFORE Qt Creator ever opens — Build/Run work the
  # instant the window appears, with no "project not configured" step.
  [[ -f "$BUILD/build.ninja" ]] || cmd_configure

  local prof user_data_dir ext_dir
  prof="$(current_profile)"
  settings="$STATE/qtcreator"
  mkdir -p "$settings"
  # The four profiles in CMakePresets.json are `hidden` (FR-K1) — invisible
  # to any preset picker. This is the ONLY visible preset, regenerated on
  # every launch to point at the build/ tree just configured above with no
  # cache variables of its own (everything real already lives in
  # CMakeCache.txt), so Qt Creator auto-selects it instead of asking: no
  # kit wizard, no preset picker, ever.
  # environment.ASAN_OPTIONS=detect_leaks=0 is scoped by CMake to the
  # configure step only, so it covers any reconfigure Qt Creator triggers on
  # its own (CMakeLists.txt edits, cache clears) — the same QCA-probe hang
  # described in profiles/asan-ubsan.profile, but cmd_configure's export
  # there never reaches cmake invocations Qt Creator makes by itself. A
  # harmless no-op outside the asan-ubsan profile, and it doesn't touch
  # Qt Creator's Run environment, so `qgis-dev run`'s detect_leaks=1 at
  # actual runtime (see cmd_run) is unaffected.
  cat >"$ROOT/CMakeUserPresets.json" <<PRESET
{
  "version": 3,
  "configurePresets": [
    {
      "name": "qgis-dev-active",
      "displayName": "QGIS (qgis-dev — profile: $prof)",
      "generator": "Ninja",
      "binaryDir": "\${sourceDir}/build",
      "environment": {
        "ASAN_OPTIONS": "detect_leaks=0"
      }
    }
  ]
}
PRESET
  # Seed a larger default editor font via Qt Creator's own settings store
  # (TextEditor::FontSettings — [FontSettings]/FontSize is a stable,
  # long-standing key, not something that drifts across releases) rather
  # than a global Qt env var. Only written once: if [FontSettings] is
  # already present the user has either been here before or changed it via
  # Options → Text Editor → Fonts & Color, and that choice is left alone.
  # Qt Creator has no equivalent Options knob for the surrounding chrome
  # (menus/toolbars/sidebar) — that font comes from the OS/Qt platform
  # theme, outside Qt Creator's settings entirely.
  local ini="$settings/QtProject/QtCreator.ini"
  if [[ ! -f "$ini" ]] || ! grep -q '^\[FontSettings\]' "$ini"; then
    mkdir -p "$(dirname "$ini")"
    printf '\n[FontSettings]\nFontSize=%s\nFontZoom=100\n' \
      "${QGIS_DEV_QTCREATOR_FONT_SIZE:-16}" >>"$ini"
  fi
  note "Qt Creator: $ROOT (profile '$prof', build/ already configured; settings isolated under .dev-env/qtcreator; editor font pre-set via Options → Text Editor → Fonts & Color — override with QGIS_DEV_QTCREATOR_FONT_SIZE before the first launch)"
  setsid qtcreator -settingspath "$settings" "$ROOT/CMakeLists.txt" "$@" >/dev/null 2>&1 </dev/null &
  disown 2>/dev/null || true
}

cmd_vscode() {
  command -v code >/dev/null || die "Visual Studio Code not available (enter the devshell)"

  # Configure for real BEFORE Visual Studio Code ever opens — Build/Run work the
  # instant the window appears, with no "project not configured" step.
  [[ -f "$BUILD/build.ninja" ]] || cmd_configure

  local prof user_dir extensions_dir settings_file extensions_source
  prof="$(current_profile)"
  user_dir="$STATE/vscode"
  extensions_dir="$STATE/vscode-extensions"
  extensions_source="$SIDECAR/lib/vscode-extensions.json"

  # Workspace settings, not user/profile settings: VS Code only reads
  # profile settings from well-known paths under User/ inside the profile's
  # own (version-specific, non-deterministic-id) storage, so a flat
  # "$user_dir/settings.json" is never actually read. Workspace settings at
  # the project root are profile-agnostic and the standard way CMake Tools
  # is configured per-project — regenerated on every launch, same as Qt
  # Creator's CMakeUserPresets.json, so it always matches the active
  # profile and can't go stale.
  settings_file="$ROOT/.vscode/settings.json"
  mkdir -p "$ROOT/.vscode"
  cp "$SIDECAR/lib/vscode-settings.json" "$settings_file"

  note "VS Code: $ROOT (profile '$prof', build/ configured; CMake Tools reconfigure disabled — see .vscode/settings.json)"

  VSCODE_PROFILE="$prof" VSCODE_USER_DIR="$user_dir" VSCODE_EXT_DIR="$extensions_dir" \
    VSCODE_SETTINGS_FILE="$settings_file" VSCODE_EXTENSIONS_SOURCE="$extensions_source" \
    WORKING_DIR="$ROOT" \
    setsid bash "$SIDECAR/lib/start-vscode.sh" "$@" >/dev/null 2>&1 </dev/null &
  disown 2>/dev/null || true
}


cmd_test() {
  [[ -f "$BUILD/build.ninja" ]] || die "not configured — run 'qgis-dev configure' first"
  (cd "$BUILD" && QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-offscreen}" ctest --output-on-failure "$@")
}

cmd_test_file() {
  local f="${1:?usage: qgis-dev test-file <path>}"
  local name
  name="$(basename "$f")"
  name="${name%.*}"
  note "running ctest matching '$name'"
  cmd_test -R "$name"
}

# --------------------------------------------------------------------- docs
cmd_docs() { cmd_build apidoc; }

cmd_docs_serve() {
  local idx dir
  idx="$(find "$BUILD/doc" -name index.html 2>/dev/null | head -1 || true)"
  [[ -n "$idx" ]] || die "no built docs found — run 'qgis-dev docs' first"
  dir="$(dirname "$idx")"
  note "serving $dir at http://localhost:8000 (Ctrl-C to stop)"
  python3 -m http.server 8000 -d "$dir"
}

# --------------------------------------------------------- standards / hooks
cmd_precommit() {
  command -v pre-commit >/dev/null || die "pre-commit not available (enter the devshell)"
  local -a files=() existing=()
  if [[ "${1:-}" == "--branch" ]]; then
    local base
    base="$(git -C "$ROOT" merge-base origin/master HEAD 2>/dev/null)" ||
      die "cannot find merge-base with origin/master"
    mapfile -t files < <(git -C "$ROOT" diff --name-only "$base"..HEAD)
  else
    mapfile -t files < <(
      {
        git -C "$ROOT" diff --name-only HEAD
        git -C "$ROOT" diff --cached --name-only
      } | sort -u
    )
  fi
  local f
  for f in "${files[@]}"; do [[ -f "$ROOT/$f" ]] && existing+=("$f"); done
  if [[ "${#existing[@]}" -eq 0 ]]; then
    note "no changed files — nothing to check"
    return 0
  fi
  note "pre-commit over ${#existing[@]} file(s)"
  (cd "$ROOT" && pre-commit run --files "${existing[@]}")
}

cmd_tidy() {
  local f="${1:?usage: qgis-dev tidy <file>}"
  local ct="${QGIS_DEV_CLANG_TIDY:-clang-tidy}"
  command -v "$ct" >/dev/null 2>&1 || [[ -x "$ct" ]] || die "clang-tidy not available (enter the devshell)"
  [[ -f "$BUILD/compile_commands.json" ]] || die "no compile_commands.json — run 'qgis-dev configure'"
  "$ct" -p "$BUILD" "$f"
}

# clang-format at the QGIS pre-commit version (FR-Q4). Default: only the
# lines changed vs HEAD (minimal, reviewer-friendly diffs). --all: whole file.
cmd_fmt() {
  local all=0 f="" a
  for a in "$@"; do
    case "$a" in
    --all) all=1 ;;
    *) f="$a" ;;
    esac
  done
  [[ -n "$f" && -f "$f" ]] || die "usage: qgis-dev fmt [--all] <file>"
  case "$f" in
  *.cpp | *.cc | *.cxx | *.c | *.h | *.hpp) ;;
  *) return 0 ;; # not a C/C++ file — nothing to do
  esac
  local cf="${QGIS_DEV_CLANG_FORMAT:-clang-format}"
  command -v "$cf" >/dev/null 2>&1 || [[ -x "$cf" ]] || die "clang-format not available (enter the devshell)"
  # Pin the config to the checkout's .clang-format explicitly. Without this,
  # a config-discovery miss silently falls back to LLVM defaults (ColumnLimit
  # 80 + comment reflow), which wraps QGIS's long comments — QGIS sets
  # ColumnLimit 200 and ReflowComments false, so touched lines never rewrap.
  local style="file"
  [[ -f "$ROOT/.clang-format" ]] && style="file:$ROOT/.clang-format"

  if [[ "$all" -eq 1 ]] || ! git -C "$ROOT" ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then
    "$cf" -i --style="$style" "$f"
    if [[ "$all" -eq 1 ]]; then
      note "clang-format (whole file): $(basename "$f")"
    else
      note "clang-format (new file): $(basename "$f")"
    fi
    return 0
  fi

  # Touched-line ranges from the +side of the diff vs HEAD (staged+unstaged).
  local -a ranges=()
  local h start len
  while IFS= read -r h; do
    [[ "$h" =~ \+([0-9]+)(,([0-9]+))? ]] || continue
    start="${BASH_REMATCH[1]}"
    len="${BASH_REMATCH[3]:-1}"
    [[ "$len" -eq 0 ]] && continue # pure deletion — no lines to format
    ranges+=(--lines="$start:$((start + len - 1))")
  done < <(git -C "$ROOT" diff -U0 --no-color HEAD -- "$f" 2>/dev/null | grep '^@@')

  if [[ "${#ranges[@]}" -eq 0 ]]; then
    note "no changed lines in $(basename "$f")"
    return 0
  fi
  "$cf" -i --style="$style" "${ranges[@]}" "$f"
  note "clang-format (${#ranges[@]} touched range(s)): $(basename "$f")"
}

# Variable/identifier naming per QGIS's .clang-tidy (readability-identifier-
# naming). Prints file:line:col: warning lines for the editor to consume.
cmd_naming() {
  local f="${1:?usage: qgis-dev naming <file>}"
  [[ -f "$f" ]] || die "no such file: $f"
  local ct="${QGIS_DEV_CLANG_TIDY:-clang-tidy}"
  command -v "$ct" >/dev/null 2>&1 || [[ -x "$ct" ]] || die "clang-tidy not available (enter the devshell)"
  [[ -f "$BUILD/compile_commands.json" ]] || die "no compile_commands.json — run 'qgis-dev configure'"
  # Inherit the tree's .clang-tidy but relax ClassMemberCase to camelBack —
  # QGIS's static "settings" members are camelBack, not sCamelCase, so the
  # upstream rule flags QGIS's own compliant code. InheritParentConfig merges
  # (not replaces), so all other naming rules still apply. Mirrors .clangd.
  local cfg='{InheritParentConfig: true, CheckOptions: {readability-identifier-naming.ClassMemberCase: camelBack, readability-identifier-naming.ClassMemberPrefix: ""}}'
  "$ct" -p "$BUILD" --checks='-*,readability-identifier-naming' \
    --config="$cfg" --quiet "$f" 2>/dev/null |
    grep -E ':[0-9]+:[0-9]+: (warning|error):' || true
}

cmd_tags() {
  command -v ctags >/dev/null || die "ctags not available (enter the devshell)"
  note "regenerating supplementary tags (SIP, CMake, shell) → .dev-env/tags"
  (cd "$ROOT" && find . \( -path ./build -o -path ./.git -o -path ./external \) -prune -o \
    -type f \( -name '*.sip' -o -name '*.sip.in' -o -name 'CMakeLists.txt' \
    -o -name '*.cmake' -o -name '*.sh' \) -print |
    ctags -L - -o "$STATE/tags" --tag-relative=yes 2>/dev/null)
  note "done: $(wc -l <"$STATE/tags") tag entries"
}

# ------------------------------------------------------------ cmake tweaking
cmd_flags() {
  [[ -f "$BUILD/CMakeCache.txt" ]] || die "not configured yet — run 'qgis-dev configure'"
  grep -E '^(WITH_|ENABLE_|BUILD_|CMAKE_BUILD_TYPE)[A-Z0-9_]*:' "$BUILD/CMakeCache.txt" | sort
}

cmd_targets() {
  [[ -f "$BUILD/build.ninja" ]] || die "not configured yet — run 'qgis-dev configure'"
  ninja -C "$BUILD" -t targets depth 1 2>/dev/null | cut -d: -f1 | sort
}

cmd_profile() {
  case "${1:-}" in
  "") current_profile ;;
  list)
    local p
    for p in "$SIDECAR"/profiles/*.profile; do basename "$p" .profile; done
    ;;
  *)
    [[ -f "$SIDECAR/profiles/$1.profile" ]] ||
      die "no such profile '$1' (available: $(cmd_profile list | tr '\n' ' '))"
    echo "$1" >"$STATE/profile"
    note "build profile set to '$1' — reconfiguring"
    cmd_configure
    ;;
  esac
}

# ------------------------------------------------------------------ worktree
cmd_worktree() {
  local sub="${1:-list}"
  shift || true
  case "$sub" in
  add)
    local branch="${1:?usage: qgis-dev worktree add <branch> [<base>]}" base="${2:-master}"
    local safe dir
    safe="${branch//\//-}"
    dir="$(dirname "$ROOT")/$(basename "$ROOT")-$safe"
    [[ -e "$dir" ]] && die "$dir already exists"
    if git -C "$ROOT" show-ref --verify --quiet "refs/heads/$branch"; then
      git -C "$ROOT" worktree add "$dir" "$branch"
    else
      git -C "$ROOT" worktree add -b "$branch" "$dir" "$base"
    fi
    "$SIDECAR/bootstrap.sh" "$dir"
    note "worktree ready: $dir (bootstrapped; ccache is shared, so builds start warm)"
    ;;
  list) git -C "$ROOT" worktree list ;;
  porcelain) git -C "$ROOT" worktree list --porcelain ;;
  status)
    local wt branch dirty ahead size
    printf '%-50s %-30s %6s %8s %8s\n' WORKTREE BRANCH DIRTY AHEAD BUILD
    while read -r wt; do
      branch="$(git -C "$wt" branch --show-current 2>/dev/null || echo '?')"
      dirty="$(git -C "$wt" status --porcelain 2>/dev/null | wc -l)"
      ahead="$(git -C "$wt" rev-list --count '@{upstream}..HEAD' 2>/dev/null || echo '-')"
      size="$(du -sh "$wt/build" 2>/dev/null | cut -f1 || true)"
      printf '%-50s %-30s %6s %8s %8s\n' "$wt" "$branch" "$dirty" "$ahead" "${size:--}"
    done < <(git -C "$ROOT" worktree list --porcelain | awk '/^worktree /{print $2}')
    ;;
  remove)
    local dir="${1:?usage: qgis-dev worktree remove <path> [--force]}" force="${2:-}"
    [[ -d "$dir" ]] || die "no such worktree: $dir"
    if [[ "$force" != "--force" ]]; then
      [[ -z "$(git -C "$dir" status --porcelain)" ]] ||
        die "worktree has uncommitted changes — commit/stash them or pass --force"
      if ! git -C "$dir" rev-parse --abbrev-ref '@{upstream}' >/dev/null 2>&1; then
        die "branch has no upstream (nothing pushed) — pass --force to remove anyway"
      fi
      [[ -z "$(git -C "$dir" rev-list '@{upstream}..HEAD' 2>/dev/null)" ]] ||
        die "branch has unpushed commits — push them or pass --force"
    fi
    rm -rf "$dir/build" "$dir/.dev-env"
    if [[ "$force" == "--force" ]]; then
      git -C "$ROOT" worktree remove --force "$dir"
    else
      git -C "$ROOT" worktree remove "$dir"
    fi
    note "removed $dir (shared ccache untouched)"
    ;;
  prune) git -C "$ROOT" worktree prune -v ;;
  *) die "usage: qgis-dev worktree [add|list|status|remove|prune]" ;;
  esac
}

# ------------------------------------------------------------------------ QA
diag_dir() {
  local d
  d="$STATE/diagnostics/$(date +%Y%m%d-%H%M%S)-$1"
  mkdir -p "$d"
  printf '%s\n' "$d"
}

qa_exe() { # default to the qgis binary; accept an explicit executable
  if [[ -n "${1:-}" && -x "${1:-}" ]]; then printf '%s\n' "$1"; else printf '%s\n' "$BUILD/output/bin/qgis"; fi
}

memcheck_to_locations() { # valgrind log → "path:line: message" lines
  local log="$1" map="$STATE/filemap.tsv"
  if [[ ! -s "$map" ]]; then
    (cd "$ROOT" && find src -type f \( -name '*.cpp' -o -name '*.h' \) -printf '%f\t%p\n' >"$map")
  fi
  gawk -v mapfile="$map" -v root="$ROOT" '
    BEGIN {
      while ((getline line < mapfile) > 0) {
        split(line, a, "\t")
        if (!(a[1] in m)) m[a[1]] = a[2]
      }
    }
    /^==[0-9]+== [0-9,]+ bytes/ || /Invalid (read|write)/ || /Conditional jump/ || /uninitialised/ {
      head = $0; sub(/^==[0-9]+== */, "", head); found = 0
    }
    match($0, /\(([A-Za-z0-9_.-]+\.(cpp|h)):([0-9]+)\)/, g) {
      if (!found && (g[1] in m)) {
        printf "%s/%s:%s: %s\n", root, m[g[1]], g[3], head
        found = 1
      }
    }' "$log"
}

cmd_qa() {
  local tool="${1:-list}"
  shift || true
  case "$tool" in
  memcheck)
    command -v valgrind >/dev/null || die "valgrind not available (enter the devshell)"
    local exe d supp=()
    exe="$(qa_exe "${1:-}")"
    [[ $# -gt 0 && -x "${1:-}" ]] && shift
    d="$(diag_dir memcheck)"
    local f
    for f in "$SIDECAR"/suppressions/*.supp; do supp+=("--suppressions=$f"); done
    note "valgrind memcheck → $d/valgrind.log"
    note "(slow — for most memory bugs 'qgis-dev qa asan' is the better first tool)"
    mkdir -p "$STATE/profiles"
    valgrind --leak-check=full --num-callers=25 \
      "${supp[@]}" --log-file="$d/valgrind.log" \
      "$exe" --profiles-path "$STATE" "$@" || true
    memcheck_to_locations "$d/valgrind.log"
    note "full log: $d/valgrind.log"
    ;;
  asan)
    local target="${1:-qgis}" d exe
    shift || true
    note "switching to 'asan-ubsan' profile (was: $(current_profile))"
    echo asan-ubsan >"$STATE/profile"
    cmd_configure
    cmd_build "$target"
    d="$(diag_dir asan)"
    exe="$BUILD/output/bin/qgis"
    [[ "$target" != qgis && -x "$BUILD/output/bin/$target" ]] && exe="$BUILD/output/bin/$target"
    note "running $exe under ASan/UBSan…"
    mkdir -p "$STATE/profiles"
    ASAN_OPTIONS="log_path=$d/asan:halt_on_error=0:detect_leaks=1" \
      UBSAN_OPTIONS="log_path=$d/ubsan:print_stacktrace=1" \
      "$exe" --profiles-path "$STATE" "$@" || true
    cat "$d"/asan.* "$d"/ubsan.* 2>/dev/null || note "no sanitizer reports — clean run"
    note "reports (if any) in $d; switch back with 'qgis-dev profile debug'"
    ;;
  heaptrack)
    command -v heaptrack >/dev/null || die "heaptrack not available (enter the devshell)"
    local exe d
    exe="$(qa_exe "${1:-}")"
    d="$(diag_dir heaptrack)"
    mkdir -p "$STATE/profiles"
    note "heaptrack → $d"
    heaptrack -o "$d/heaptrack" \
      "$exe" --profiles-path "$STATE" || true
    if command -v heaptrack_gui >/dev/null; then heaptrack_gui "$d"/heaptrack.* & fi
    ;;
  perf)
    command -v perf >/dev/null || die "perf not available (enter the devshell; see README for kernel.perf_event_paranoid)"
    local exe d
    exe="$(qa_exe "${1:-}")"
    d="$(diag_dir perf)"
    mkdir -p "$STATE/profiles"
    note "perf record (dwarf call graphs) → $d/perf.data"
    perf record -g --call-graph dwarf -o "$d/perf.data" -- \
      "$exe" --profiles-path "$STATE" || true
    if command -v hotspot >/dev/null; then
      hotspot "$d/perf.data" &
    else
      note "open with: perf report -i $d/perf.data"
    fi
    ;;
  callgrind)
    command -v valgrind >/dev/null || die "valgrind not available (enter the devshell)"
    local exe d
    exe="$(qa_exe "${1:-}")"
    d="$(diag_dir callgrind)"
    mkdir -p "$STATE/profiles"
    valgrind --tool=callgrind \
      --callgrind-out-file="$d/callgrind.out" \
      "$exe" --profiles-path "$STATE" || true
    if command -v kcachegrind >/dev/null; then kcachegrind "$d/callgrind.out" & fi
    note "callgrind data: $d/callgrind.out"
    ;;
  cppcheck)
    command -v cppcheck >/dev/null || die "cppcheck not available (enter the devshell)"
    local path="${1:-$ROOT/src/core}"
    cppcheck --enable=warning,style,performance --inline-suppr --quiet \
      --template='{file}:{line}: {severity}: {message}' "$path"
    ;;
  gammaray)
    command -v gammaray >/dev/null || die "gammaray not available (see SRS FR-G7)"
    local pid
    pid="$(pgrep -n -f "$BUILD/output/bin/qgis" || true)"
    if [[ -n "$pid" ]]; then
      note "attaching GammaRay to running QGIS (pid $pid)"
      gammaray --pid "$pid" &
    else
      die "no running QGIS from this build tree — start it with 'qgis-dev run' first"
    fi
    ;;
  list)
    if [[ -d "$STATE/diagnostics" ]]; then
      find "$STATE/diagnostics" -mindepth 1 -maxdepth 1 -type d | sort
    else
      note "no diagnostic reports yet"
    fi
    ;;
  *) die "usage: qgis-dev qa [memcheck|asan|heaptrack|perf|callgrind|cppcheck|gammaray|list]" ;;
  esac
}

# --------------------------------------------------------------------- sync
# `qgis` is overridden at invocation time with the real checkout path
# (see flake.nix / overlay/envrc — never a declared relative input, which
# hits real Nix bugs), so there is nothing to re-lock: every activation
# already re-reads this checkout fresh. direnv's watch_file on QGIS's own
# flake.nix/flake.lock already re-evaluates automatically on your next
# shell prompt after a `git pull`. This command only forces that right
# now, inside an already-open session.
cmd_sync() {
  note "QGIS checkout: $(git -C "$ROOT" log -1 --format='%h %cd %s' --date=short 2>/dev/null || echo "$ROOT")"
  if [[ -n "${DIRENV_DIR:-}" ]] && command -v direnv >/dev/null; then
    direnv reload 2>/dev/null || true
    note "direnv cache invalidated — your next shell prompt picks up any new QGIS dependencies"
  else
    note "no active direnv session detected — re-enter the checkout (or run 'nix develop --impure --override-input qgis \"git+file://$ROOT\"') to pick up changes"
  fi
}

# -------------------------------------------------------------------- doctor
cmd_doctor() {
  local fails=0
  ok() { printf '  \342\234\223 %s\n' "$*"; }
  bad() {
    printf '  \342\234\227 %s\n' "$*"
    fails=$((fails + 1))
  }
  echo "qgis-dev doctor — $ROOT"
  local b
  for b in cmake ninja ccache clangd basedpyright pre-commit valgrind mold; do
    if command -v "$b" >/dev/null; then ok "$b available"; else bad "$b missing (devshell inactive? run 'direnv allow')"; fi
  done
  if [[ -d "$SIDECAR" ]]; then ok "sidecar: $SIDECAR"; else bad "sidecar directory missing"; fi
  if [[ -L "$ROOT/.envrc" ]]; then ok ".envrc symlink in place"; else bad ".envrc missing or not a symlink (re-run bootstrap.sh)"; fi
  if [[ -f "$BUILD/compile_commands.json" ]]; then ok "compile_commands.json present"; else bad "no compile_commands.json (run 'qgis-dev configure')"; fi
  if [[ ! -d "$BUILD/output" ]] || [[ -f "$BUILD/output/python/qgis/PyQt/__init__.py" ]]; then
    ok "python staging (qgis.PyQt) intact"
  else
    bad "qgis.PyQt staging missing — run 'qgis-dev configure' (PyQGIS would be disabled)"
  fi
  local common
  common="$(cd "$ROOT" && readlink -f "$(git rev-parse --git-common-dir)")"
  if grep -q 'qgis-dev-env' "$common/info/exclude" 2>/dev/null; then ok "git exclude block registered"; else bad "exclude block missing (re-run bootstrap.sh)"; fi
  if [[ -e "$common/hooks/pre-push" ]]; then ok "anti-leak pre-push guard installed"; else bad "pre-push guard missing"; fi
  if [[ -e "$common/hooks/pre-commit" ]]; then ok "pre-commit hooks installed"; else bad "pre-commit hooks not installed (run 'pre-commit install' in the checkout)"; fi
  # Isolation across every worktree (FR-W7, FR-I4)
  local wt leaks
  while read -r wt; do
    leaks="$(git -C "$wt" status --porcelain 2>/dev/null |
      grep -cE '(\.envrc|\.nvim\.lua|\.exrc|\.clangd|pyrightconfig\.json|\.luarc\.json|CMakePresets\.json|CMakeUserPresets\.json|CMakeLists\.txt\.user|PROMPT\.log|SRS-qgis-dev-env\.md|\.dev-env|qgis-dev-env|\.vscode)' || true)"
    if [[ "$leaks" -eq 0 ]]; then
      ok "isolation intact: $wt"
    else
      bad "OVERLAY FILES VISIBLE to upstream git in $wt — unstage them now (git restore --staged <file>)"
    fi
  done < <(git -C "$ROOT" worktree list --porcelain | awk '/^worktree /{print $2}')
  if [[ "$fails" -eq 0 ]]; then
    note "all checks passed"
  else
    die "$fails check(s) failed"
  fi
}

cmd_explain() {
  # Deliberately no init() — like `help`, this works from anywhere in the
  # devshell, not just inside a QGIS checkout. QGIS_DEV_SIDECAR is exported
  # by the devshell itself (flake.nix / overlay/envrc), so it's always set
  # once you're in a `nix develop`, regardless of cwd.
  local src="${QGIS_DEV_SIDECAR:?not inside the qgis-dev-env devshell}/lib/tools.md" line name desc
  [[ -f "$src" ]] || die "tool glossary missing: $src"
  printf '  %sWhat each tool in this devshell does%s\n' "$QD_BOLD" "$QD_RESET"
  while IFS= read -r line; do
    case "$line" in
    '## '*) _qd_heading "${line#\#\# }" ;;
    '|'*'Tool'*'Does'*'|' | *'---'*) ;; # header / separator rows
    '|'*'|'*)
      name="$(awk -F'|' '{print $2}' <<<"$line" | sed -e 's/^ *//' -e 's/ *$//' -e 's/\*\*//g')"
      desc="$(awk -F'|' '{print $3}' <<<"$line" | sed -e 's/^ *//' -e 's/ *$//' -e 's/`//g')"
      _qd_row "$name" "$desc"
      ;;
    esac
  done <"$src"
  printf '\n  %sfull detail%s  https://timlinux.github.io/qgis-dev-env/reference/toolchain/\n\n' "$QD_GREY" "$QD_RESET"
}

usage() {
  printf '  %sqgis-dev%s  %sQGIS developer tasks — shared by `nix run .#<task>` and Neovim%s\n' \
    "$QD_BOLD" "$QD_RESET" "$QD_GREY" "$QD_RESET"

  _qd_heading "Build"
  _qd_row "configure [-DVAR=VAL...]" "cmake-configure build/ with the active profile"
  _qd_row "build [-jN] [target...]" "ninja build (all cores by default; timed + logged)"
  _qd_row "clean" "ninja clean"
  _qd_row "distclean [--ccache]" "wipe build/ + generated presets for a from-scratch configure"
  _qd_row "relink" "clear linked outputs + reconfigure (compiled objects kept)"
  _qd_row "flags | targets" "list cmake cache flags / ninja targets"
  _qd_row "profile [name|list]" "show / switch build profile (reconfigures)"
  _qd_row "linker [mold|default]" "show / switch linker (default matches the upstream QGIS flake)"

  _qd_heading "Run & test"
  _qd_row "run [args...]" "launch the build with an isolated QGIS profile"
  _qd_row "debugprep" "self-heal + print the binary path (used by nvim DAP)"
  _qd_row "test [ctest args...]" "run ctest (offscreen)"
  _qd_row "test-file <path>" "run the test matching a source file"

  _qd_heading "Editors"
  _qd_row "qtcreator [args...]" "configure, then open Qt Creator — no kit wizard, no preset picker"
  _qd_row "vscode [args...]" "configure, then open VS Code — CMake Tools + clangd preconfigured"
  _qd_row "designer [file]" "open Qt Designer (non-blocking); resolves a .ui from a source file"

  _qd_heading "Docs & standards"
  _qd_row "docs | docs-serve" "build / serve the QGIS API (Doxygen) docs"
  _qd_row "precommit [--branch]" "QGIS pre-commit hooks on changed files (or branch diff)"
  _qd_row "fmt [--all] <file>" "clang-format (v21) — touched lines, or the whole file"
  _qd_row "naming <file>" "QGIS identifier-naming check (clang-tidy) → warnings"
  _qd_row "tidy <file>" "clang-tidy one file"
  _qd_row "tags" "regenerate supplementary ctags (SIP/CMake/shell)"

  _qd_heading "Worktrees & QA"
  _qd_row "worktree <add|list|status|remove|prune>" ""
  _qd_row "qa <memcheck|asan|heaptrack|perf|callgrind|cppcheck|gammaray|list>" ""

  _qd_heading "Performance & health"
  _qd_row "stats [N|--graph]" "build-time history (table + trend; svg with --graph)"
  _qd_row "report [--pdf|--svg|--png] [--open]" "branded build-performance infographic"
  _qd_row "perf [on|off|build-toggle|status]" "CPU performance mode control"
  _qd_row "ccache-stats | ccache-zero" "cache statistics / reset counters"
  _qd_row "sync" "refresh the devshell now (direnv also does this on your next prompt)"
  _qd_row "doctor" "toolchain + isolation health check (all worktrees)"

  _qd_heading "Learn more"
  _qd_row "explain" "what every tool in this devshell does"
  _qd_row "help" "this screen"
  printf '\n  %shandbook%s  https://timlinux.github.io/qgis-dev-env/\n\n' "$QD_GREY" "$QD_RESET"
}

cmd="${1:-help}"
shift || true
case "$cmd" in
help | --help | -h) usage ;;
explain) cmd_explain "$@" ;;
stats) cmd_stats "$@" ;;
report)
  # reads the machine-global build log; no checkout needed (like stats). The
  # gnuplot template comes from QGIS_DEV_REPORT_GNUPLOT (store path) when set.
  cmd_report "$@"
  ;;
perf)
  # deliberately no init — perf mode is host-level and works outside a checkout
  cmd_perf "$@"
  ;;
configure)
  init
  cmd_configure "$@"
  ;;
linker)
  init
  cmd_linker "$@"
  ;;
build)
  init
  cmd_build "$@"
  ;;
clean)
  init
  note "cleaning $BUILD"
  ninja -C "$BUILD" clean
  ;;
distclean)
  init
  cmd_distclean "$@"
  ;;
relink)
  init
  cmd_relink
  ;;
debugprep)
  init
  cmd_debugprep
  ;;
run)
  init
  cmd_run "$@"
  ;;
designer)
  init
  cmd_designer "$@"
  ;;
qtcreator)
  init
  cmd_qtcreator "$@"
  ;;
vscode)
  init
  cmd_vscode "$@"
  ;;
test)
  init
  cmd_test "$@"
  ;;
test-file)
  init
  cmd_test_file "$@"
  ;;
docs)
  init
  cmd_docs
  ;;
docs-serve)
  init
  cmd_docs_serve
  ;;
precommit)
  init
  cmd_precommit "$@"
  ;;
tidy)
  init
  cmd_tidy "$@"
  ;;
fmt)
  init
  cmd_fmt "$@"
  ;;
naming)
  init
  cmd_naming "$@"
  ;;
tags)
  init
  cmd_tags
  ;;
flags)
  init
  cmd_flags
  ;;
targets)
  init
  cmd_targets
  ;;
profile)
  init
  cmd_profile "$@"
  ;;
worktree)
  init
  cmd_worktree "$@"
  ;;
qa)
  init
  cmd_qa "$@"
  ;;
ccache-stats)
  command -v ccache >/dev/null || die "ccache not available"
  ccache -s
  ;;
ccache-zero)
  command -v ccache >/dev/null || die "ccache not available"
  ccache -z
  note "ccache statistics zeroed"
  ;;
sync)
  init
  cmd_sync
  ;;
doctor)
  init
  cmd_doctor
  ;;
*) die "unknown command '$cmd' — see 'qgis-dev help'" ;;
esac
