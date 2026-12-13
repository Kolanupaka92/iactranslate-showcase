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
  local p v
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
    log "$p"
    "phase_${p//-/_}"
    remember "phase:$p"
  done
  log "Done: ${WANT[*]}"
}
