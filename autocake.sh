#!/bin/bash
# Two modes, chosen by the name the script is run as, not by a flag:
#   autocake        measure the link and apply cake
#   autocake-off    remove the cake and ifb state of a previous run
#
# Usage: ./autocake.sh                                    (apply, elevates itself)
#        ln -s autocake.sh autocake-off; ./autocake-off   (revert)
#
# README.md has the algorithm, requirements and limitations.

set -uo pipefail

# Keep the path as typed: readlink -f would resolve the autocake-off symlink,
# and its name has to survive the sudo re-exec.
case "${0}" in
/*) INVOKED_AS="${0}" ;;
*) INVOKED_AS="${PWD}/${0}" ;;
esac

# A symlink may also be named autocake-off.sh.
case "${0##*/}" in
*-off | *-off.sh) MODE=off ;;
*) MODE=on ;;
esac

if [ "${EUID}" -ne 0 ]; then
  command -v sudo > /dev/null 2>&1 || {
    echo "ERROR: must run as root, and sudo is not available" >&2
    exit 1
  }
  exec sudo -- "${INVOKED_AS}" "${@}"
fi

for cmd in tc curl ip awk head flock modprobe sort; do
  command -v "${cmd}" > /dev/null 2>&1 || {
    echo "missing dependency: ${cmd}" >&2
    exit 1
  }
done

# One instance at a time, so two can't fight over the ifb device and tc state.
# The kernel releases the lock when FD 9 closes, however the script exits.
#
# The lock file sits in a root-only directory because a read-only FD is enough
# to hold LOCK_EX, so any user could hold a lock on a world-readable file. That
# rules out falling back to /tmp when /run is missing.
[ -d /run ] || {
  echo "ERROR: /run not present; autocake needs a root-owned runtime directory" >&2
  exit 1
}
LOCK_DIR="/run/autocake"
if ! mkdir -p "${LOCK_DIR}" || ! chmod 0700 "${LOCK_DIR}"; then
  echo "ERROR: cannot prepare lock directory ${LOCK_DIR}" >&2
  exit 1
fi
LOCK_FILE="${LOCK_DIR}/lock"
exec 9<> "${LOCK_FILE}" || {
  echo "ERROR: cannot open lock file ${LOCK_FILE}" >&2
  exit 1
}
if ! flock -n 9; then
  echo "ERROR: another autocake instance is running (lock: ${LOCK_FILE})" >&2
  exit 1
fi

STATE_FILE="${LOCK_DIR}/state"
SAVED_IFACE=""
if [ -r "${STATE_FILE}" ]; then
  SAVED_IFACE=$(awk -F= '/^iface=/{print $2; exit}' "${STATE_FILE}")
fi

# Turning shaping off needs neither cake nor a recent curl, so it should still
# work on a system without them.
if [ "${MODE}" = on ]; then
  # Attaching cake to loopback checks for both sch_cake in the kernel and the
  # cake keyword in iproute2 before any measuring.
  modprobe sch_cake 2> /dev/null || true
  if ! tc qdisc replace dev lo root cake 2> /dev/null; then
    # A package manager's kernel upgrade deletes the running kernel's modules,
    # so nothing can load until a reboot.
    if [ ! -d "/lib/modules/$(uname -r)" ]; then
      echo "ERROR: /lib/modules/$(uname -r) is missing: the running kernel's modules were removed." >&2
      echo "  This usually means the kernel package was upgraded but the system hasn't rebooted." >&2
      echo "  Reboot to load the new kernel, then re-run autocake." >&2
    else
      echo "ERROR: cake qdisc unsupported on this system." >&2
      echo "  Need: Linux >= 4.19 with CONFIG_NET_SCH_CAKE, iproute2 >= 4.19." >&2
    fi
    exit 1
  fi
  tc qdisc del dev lo root 2> /dev/null || true

  # The latency probe needs --next (curl 7.36) to reuse one TLS connection.
  # This parses the version because `curl --help all` itself needs curl 7.73.
  CURL_VER="$(curl --version | awk 'NR==1{print $2}')"
  if [ "$(printf '7.36.0\n%s\n' "${CURL_VER}" | sort -V | head -n1)" != "7.36.0" ]; then
    echo "ERROR: curl ${CURL_VER} is too old; need >= 7.36 for --next." >&2
    exit 1
  fi
fi

# Turning shaping off works without an interface: it still deletes the ifb
# device, and its tc commands ignore errors.
default_iface() { ip -o route show default 2> /dev/null | awk '{print $5; exit}'; }
IFACE="$(default_iface)"
if [ "${MODE}" = on ] && [ -z "${IFACE}" ]; then
  # At boot the service can start before Wi-Fi has connected, so wait up to 60s
  # for a default route instead of leaving a failed unit.
  _waited=0
  until
    IFACE="$(default_iface)"
    [ -n "${IFACE}" ]
  do
    if [ "${_waited}" -ge 60 ]; then
      echo "no default route after 60s, giving up" >&2
      exit 1
    fi
    echo "waiting for default route... (${_waited}s)" >&2
    sleep 5
    _waited=$((_waited + 5))
  done
fi

if [ "${MODE}" = on ] && [ ! -d "/sys/class/net/${IFACE}/wireless" ]; then
  echo "default route is on ${IFACE} (not Wi-Fi); autocake is for Wi-Fi links only" >&2
  exit 0
fi

# Download backends, one per network operator. An entry is a URL template that
# takes a byte count, or a URL and the file's size, to load with HTTP Range.
DOWNLOAD_BACKENDS=(
  "https://speed.cloudflare.com/__down?bytes=%BYTES%"
  "https://proof.ovh.net/files/1Gb.dat 1073741824"
  "https://fsn1-speed.hetzner.com/1GB.bin 1073741824"
  "https://speedtest.us-east-1.linodeobjects.com/1GB_test.file 1073741824"
  "https://fra-de-ping.vultr.com/vultr.com.1000MB.bin 1048576000"
  "https://ipv4.scaleway.testdebit.info/1G.iso 1073741824"
)
# The backends that answered, as "url|max_bytes"; max_bytes is 0 for a URL
# template.
WORKING_DOWNLOAD_BACKENDS=()
SPEEDTEST_UP_URL="https://speed.cloudflare.com/__up"
# Latency backends, tried in order. The connectivity checks are built for
# frequent polling; Cloudflare is last because some regions block it.
LATENCY_BACKENDS=(
  "https://www.google.com/generate_204"
  "http://detectportal.firefox.com/success.txt"
  "https://captive.apple.com/hotspot-detect.html"
  "https://speed.cloudflare.com/__down?bytes=0"
)
LATENCY_URL=""
STREAMS=3
DOWN_BYTES=25000000
UP_BYTES=15000000
LOAD_DURATION_SEC=8
LOAD_BYTES_MIN=30000000
LOAD_BYTES_MAX=1000000000 # aggregate ceiling; LOAD_TIMEOUT bounds runtime
CURL_TIMEOUT=20
LOAD_TIMEOUT=12
LATENCY_TIMEOUT=10
# CLAUDE.md explains besteffort. Ingress also gets wash because the ISP's DSCP
# marks can't be trusted.
CAKE_OPTS="besteffort"
CAKE_INGRESS_OPTS="besteffort wash"
# A name of its own, so this never reuses or deletes someone else's ifb0.
IFB_DEV="ifb-autocake"
MIN_MBIT=5
STREAMING_GREAT_FLOOR=100   # Cloudflare's Streaming-Great download spec (Mbit)
STREAMING_FLOOR_HEADROOM=10 # only enforce floor when DL exceeds it by this
STEP_PCTS="92 80 65 50 35"
FAIL_PCT_CEILING=95
REFINE_ITERS=4
IDLE_BURSTS=3
IDLE_BURST_SAMPLES=8
LOADED_SAMPLES_LOW=13  # 12 effective post-handshake-discard, for clean links
LOADED_SAMPLES_HIGH=25 # 24 effective post-handshake-discard, for noisy links
JITTER_LOW_MS=4
JITTER_HIGH_MS=10
THRESHOLD_EXTRA_MIN_MS=8  # cake can deliver this on a clean link
THRESHOLD_EXTRA_MAX_MS=25 # beyond this is bufferbloat regardless of jitter
JITTER_THRESHOLD_MULT=2   # threshold extra = mult * idle_jitter, clamped
GREAT_JITTER_MS=30        # Cloudflare AIM "Great" loaded-jitter ceiling
JITTER_GATE_OFF=99999     # sentinel: jitter check disabled on noisy links

# Use the first latency backend that returns 200 or 204.
select_latency_backend() {
  local url code
  for url in "${LATENCY_BACKENDS[@]}"; do
    # On a connection failure curl writes 000 and exits non-zero.
    code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "${url}" 2> /dev/null || true)
    code="${code:-000}"
    echo "  probe: ${url} → ${code}" >&2
    if [ "${code}" = "200" ] || [ "${code}" = "204" ]; then
      LATENCY_URL="${url}"
      return 0
    fi
  done
  return 1
}

# Probe every download backend in parallel, so startup costs one timeout at
# most. Succeeds if at least one works.
probe_download_backends() {
  WORKING_DOWNLOAD_BACKENDS=()
  local probe_dir="${WORKDIR}/probe"
  mkdir -p "${probe_dir}"
  local i n="${#DOWNLOAD_BACKENDS[@]}"
  local entry url size
  local pids=()
  for ((i = 0; i < n; i++)); do
    entry="${DOWNLOAD_BACKENDS[i]}"
    url="${entry%% *}"
    size="${entry#* }"
    [ "${size}" = "${entry}" ] && size=0
    # Results go to numbered files and are read back in order, so the pool and
    # the output don't depend on which probe finishes first.
    (
      case "${url}" in
      *%BYTES%*)
        probe_url="${url//%BYTES%/100000}"
        code=$(curl -s -o /dev/null --max-time 6 -w '%{http_code}' "${probe_url}" 2> /dev/null || true)
        code="${code:-000}"
        echo "  probe: ${url%%/__*}/__down?bytes=100000 → ${code}" > "${probe_dir}/${i}.log"
        if [ "${code}" = "200" ]; then
          echo "${url}|0" > "${probe_dir}/${i}.ok"
        fi
        ;;
      *)
        code=$(curl -s -o /dev/null --max-time 6 -r 0-99999 -w '%{http_code}' "${url}" 2> /dev/null || true)
        code="${code:-000}"
        echo "  probe: ${url} (Range 0-99999) → ${code}" > "${probe_dir}/${i}.log"
        if [ "${code}" = "206" ] || [ "${code}" = "200" ]; then
          echo "${url}|${size}" > "${probe_dir}/${i}.ok"
        fi
        ;;
      esac
    ) &
    pids+=(${!})
  done
  # Only the probes: a bare `wait` would block on any other background job.
  wait "${pids[@]}"
  for ((i = 0; i < n; i++)); do
    [ -s "${probe_dir}/${i}.log" ] && cat "${probe_dir}/${i}.log" >&2
    [ -s "${probe_dir}/${i}.ok" ] && WORKING_DOWNLOAD_BACKENDS+=("$(< "${probe_dir}/${i}.ok")")
  done
  rm -rf "${probe_dir}"
  [ "${#WORKING_DOWNLOAD_BACKENDS[@]}" -gt 0 ]
}

# Set _pick_url and _pick_max for stream index $1. Globals, because a command
# substitution would make the curl started next a child of a subshell.
_pick_url=""
_pick_max=0
pick_download_backend() {
  local idx="${1}"
  local count="${#WORKING_DOWNLOAD_BACKENDS[@]}"
  local entry="${WORKING_DOWNLOAD_BACKENDS[idx % count]}"
  _pick_url="${entry%|*}"
  _pick_max="${entry##*|}"
}

# Start one download in the background, from the backend for stream index $4.
# $5 is curl's -w format, empty for streams that only generate load.
download_bg() {
  local out="${1}" bytes="${2}" timeout="${3}" idx="${4}" wfmt="${5}"
  pick_download_backend "${idx}"
  local args=(-s -o /dev/null --max-time "${timeout}")
  [ -n "${wfmt}" ] && args+=(-w "${wfmt}")
  if [ "${_pick_max}" = "0" ]; then
    curl "${args[@]}" "${_pick_url//%BYTES%/${bytes}}" > "${out}" &
  else
    [ "${bytes}" -gt "${_pick_max}" ] && bytes="${_pick_max}"
    args+=(-r "0-$((bytes - 1))")
    curl "${args[@]}" "${_pick_url}" > "${out}" &
  fi
}

# Start one upload in the background. Process substitution keeps $! as curl's
# own PID, so on_interrupt can kill it. There is only one upload backend because
# there are no other public endpoints that accept unauthenticated POSTs.
upload_bg() {
  local out="${1}" bytes="${2}" timeout="${3}" wfmt="${4}"
  local args=(-s -o /dev/null --max-time "${timeout}" -X POST --data-binary @-)
  [ -n "${wfmt}" ] && args+=(-w "${wfmt}")
  curl "${args[@]}" "${SPEEDTEST_UP_URL}" < <(head -c "${bytes}" /dev/zero) > "${out}" &
}

# Wait for background PIDs, including ones that already exited.
wait_all() {
  local pid
  for pid in "${@}"; do wait "${pid}" 2> /dev/null || true; done
}

# sqm_off [iface]: remove cake from iface (default: $IFACE) and delete the ifb
# device. The argument is for an interface shaped before the route changed.
sqm_off() {
  local iface="${1:-${IFACE:-}}"
  if [ -n "${iface}" ]; then
    tc qdisc del dev "${iface}" ingress 2> /dev/null || true
    tc qdisc del dev "${iface}" root 2> /dev/null || true
  fi
  tc qdisc del dev "${IFB_DEV}" root 2> /dev/null || true
  ip link del "${IFB_DEV}" 2> /dev/null || true
}

sqm_apply() {
  local up_cap="${1}" down_cap="${2}"
  # Without `set -e`, a failure here would go unnoticed and the unshaped link
  # would be measured as if it were capped. Exiting runs sqm_off through the
  # EXIT trap.
  modprobe ifb 2> /dev/null || true
  ip link add "${IFB_DEV}" type ifb 2> /dev/null || true
  ip link set dev "${IFB_DEV}" up || {
    echo "ERROR: cannot bring ${IFB_DEV} up; is ifb supported?" >&2
    exit 1
  }
  tc qdisc replace dev "${IFACE}" root cake bandwidth "${up_cap}Mbit" ${CAKE_OPTS} || {
    echo "ERROR: cake egress qdisc apply failed on ${IFACE}" >&2
    exit 1
  }
  tc qdisc replace dev "${IFACE}" handle ffff: ingress || {
    echo "ERROR: ingress qdisc apply failed on ${IFACE}" >&2
    exit 1
  }
  # A fixed pref and handle keep repeated calls from stacking filters. The
  # kernel can't replace this kind of filter, so later calls fail with EEXIST
  # while the first one stays in place.
  tc filter replace dev "${IFACE}" parent ffff: pref 10 handle 0x1 \
    protocol all matchall action mirred egress redirect dev "${IFB_DEV}" \
    2> /dev/null || true
  # shellcheck disable=SC2086
  tc qdisc replace dev "${IFB_DEV}" root cake bandwidth "${down_cap}Mbit" ${CAKE_INGRESS_OPTS} || {
    echo "ERROR: cake ingress qdisc apply failed on ${IFB_DEV}" >&2
    exit 1
  }
}

WORKDIR=$(mktemp -d) || {
  echo "ERROR: mktemp -d failed" >&2
  exit 1
}
# Until the final apply sets SQM_COMMITTED, exiting removes the shaping.
# on_interrupt also calls sqm_off itself, which is safe to run twice.
SQM_COMMITTED=0
on_interrupt() {
  echo
  echo "Interrupted, disabling SQM"
  local pids
  pids=$(jobs -p)
  # shellcheck disable=SC2086
  [ -n "${pids}" ] && kill ${pids} 2> /dev/null
  sqm_off
  exit 130
}
exit_cleanup() {
  rm -rf "${WORKDIR:-}"
  [ "${SQM_COMMITTED:-0}" -eq 1 ] || sqm_off
}
trap exit_cleanup EXIT
trap on_interrupt INT TERM HUP

# Request times to LATENCY_URL over one TLS connection, as "P75_ms JITTER_ms",
# where jitter is P95 - P25.
http_latency_stats() {
  local count="${1}"
  # curl resets its options at each --next, so every request needs --max-time.
  local args=()
  local i
  for ((i = 1; i <= count; i++)); do
    [ "${i}" -gt 1 ] && args+=(--next)
    args+=(-s -o /dev/null --max-time "${LATENCY_TIMEOUT}" -w '%{time_total}\n' "${LATENCY_URL}")
  done
  # Drop the first sample, which includes the TLS handshake, and any that timed
  # out, since curl reports a time for those too and they would inflate P95.
  curl "${args[@]}" 2> /dev/null |
    tail -n +2 |
    sort -n -k1 |
    awk -v LIMIT="${LATENCY_TIMEOUT}" '
        BEGIN { LIMIT = LIMIT * 0.95 }
        { if ($1 + 0 < LIMIT) v[++n] = $1 + 0 }
        END {
          if (n == 0) { print "0 0"; exit }
          p25 = int((n * 0.25) + 0.5); if (p25 < 1) p25 = 1
          p75 = int((n * 0.75) + 0.5); if (p75 < 1) p75 = 1; if (p75 > n) p75 = n
          p95 = int((n * 0.95) + 0.5); if (p95 < 1) p95 = 1; if (p95 > n) p95 = n
          printf "%.0f %.0f\n", v[p75] * 1000, (v[p95] - v[p25]) * 1000
        }
      '
}

# The median burst's "P75 JITTER" out of IDLE_BURSTS.
idle_baseline() {
  local i p75 jit pairs=""
  for ((i = 1; i <= IDLE_BURSTS; i++)); do
    read -r p75 jit < <(http_latency_stats "${IDLE_BURST_SAMPLES}")
    [ -n "${p75:-}" ] && [ "${p75}" -gt 0 ] || continue
    pairs="${pairs}${p75} ${jit}"$'\n'
    [ "${i}" -lt "${IDLE_BURSTS}" ] && sleep 1
  done
  if [ -z "${pairs}" ]; then
    echo "0 0"
    return
  fi
  # With an even number of bursts this takes the lower of the middle two.
  printf '%s' "${pairs}" | sort -n -k1 | awk '
    { rows[NR] = $0 }
    END {
      mid = int((NR + 1) / 2)
      if (mid < 1) mid = 1
      print rows[mid]
    }
  '
}

measure_parallel() {
  local dir="${1}" bytes="${2}" streams="${3}"
  local pids=()
  local i
  for ((i = 1; i <= streams; i++)); do
    if [ "${dir}" = down ]; then
      download_bg "${WORKDIR}/s${i}" "${bytes}" "${CURL_TIMEOUT}" "$((i - 1))" '%{speed_download} %{http_code}\n'
    else
      upload_bg "${WORKDIR}/s${i}" "${bytes}" "${CURL_TIMEOUT}" '%{speed_upload} %{http_code}\n'
    fi
    pids+=("${!}")
  done
  wait_all "${pids[@]}"

  local total_bps=0 bps http codes=""
  for ((i = 1; i <= streams; i++)); do
    read -r bps http < "${WORKDIR}/s${i}" 2> /dev/null || {
      bps=0
      http=0
    }
    codes="${codes}${codes:+,}${http:-curl-fail}"
    # 200 is a full body from a URL template and 206 a Range response. %.0f
    # because awk's print switches to exponents on large sums.
    if [ "${http:-0}" = 200 ] || [ "${http:-0}" = 206 ]; then
      total_bps=$(awk -v t="${total_bps}" -v b="${bps:-0}" 'BEGIN{printf "%.0f", t+b}')
    fi
    rm -f "${WORKDIR}/s${i}"
  done
  # The codes show why every stream failed, such as a rate limit.
  [ "${total_bps}" = 0 ] && echo "[${dir}: HTTP codes ${codes}]" >&2
  awk -v b="${total_bps}" 'BEGIN{printf "%d", (b*8/1e6) + 0.5}'
}

# Bytes each stream needs for all of them together to fill cap_mbit for
# LOAD_DURATION_SEC. Rounds up, so the streams reach the full cap.
load_bytes_per_stream() {
  local cap_mbit="${1}"
  local per_stream_mbit=$(((cap_mbit + STREAMS - 1) / STREAMS))
  [ "${per_stream_mbit}" -lt 1 ] && per_stream_mbit=1
  local bytes=$((per_stream_mbit * 125000 * LOAD_DURATION_SEC))
  local floor=$((LOAD_BYTES_MIN / STREAMS))
  local ceiling=$((LOAD_BYTES_MAX / STREAMS))
  [ "${bytes}" -lt "${floor}" ] && bytes="${floor}"
  [ "${bytes}" -gt "${ceiling}" ] && bytes="${ceiling}"
  echo "${bytes}"
}

# "P75_ms JITTER_ms" with STREAMS streams running in each direction.
#
# Streams that finish early or get a 429 let the queue drain, which would read
# as a pass, so this reports 0 0 unless at least STREAMS-1 are still running in
# each direction when sampling starts.
loaded_latency_bidir() {
  local down_cap="${1}" up_cap="${2}"
  local down_bytes up_bytes
  down_bytes=$(load_bytes_per_stream "${down_cap}")
  up_bytes=$(load_bytes_per_stream "${up_cap}")

  local down_pids=() up_pids=()
  local i
  for ((i = 1; i <= STREAMS; i++)); do
    download_bg /dev/null "${down_bytes}" "${LOAD_TIMEOUT}" "$((i - 1))" ''
    down_pids+=("${!}")
    upload_bg /dev/null "${up_bytes}" "${LOAD_TIMEOUT}" ''
    up_pids+=("${!}")
  done

  sleep 2

  local alive_down=0 alive_up=0 pid
  for pid in "${down_pids[@]}"; do
    kill -0 "${pid}" 2> /dev/null && alive_down=$((alive_down + 1))
  done
  for pid in "${up_pids[@]}"; do
    kill -0 "${pid}" 2> /dev/null && alive_up=$((alive_up + 1))
  done
  local min_alive=$((STREAMS - 1))
  [ "${min_alive}" -lt 1 ] && min_alive=1
  if [ "${alive_down}" -lt "${min_alive}" ] || [ "${alive_up}" -lt "${min_alive}" ]; then
    wait_all "${down_pids[@]}" "${up_pids[@]}"
    echo "0 0"
    return
  fi

  local lat jit
  read -r lat jit < <(http_latency_stats "${LOADED_SAMPLES}")
  wait_all "${down_pids[@]}" "${up_pids[@]}"
  echo "${lat:-0} ${jit:-0}"
}

# Whether a measurement is within both thresholds. A latency of 0 means the
# probe got no samples.
is_pass() {
  local lat="${1}" jit="${2}"
  [ "${lat}" -gt 0 ] && [ "${lat}" -le "${THRESHOLD_MS}" ] && [ "${jit}" -le "${JITTER_THRESHOLD_MS}" ]
}

# PASS, or FAIL with what was over its threshold.
classify_tag() {
  local lat="${1}" jit="${2}"
  if [ "${lat}" -le 0 ]; then
    echo "FAIL (probe stalled)"
    return
  fi
  if is_pass "${lat}" "${jit}"; then
    echo "PASS"
    return
  fi
  local lat_bad=0 jit_bad=0
  [ "${lat}" -gt "${THRESHOLD_MS}" ] && lat_bad=1
  [ "${jit}" -gt "${JITTER_THRESHOLD_MS}" ] && jit_bad=1
  if [ "${lat_bad}" -eq 1 ] && [ "${jit_bad}" -eq 1 ]; then
    echo "FAIL (latency+jitter)"
  elif [ "${lat_bad}" -eq 1 ]; then
    echo "FAIL (latency)"
  else
    echo "FAIL (jitter)"
  fi
}

# Print one measurement, its thresholds and whether it passed.
report_probe() {
  local prefix="${1}" lat="${2}" jit="${3}"
  echo "${prefix}P75=${lat}ms (≤${THRESHOLD_MS}) jitter=${jit}ms (≤${JITTER_THRESHOLD_DISPLAY}) [$(classify_tag "${lat}" "${jit}")]"
}

# try_pct <pct>: cap at pct of the measured bandwidth and test it under load.
# Sets LAST_DOWN, LAST_UP and LAST_LAT when it ran a test. Returns:
#   0  pass
#   1  latency or jitter over its threshold
#   2  skipped: the download cap is below STREAMING_GREAT_FLOOR
#   3  skipped: the cap rounds to 0 Mbit
try_pct() {
  local pct="${1}"
  local down_cap=$((DL * pct / 100))
  local up_cap=$((UL * pct / 100))
  [ "${down_cap}" -ge 1 ] && [ "${up_cap}" -ge 1 ] || return 3

  if [ "${ENFORCE_STREAMING_FLOOR}" -eq 1 ] && [ "${down_cap}" -lt "${STREAMING_GREAT_FLOOR}" ]; then
    echo "  ${pct}% → ${down_cap} Mbit down would drop below Streaming-Great floor (${STREAMING_GREAT_FLOOR}); skipping"
    return 2
  fi

  sqm_apply "${up_cap}" "${down_cap}"
  local lat jit
  read -r lat jit < <(loaded_latency_bidir "${down_cap}" "${up_cap}")

  LAST_DOWN="${down_cap}"
  LAST_UP="${up_cap}"
  LAST_LAT="${lat}"

  # The lowest latency of any cap, for the best-effort fallback.
  if [ "${lat}" -gt 0 ] && [ "${lat}" -lt "${BEST_NEARMISS_LAT}" ]; then
    BEST_NEARMISS_LAT="${lat}"
    BEST_NEARMISS_JIT="${jit}"
    BEST_NEARMISS_PCT="${pct}"
    BEST_NEARMISS_DOWN="${down_cap}"
    BEST_NEARMISS_UP="${up_cap}"
  fi

  report_probe "  ${pct}% → ${down_cap}/${up_cap} Mbit → " "${lat}" "${jit}"
  is_pass "${lat}" "${jit}" && return 0
  return 1
}

# Try each of STEP_PCTS and stop at the first that passes. Sets BEST_* from it,
# and FAIL_PCT to the last that didn't. QUALITY_FAILED remembers caps over a
# threshold, so a retry without the streaming floor skips them.
coarse_pass() {
  BEST_PCT=0
  BEST_DOWN=0
  BEST_UP=0
  BEST_LAT=0
  FAIL_PCT="${FAIL_PCT_CEILING}"
  local pct rc
  for pct in ${STEP_PCTS}; do
    case " ${QUALITY_FAILED} " in
    *" ${pct} "*)
      echo "  ${pct}% → previously failed quality this run; skipping"
      FAIL_PCT="${pct}"
      continue
      ;;
    esac
    try_pct "${pct}"
    rc=${?}
    case "${rc}" in
    0)
      BEST_PCT="${pct}"
      BEST_DOWN="${LAST_DOWN}"
      BEST_UP="${LAST_UP}"
      BEST_LAT="${LAST_LAT}"
      return 0
      ;;
    2 | 3)
      # Skipped without a test, so it isn't a quality failure, and a retry
      # without the floor may still pass it.
      FAIL_PCT="${pct}"
      ;;
    *)
      FAIL_PCT="${pct}"
      QUALITY_FAILED="${QUALITY_FAILED} ${pct}"
      ;;
    esac
  done
  return 1
}

# SQM_COMMITTED=1 keeps the EXIT trap from running sqm_off again.
if [ "${MODE}" = off ]; then
  target_iface="${SAVED_IFACE:-${IFACE}}"
  sqm_off "${target_iface}"
  rm -f "${STATE_FILE}"
  SQM_COMMITTED=1
  if [ -n "${target_iface}" ]; then
    echo "autocake SQM removed from ${target_iface}"
  else
    echo "autocake SQM removed (no iface state to clean)"
  fi
  exit 0
fi

# Start unshaped. If the previous run shaped another interface, clear that one
# too, or its redirect would point at the deleted ifb device.
sqm_off
if [ -n "${SAVED_IFACE}" ] && [ "${SAVED_IFACE}" != "${IFACE}" ]; then
  sqm_off "${SAVED_IFACE}"
fi
echo "Interface: ${IFACE}"
echo "Selecting latency probe backend..."
if ! select_latency_backend; then
  echo "ERROR: no latency probe backend reachable." >&2
  exit 1
fi
echo "  using: ${LATENCY_URL}"
echo "Measuring unloaded idle latency (${IDLE_BURSTS} bursts × ${IDLE_BURST_SAMPLES} samples)..."
read -r IDLE IDLE_JITTER < <(idle_baseline)
IDLE="${IDLE:-0}"
IDLE_JITTER="${IDLE_JITTER:-0}"
echo "  idle P75: ${IDLE}ms   idle jitter (P95-P25): ${IDLE_JITTER}ms"

if [ "${IDLE}" -le 0 ]; then
  echo "ERROR: idle latency probe failed; is ${LATENCY_URL} reachable?" >&2
  exit 1
fi

# More samples on a noisier link, so P75 stays meaningful.
if [ "${IDLE_JITTER}" -gt "${JITTER_HIGH_MS}" ]; then
  LOADED_SAMPLES="${LOADED_SAMPLES_HIGH}"
elif [ "${IDLE_JITTER}" -lt "${JITTER_LOW_MS}" ]; then
  LOADED_SAMPLES="${LOADED_SAMPLES_LOW}"
else
  LOADED_SAMPLES=$(((LOADED_SAMPLES_LOW + LOADED_SAMPLES_HIGH) / 2))
fi

THRESHOLD_EXTRA_MS=$((IDLE_JITTER * JITTER_THRESHOLD_MULT))
[ "${THRESHOLD_EXTRA_MS}" -lt "${THRESHOLD_EXTRA_MIN_MS}" ] && THRESHOLD_EXTRA_MS="${THRESHOLD_EXTRA_MIN_MS}"
[ "${THRESHOLD_EXTRA_MS}" -gt "${THRESHOLD_EXTRA_MAX_MS}" ] && THRESHOLD_EXTRA_MS="${THRESHOLD_EXTRA_MAX_MS}"
THRESHOLD_MS=$((IDLE + THRESHOLD_EXTRA_MS))

if [ "${IDLE_JITTER}" -ge "${GREAT_JITTER_MS}" ]; then
  JITTER_THRESHOLD_MS="${JITTER_GATE_OFF}"
  JITTER_THRESHOLD_DISPLAY="off; idle jitter ${IDLE_JITTER}ms ≥ ${GREAT_JITTER_MS}ms"
else
  JITTER_THRESHOLD_MS="${GREAT_JITTER_MS}"
  JITTER_THRESHOLD_DISPLAY="${JITTER_THRESHOLD_MS}ms"
fi

echo "  loaded latency threshold: idle + ${THRESHOLD_EXTRA_MS}ms = ${THRESHOLD_MS}ms"
echo "  loaded jitter threshold:  ${JITTER_THRESHOLD_DISPLAY}"
echo "  loaded samples per probe: ${LOADED_SAMPLES}"

echo "Probing download backends..."
if ! probe_download_backends; then
  echo "ERROR: no download backend reachable." >&2
  exit 1
fi
echo "  pool: ${#WORKING_DOWNLOAD_BACKENDS[@]} of ${#DOWNLOAD_BACKENDS[@]} backends responded"
for _entry in "${WORKING_DOWNLOAD_BACKENDS[@]}"; do
  echo "    ${_entry%|*}"
done
# One stream per backend at most: Cloudflare returns 429 under two sustained
# streams, which stalls every probe that follows.
if [ "${#WORKING_DOWNLOAD_BACKENDS[@]}" -lt "${STREAMS}" ]; then
  echo "  STREAMS reduced from ${STREAMS} to ${#WORKING_DOWNLOAD_BACKENDS[@]} (one stream per backend; avoids double-loading any single mirror)"
  STREAMS="${#WORKING_DOWNLOAD_BACKENDS[@]}"
fi
if [ "${STREAMS}" -eq 1 ]; then
  echo "  WARNING: single-stream probe: on fast links the queue may not stay full,"
  echo "    so the latency reading can falsely look idle. Re-run when more mirrors are reachable."
fi
echo "Measuring sustained throughput (${STREAMS} parallel streams per direction, distributed across pool)..."
DL=$(measure_parallel down "${DOWN_BYTES}" "${STREAMS}")
UL=$(measure_parallel up "${UP_BYTES}" "${STREAMS}")
echo "  down: ${DL} Mbit (aggregate of ${STREAMS} streams)"
echo "  up:   ${UL} Mbit (aggregate of ${STREAMS} streams)"

if [ "${DL:-0}" -lt "${MIN_MBIT}" ] || [ "${UL:-0}" -lt "${MIN_MBIT}" ]; then
  echo "ERROR: throughput measurement failed (down=${DL} up=${UL}); leaving unshaped" >&2
  exit 1
fi

# Enforce the floor only when the link has room above it.
if [ "${DL}" -ge $((STREAMING_GREAT_FLOOR + STREAMING_FLOOR_HEADROOM)) ]; then
  ENFORCE_STREAMING_FLOOR=1
  echo "  enforcing Streaming-Great floor: down cap ≥ ${STREAMING_GREAT_FLOOR} Mbit"
else
  ENFORCE_STREAMING_FLOOR=0
fi

echo "Target: loaded latency ≤ ${THRESHOLD_MS}ms under bidirectional load"

# If the unshaped link already passes, a cap would only slow it down.
echo "Testing unshaped link under bidirectional load..."
read -r UNSHAPED_LAT UNSHAPED_JIT < <(loaded_latency_bidir "${DL}" "${UL}")
report_probe "  unshaped: " "${UNSHAPED_LAT}" "${UNSHAPED_JIT}"
if is_pass "${UNSHAPED_LAT}" "${UNSHAPED_JIT}"; then
  echo "SQM not needed: the link meets the thresholds unshaped."
  exit 0
fi

# QUALITY_FAILED is space-separated, and coarse_pass matches it with spaces on
# both sides so that 5 doesn't match 35.
QUALITY_FAILED=""
BEST_NEARMISS_LAT=999999
BEST_NEARMISS_JIT=999999
BEST_NEARMISS_PCT=0
BEST_NEARMISS_DOWN=0
BEST_NEARMISS_UP=0
coarse_pass || true

if [ "${BEST_PCT}" -eq 0 ] && [ "${ENFORCE_STREAMING_FLOOR}" -eq 1 ]; then
  echo "Streaming-Great floor blocked every passing cap; retrying without floor..."
  ENFORCE_STREAMING_FLOOR=0
  coarse_pass || true
fi

BEST_EFFORT=0
if [ "${BEST_PCT}" -eq 0 ] && [ "${BEST_NEARMISS_LAT}" -lt 999999 ] && [ "${UNSHAPED_LAT}" -gt 0 ]; then
  IMPROVEMENT=$((UNSHAPED_LAT - BEST_NEARMISS_LAT))
  if [ "${IMPROVEMENT}" -gt $((UNSHAPED_LAT / 3)) ]; then
    echo "No cap met strict thresholds; applying ${BEST_NEARMISS_PCT}% as best-effort."
    echo "  unshaped P75 ${UNSHAPED_LAT}ms → ${BEST_NEARMISS_PCT}% gives ${BEST_NEARMISS_LAT}ms (jitter ${BEST_NEARMISS_JIT}ms)"
    echo "  link RF conditions limit Cloudflare 'Great' scoring; cake still cuts real-world bloat substantially"
    BEST_PCT="${BEST_NEARMISS_PCT}"
    BEST_DOWN="${BEST_NEARMISS_DOWN}"
    BEST_UP="${BEST_NEARMISS_UP}"
    BEST_LAT="${BEST_NEARMISS_LAT}"
    BEST_EFFORT=1
  fi
fi

if [ "${BEST_PCT}" -eq 0 ]; then
  echo "No cap produced acceptable loaded latency; leaving SQM off." >&2
  sqm_off
  exit 1
fi

# A cap that has passed, to step back to if a refined one fails the recheck.
ORIG_COARSE_PCT="${BEST_PCT}"

# Binary search between the passing cap and the next one up that failed.
if [ "${FAIL_PCT}" -gt "${BEST_PCT}" ]; then
  echo "Refining between ${BEST_PCT}% and ${FAIL_PCT}% (up to ${REFINE_ITERS} iterations)..."
  LO="${BEST_PCT}"
  HI="${FAIL_PCT}"
  for ((_iter = 1; _iter <= REFINE_ITERS; _iter++)); do
    MID=$(((LO + HI) / 2))
    [ "${MID}" -le "${LO}" ] && break
    if try_pct "${MID}"; then
      BEST_PCT="${MID}"
      BEST_DOWN="${LAST_DOWN}"
      BEST_UP="${LAST_UP}"
      BEST_LAT="${LAST_LAT}"
      LO="${MID}"
    else
      HI="${MID}"
    fi
  done
fi

echo "Re-verifying stability at ${BEST_PCT}%..."
sqm_apply "${BEST_UP}" "${BEST_DOWN}"
read -r RECHECK_LAT RECHECK_JIT < <(loaded_latency_bidir "${BEST_DOWN}" "${BEST_UP}")
report_probe "  recheck: " "${RECHECK_LAT}" "${RECHECK_JIT}"
USED_STEPDOWN=0
UNSTABLE_COMMIT=0
if [ "${BEST_EFFORT}" -eq 1 ]; then
  echo "  best-effort cap; strict recheck skipped (link can't meet 'Great' thresholds anyway)"
elif is_pass "${RECHECK_LAT}" "${RECHECK_JIT}"; then
  echo "  stable"
else
  # Go back to the coarse pass's cap if refining went above it, since it passed
  # once already. Otherwise step down a little.
  if [ "${BEST_PCT}" -gt "${ORIG_COARSE_PCT}" ]; then
    FALLBACK_PCT="${ORIG_COARSE_PCT}"
  else
    FALLBACK_PCT=$((BEST_PCT - 5))
  fi
  if [ "${FALLBACK_PCT}" -ge 30 ]; then
    echo "  not stable, stepping down to ${FALLBACK_PCT}%"
    try_pct "${FALLBACK_PCT}"
    rc=${?}
    case "${rc}" in
    0)
      # Test again before settling, since the variance that failed the recheck
      # could also pass a bad cap. try_pct left this cap applied.
      read -r FB_LAT FB_JIT < <(loaded_latency_bidir "${LAST_DOWN}" "${LAST_UP}")
      report_probe "  fallback recheck: " "${FB_LAT}" "${FB_JIT}"
      if is_pass "${FB_LAT}" "${FB_JIT}"; then
        BEST_PCT="${FALLBACK_PCT}"
        BEST_DOWN="${LAST_DOWN}"
        BEST_UP="${LAST_UP}"
        BEST_LAT="${FB_LAT}"
        RECHECK_LAT="${FB_LAT}"
        RECHECK_JIT="${FB_JIT}"
        USED_STEPDOWN=1
        echo "  fallback stable"
      else
        echo "  fallback also unstable, keeping ${BEST_PCT}% (link may be transient)"
        UNSTABLE_COMMIT=1
      fi
      ;;
    2)
      # The committed cap still failed its recheck, whatever the floor allows.
      echo "  fallback rung below Streaming-Great floor, keeping ${BEST_PCT}%"
      UNSTABLE_COMMIT=1
      ;;
    *)
      echo "  step-down probe also failed, keeping ${BEST_PCT}% (link may be transient)"
      UNSTABLE_COMMIT=1
      ;;
    esac
  else
    echo "  not stable but already at floor, keeping ${BEST_PCT}%"
    UNSTABLE_COMMIT=1
  fi
fi

# Confidence comes from measurements already taken.
CONF_SCORE=0
CONF_NOTES=()
if [ "${IDLE_JITTER}" -le "${JITTER_LOW_MS}" ]; then
  CONF_SCORE=$((CONF_SCORE + 1))
elif [ "${IDLE_JITTER}" -ge "${JITTER_HIGH_MS}" ]; then
  CONF_SCORE=$((CONF_SCORE - 1))
  CONF_NOTES+=("noisy idle baseline (jitter ${IDLE_JITTER}ms)")
fi
POOL_SIZE="${#WORKING_DOWNLOAD_BACKENDS[@]}"
if [ "${POOL_SIZE}" -ge 2 ]; then
  CONF_SCORE=$((CONF_SCORE + 1))
else
  CONF_SCORE=$((CONF_SCORE - 1))
  CONF_NOTES+=("only 1 download backend in pool")
fi
# A recheck that agrees with the search counts only if it passed, since two
# failures can agree too. A large difference always counts against it.
if [ "${BEST_LAT:-0}" -gt 0 ] && [ "${RECHECK_LAT:-0}" -gt 0 ]; then
  RECHECK_DELTA=$((RECHECK_LAT - BEST_LAT))
  [ "${RECHECK_DELTA}" -lt 0 ] && RECHECK_DELTA=$((-RECHECK_DELTA))
  if [ "${RECHECK_DELTA}" -le 3 ] && is_pass "${RECHECK_LAT}" "${RECHECK_JIT}"; then
    CONF_SCORE=$((CONF_SCORE + 1))
  elif [ "${RECHECK_DELTA}" -ge 8 ]; then
    CONF_SCORE=$((CONF_SCORE - 1))
    CONF_NOTES+=("recheck drifted ${RECHECK_DELTA}ms vs search probe")
  fi
fi
if [ "${BEST_EFFORT:-0}" -eq 1 ]; then
  CONF_SCORE=$((CONF_SCORE - 2))
  CONF_NOTES+=("best-effort cap (link can't reach Cloudflare 'Great')")
elif [ "${UNSTABLE_COMMIT:-0}" -eq 1 ]; then
  CONF_SCORE=$((CONF_SCORE - 2))
  CONF_NOTES+=("final cap failed stability rechecks")
elif [ "${USED_STEPDOWN}" -eq 1 ]; then
  CONF_SCORE=$((CONF_SCORE - 1))
  CONF_NOTES+=("step-down used after recheck instability")
fi
if [ "${CONF_SCORE}" -ge 2 ]; then
  CONFIDENCE="high"
elif [ "${CONF_SCORE}" -ge 0 ]; then
  CONFIDENCE="medium"
else
  CONFIDENCE="low"
fi

# The last cap tested may not be the best one, so apply that again.
sqm_apply "${BEST_UP}" "${BEST_DOWN}"
SQM_COMMITTED=1
# Best-effort: a write failure here doesn't undo the successful apply.
{
  printf 'iface=%s\n' "${IFACE}"
  printf 'ifb=%s\n' "${IFB_DEV}"
  printf 'pct=%s\n' "${BEST_PCT}"
  printf 'down_mbit=%s\n' "${BEST_DOWN}"
  printf 'up_mbit=%s\n' "${BEST_UP}"
  printf 'applied_at=%s\n' "$(date -u +%FT%TZ)"
} > "${STATE_FILE}" 2> /dev/null || true
echo "SQM ON at ${BEST_PCT}%: DOWN=${BEST_DOWN}Mbit UP=${BEST_UP}Mbit  [confidence: ${CONFIDENCE} (${CONF_SCORE})]"
if [ "${#CONF_NOTES[@]}" -gt 0 ]; then
  for _note in "${CONF_NOTES[@]}"; do
    echo "  note: ${_note}"
  done
fi
