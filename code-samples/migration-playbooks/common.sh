# ---- Shared by every playbook (ADR 0121). Author: Sai Kolanupaka ----------------------------------
# Runs a migration end to end after you have signed in once. Each phase is safe to run again: what
# exists is reused, and a finished phase is skipped on the next run (handoff/.playbook-done).
#
# Usage: handoff/playbook.sh [options] [phase ...]
#   No phase: every phase in order, from the first not yet done.
#   --yes            don't stop to ask before applying, cutting over or deleting
#   --redo           run the named phases even if they are marked done
#   --list           print the phases and which are done, then stop
#   --<name> <value> a setting the phases below use (see SETTINGS)
# No key is written to disk, put in your shell history or passed on a command line of yours: keys move
# through pipes from the cloud that issues them to the one that needs them.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$(dirname "$HERE")"
TF="${TF:-tofu}"
IACT="${IACTRANSLATE:-iactranslate}"
STATE="$HERE/.playbook-done"
YES=0; REDO=0; LIST=0; WANT=()

log()  { printf '\n== %s  %s\n' "$(date +%H:%M:%S)" "$*"; }
note() { printf '   %s\n' "$*"; }
die()  { printf '\nStopped: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is not installed (needed for: $2)."; }
# A setting: from this run's options, else the last run's (handoff/.playbook-done), else the default.
opt()  { local v="OPT_${1//-/_}" s; s="${!v:-}"
         [ -n "$s" ] || s="$(sed -n "s/^opt:$1=//p" "$STATE" 2>/dev/null | tail -1)"; printf '%s' "${s:-${2:-}}"; }
must() { local v; v="$(opt "$1")"; [ -n "$v" ] || die "--$1 is required: $2"; printf '%s' "$v"; }
remember() { grep -qxF "$1" "$STATE" 2>/dev/null || echo "$1" >> "$STATE"; }
known()    { grep -qxF "$1" "$STATE" 2>/dev/null; }
# A JSON value from stdin: py '<expression over d and a>' [values...]. The expression is always a fixed
# string in these playbooks, never data: names and IDs are passed as values, read as a[0], a[1], ...
py() { python3 -c 'import json,sys
d=json.load(sys.stdin); a=sys.argv[2:]
v=eval(sys.argv[1])  # nosec B307: fixed expressions only, data is in a
print("" if v is None else (json.dumps(v) if isinstance(v,(dict,list)) else v))' "$@"; }

confirm() {
  [ "$YES" = 1 ] && return 0
  [ -t 0 ] || die "$1 Needs a yes: run in a terminal, or pass --yes."
  local a; read -r -p "$1 Type yes to go on: " a
  [ "$a" = yes ] || die "not confirmed. Nothing more was done; run again to continue."
}

# wait_until <what> <minutes> <seconds between> <command...>: run the command until it succeeds.
wait_until() {
  local what=$1 mins=$2 every=$3; shift 3
  local end=$((SECONDS + mins * 60))
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || die "$what: not done after $mins minutes. Run again to keep waiting."
    sleep "$every"
  done
}

# ---- Health checks (preflight): nothing changes until every check passes. Each prints ok, warn or FAIL;
# preflight lists every failure before it stops, so one run shows all there is to fix.
FAILS=0
ok()   { printf '   ok    %s\n' "$*"; }
warn() { printf '   warn  %s\n' "$*"; }
fail() { printf '   FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
health_done() { [ "$FAILS" = 0 ] || die "$FAILS health check(s) failed above. This step changed nothing; fix them and run it again."; }
# launch_check: the health checks again, right before servers are launched (test, cutover). The sources'
# apps, or the sources themselves, may be stopped by then (KI-144), so that only warns, and the services
# saved by preflight are kept.
LAUNCH=0
launch_check() { LAUNCH=1; note "Health checks before launching servers:"; health; }
# host_of <name> <hosts file>: "<address> <user>" from the line whose first word is exactly <name>.
# Returns 1 when no line has it, 2 when more than one does.
host_of() {
  local name host user _ found="" n=0
  while read -r name host user _ || [ -n "$name" ]; do
    if [ "$name" = "$1" ]; then found="$host $user"; n=$((n + 1)); fi
  done < "$2"
  [ "$n" -gt 0 ] || return 1
  [ "$n" = 1 ] || return 2
  echo "$found"
}
gb() { awk -v k="$1" 'BEGIN{printf "%.1f", k/1048576}'; }
sizes() { local m s; for m in "${MACHINES[@]}"; do IFS='|' read -r _ _ _ _ s <<<"$m"; echo "$s"; done | sort -u; }
# cpus_needed <file of "size vcpus" lines>: the vCPUs the planned servers add up to.
cpus_needed() { local m s t=0; for m in "${MACHINES[@]}"; do IFS='|' read -r _ _ _ _ s <<<"$m"
  t=$((t + $(awk -v s="$s" '$1==s{print $2; exit}' "$1"))); done; echo "$t"; }
check_cpus() {  # check_cpus <needed> <limit> <in use>
  local need=$1 limit=${2%.*} used=${3%.*} free; free=$((limit - used))
  if [ "$need" -le "$free" ]; then ok "vCPU quota: $need needed, $free free of $limit"
  else fail "vCPU quota: $need needed, only $free free of $limit in $REGION: ask for an increase first"; fi
}
# Source servers over SSH, each with a line in --hosts: reachable, system healthy, disk and memory to
# spare, and the target reachable. Windows is reached through its OpenSSH server (built into Windows
# Server 2019 and later) and checked with PowerShell. What runs on each is saved to
# handoff/preflight/<name>.services, to compare with the migrated server after cutover.
LINUX_CHECK='echo "state $(systemctl is-system-running 2>/dev/null || true)"
echo "rootkb $(df -Pk / | awk '\''NR==2{print $4}'\'')"
echo "tmpkb $(df -Pk /tmp | awk '\''NR==2{print $4}'\'')"
f=/tmp/.preflight-$$; printf "#!/bin/sh\n" > "$f"; chmod +x "$f"
"$f" 2>/dev/null && echo "tmpexec yes" || echo "tmpexec no"; rm -f "$f"
awk '\''/^MemAvailable:/{print "memkb " $2}'\'' /proc/meminfo
t=__TARGET__; if [ -n "$t" ]; then timeout 5 bash -c "</dev/tcp/${t%:*}/${t##*:}" 2>/dev/null && echo "net ok" || echo "net no"; fi
systemctl --failed --type=service --no-legend --plain 2>/dev/null | awk '\''{print "failed " $1}'\''
systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '\''{print "running " $1}'\'''
# One statement per line: PowerShell reads a script from standard input a line at a time.
WINDOWS_CHECK='$ErrorActionPreference = "SilentlyContinue"
$wu = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion"
if ((Test-Path "$wu\WindowsUpdate\Auto Update\RebootRequired") -or (Test-Path "$wu\Component Based Servicing\RebootPending")) { "state reboot-pending" } else { "state running" }
"rootkb " + [math]::Floor((Get-PSDrive (Split-Path -Qualifier ${env:ProgramFiles(x86)}).TrimEnd(":")).Free / 1KB)
"memkb " + (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory
$t = "__TARGET__"; if ($t) { $c = New-Object Net.Sockets.TcpClient; if ($c.ConnectAsync($t.Split(":")[0], [int]$t.Split(":")[1]).Wait(5000) -and $c.Connected) { "net ok" } else { "net no" }; $c.Close() }
Get-CimInstance Win32_Service | Where-Object { $_.StartMode -eq "Auto" -and $_.State -ne "Running" -and -not $_.DelayedAutoStart } | ForEach-Object { "failed " + $_.Name }
Get-Service | Where-Object Status -eq Running | ForEach-Object { "running " + $_.Name }'
# check_sources <GB free on / (Linux) or the Program Files (x86) drive (Windows)> <GB free on /tmp>
#               <MB of free memory> [host:port each source must reach]. 0 skips a size check.
check_sources() {
  local hosts; hosts="$(opt hosts)"
  if [ -z "$hosts" ]; then warn "no --hosts file: source servers were not checked"; return; fi
  [ -f "$hosts" ] || { fail "--hosts file $hosts does not exist"; return; }
  mkdir -p handoff/preflight
  local m n os at host user out st kb disk target="${4:-}" rc twice=0 stopped=fail
  [ "$LAUNCH" = 0 ] || stopped=warn
  for m in "${MACHINES[@]}"; do IFS='|' read -r n _ <<<"$m"
    rc=0; host_of "$n" "$hosts" >/dev/null || rc=$?
    [ "$rc" != 2 ] || { fail "$n: more than one line in $hosts, keep one"; twice=1; }
  done
  [ "$twice" = 0 ] || return 0
  for m in "${MACHINES[@]}"; do IFS='|' read -r n _ _ os _ <<<"$m"
    at="$(host_of "$n" "$hosts")" && read -r host user <<<"$at" || { warn "$n: no line in $hosts, not checked"; continue; }
    if [ "$os" = windows ]; then
      disk="the Program Files (x86) drive"
      out="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$user@$host" powershell -NoProfile -NonInteractive -Command - \
             2>/dev/null <<<"${WINDOWS_CHECK//__TARGET__/$target}" | tr -d '\r')" \
        || { "$stopped" "$n: can't sign in over SSH as $user@$host (Windows needs its OpenSSH server on)"; continue; }
    else
      disk="/"
      out="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$user@$host" bash -s 2>/dev/null <<<"${LINUX_CHECK//__TARGET__/$target}")" \
        || { "$stopped" "$n: can't sign in over SSH as $user@$host"; continue; }
    fi
    st="$(sed -n 's/^state //p' <<<"$out")"
    case "$st" in
      running) ok "$n: reachable, system $st" ;;
      reboot-pending) fail "$n: restart pending after updates: restart it, then run this again" ;;
      *) warn "$n: system is ${st:-unknown}: it may be migrated broken" ;;
    esac
    if grep -q '^failed ' <<<"$out"; then
      "$stopped" "$n: services not running that should be: $(sed -n 's/^failed //p' <<<"$out" | tr '\n' ' ')(start or disable them first)"; fi
    if [ "${1:-0}" -gt 0 ]; then
      kb="$(sed -n 's/^rootkb //p' <<<"$out")"
      if [ "${kb:-0}" -ge $(( $1 * 1048576 )) ]; then ok "$n: $(gb "$kb") GB free on $disk"
      else fail "$n: $(gb "${kb:-0}") GB free on $disk, the agent needs $1 GB"; fi
    fi
    if [ "$os" != windows ] && [ "${2:-0}" -gt 0 ]; then
      kb="$(sed -n 's/^tmpkb //p' <<<"$out")"
      [ "${kb:-0}" -ge $(( $2 * 1048576 )) ] || fail "$n: less than $2 GB free on /tmp, the agent needs it to install"
      grep -q '^tmpexec yes' <<<"$out" || fail "$n: /tmp is mounted noexec, the agent can't install from it"
    fi
    if [ "${3:-0}" -gt 0 ]; then
      kb="$(sed -n 's/^memkb //p' <<<"$out")"
      [ "${kb:-0}" -ge $(( $3 * 1024 )) ] || fail "$n: $(( ${kb:-0} / 1024 )) MB of free memory, the agent needs $3 MB"
    fi
    case "$(sed -n 's/^net //p' <<<"$out")" in
      ok) ok "$n: reaches $target" ;; no) fail "$n: can't reach $target (open outbound TCP ${target##*:})" ;; esac
    [ "$LAUNCH" = 0 ] || continue
    sed -n 's/^running //p' <<<"$out" > "handoff/preflight/$n.services"
    note "$n: $(wc -l < "handoff/preflight/$n.services" | tr -d ' ') running services saved to handoff/preflight/$n.services"
  done
}

# The network without the servers: the mover creates them (ADR 0111, 0118).
phase_network() {
  need "$TF" "the network"; need "$IACT" "writing the mover's input"
  "$TF" init -input=false >/dev/null
  # shellcheck disable=SC2046
  "$TF" plan -input=false -out=net.tfplan $(cat handoff/exclude.args)
  if "$TF" show -no-color net.tfplan | grep -E "must be replaced|will be destroyed"; then
    rm -f net.tfplan; die "the network plan above would replace or destroy something."
  fi
  confirm "The plan above builds the network, without the servers."
  "$TF" apply -input=false net.tfplan
  rm -f net.tfplan
  "$TF" output -json > outputs.json
  "$IACT" handoff . --outputs outputs.json
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes) YES=1 ;;
      --redo) REDO=1 ;;
      --list) LIST=1 ;;
      --help|-h) sed -n '/^# Usage:/,/^# through pipes/p' "$HERE/$(basename "${BASH_SOURCE[0]}")" | sed 's/^# \{0,1\}//'
                 printf '\nPhases, in order: %s\nOnly when named: %s\n\nSettings:\n%s\n' "${PHASES[*]}" "${EXTRA_PHASES[*]-}" "$SETTINGS"; exit 0 ;;
      --*=*) local k="${1%%=*}"; k="${k#--}"; printf -v "OPT_${k//-/_}" '%s' "${1#*=}" ;;
      --*) [ $# -ge 2 ] || die "$1 needs a value"; local k="${1#--}"; printf -v "OPT_${k//-/_}" '%s' "$2"; shift ;;
      *) WANT+=("$1") ;;
    esac
    shift
  done
  local p v checked=0
  for v in $(compgen -v OPT_ || true); do  # settings are kept for the next run (none is secret)
    p="${v#OPT_}"; p="${p//_/-}"; [ "$(sed -n "s/^opt:$p=//p" "$STATE" 2>/dev/null | tail -1)" = "${!v}" ] || echo "opt:$p=${!v}" >> "$STATE"
  done
  for p in "${WANT[@]+"${WANT[@]}"}"; do
    [[ " ${PHASES[*]} ${EXTRA_PHASES[*]-} " == *" $p "* ]] || die "no phase '$p' (phases: ${PHASES[*]} ${EXTRA_PHASES[*]-})"
  done
  if [ "$LIST" = 1 ]; then
    for p in "${PHASES[@]}" ${EXTRA_PHASES[@]+"${EXTRA_PHASES[@]}"}; do
      if known "phase:$p"; then echo "done  $p"; else echo "      $p"; fi
    done
    exit 0
  fi
  [ ${#WANT[@]} -gt 0 ] || WANT=("${PHASES[@]}")
  for p in "${WANT[@]}"; do
    if known "phase:$p" && [ "$REDO" = 0 ]; then log "$p: done before, skipped (--redo to run it again)"; continue; fi
    # Quota and the sources may have changed since preflight last passed: check once in every run,
    # before the first phase that builds on them.
    if [ "$checked" = 0 ] && [[ " ${CHECK_FIRST[*]} " == *" $p "* ]]; then
      log "preflight, needed before $p"; phase_preflight; remember "phase:preflight"; checked=1
    fi
    log "$p"
    "phase_${p//-/_}"
    [ "$p" != preflight ] || checked=1
    remember "phase:$p"
  done
  log "Done: ${WANT[*]}"
}
