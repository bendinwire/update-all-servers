#!/bin/zsh

set -e

# Ensure full PATH for cron environments
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
export HOME="${HOME:-/Users/tornado}"

SCRIPT_DIR="${0:A:h}"
LIB_DIR="$SCRIPT_DIR/update-lib"

if [[ ! -f "$SCRIPT_DIR/config.zsh" ]]; then
  echo "❌ Missing config.zsh — copy config.zsh.example and fill in your values."
  exit 1
fi

source "$SCRIPT_DIR/config.zsh"
source "$LIB_DIR/common.zsh"
source "$LIB_DIR/mac.zsh"
source "$LIB_DIR/linux.zsh"
source "$LIB_DIR/docker.zsh"
source "$LIB_DIR/proxmox.zsh"

UPDATE_ALL=false
[[ "$1" == "--all" || "$1" == "-y" || "$1" == "--yes" ]] && UPDATE_ALL=true

# ~/Library/Logs, not ~/logs: keeps the home folder clean, and Console.app finds it.
LOG_FILE="$HOME/Library/Logs/update_all_servers.log"
mkdir -p "${LOG_FILE:h}"
RUN_LOG=$(mktemp -t update-run)

# Capture all output to RUN_LOG while still printing to terminal
exec > >(tee "$RUN_LOG") 2>&1

typeset -A HOSTS
typeset -A COMMANDS

HOSTS=(
  "Mac Mini"       "$HOST_MACMINI"
  "JF Mac Mini"    "$HOST_JFMACMINI"
  "MBP"            "$HOST_MBP"
  "MBA13"          "$HOST_MBA13"
  "MBA15"          "$HOST_MBA15"
  "Elsa MBA"       "$HOST_ELSAMBA"
  "iMac Pro"       "$HOST_IMACPRO"

  "Local Proxmox"  "$HOST_PROXMOX"

  "TLB Docker"     "$HOST_TLB"
  "Beelink Plex"   "$HOST_BEELINK"

  "QTPi"           "$HOST_QTPI"
  "PoolPi"         "$HOST_POOLPI"
  "ChickenPi"      "$HOST_CHICKENPI"
  "GatePi"         "$HOST_GATEPI"
)

COMMANDS=(
  "Mac Mini"       "$(update_mac)"
  "JF Mac Mini"    "$(update_mac)"
  "MBP"            "$(update_mac)"
  "MBA13"          "$(update_mac)"
  "MBA15"          "$(update_mac)"
  "Elsa MBA"       "$(update_mac)"
  "iMac Pro"       "$(update_mac)"

  "Local Proxmox"  "$(update_proxmox)"

  "TLB Docker"     "$(update_linux)
$(update_docker_host)
$(update_ohmyzsh_linux)"

  "Beelink Plex"   "$(update_linux)
$(update_docker_host)
$(update_ohmyzsh_linux)"

  "QTPi"           "$(update_linux)
$(update_ohmyzsh_linux)"

  "PoolPi"         "$(update_linux)
$(update_ohmyzsh_linux)
$(update_docker_host)"

  "ChickenPi"      "$(update_linux)
$(update_ohmyzsh_linux)
$(restart_pm2_all "ChickenPi")"

  "GatePi"         "$(update_linux)
$(update_ohmyzsh_linux)
$(restart_pm2_all "GatePi")"
)

ORDER=(
  "Mac Mini"
  "JF Mac Mini"
  "MBP"
  "MBA13"
  "MBA15"
  "Elsa MBA"
  "iMac Pro"
  "Local Proxmox"
  "TLB Docker"
  "Beelink Plex"
  "QTPi"
  "PoolPi"
  "ChickenPi"
  "GatePi"
)

typeset -a ISSUE_SUMMARY
OK_N=0; WARN_N=0; FAIL_N=0; ASLEEP_N=0; SKIP_N=0

for name in "${ORDER[@]}"; do
  host="${HOSTS[$name]}"
  cmd="${COMMANDS[$name]}"

  if $UPDATE_ALL; then
    echo ""
    echo "============================================================"
    echo " AUTO UPDATING: $name"
    echo "============================================================"
  else
    echo ""
    echo $'\e[1;44;97m============================================================\e[0m'
    echo $'\e[1;44;97m UPDATE TARGET: '"$name"$' \e[0m'
    echo $'\e[1;44;97m============================================================\e[0m'

    read "answer?Do you want to update $name? (Y/n): "
    [[ -z "$answer" ]] && answer="y"

    if [[ ! "$answer" =~ '^[Yy]' ]]; then
      echo "⏭️  Skipped $name."
      ISSUE_SUMMARY+=("⏭️  $name — skipped")
      SKIP_N=$((SKIP_N+1))
      continue
    fi
  fi

  echo ""
  echo "🔄 Connecting to $host..."

  TMPLOG=$(mktemp -t update-host)

  run_ssh_timed "$SSH_COMMAND_TIMEOUT" "$host" "$cmd" 2>&1 | tee "$TMPLOG"
  ssh_ok=${pipestatus[1]}

  host_failed=false
  if [[ $ssh_ok -eq 0 ]]; then
    echo "✅ Finished updating $name"
    check_disk_usage "$host" 2>&1 | tee -a "$TMPLOG"
  elif grep -qiE 'operation timed out|connection timed out|could not resolve hostname|no route to host|connection refused|host is down|network is unreachable' "$TMPLOG"; then
    # Host simply isn't reachable — almost always a laptop asleep or a
    # machine powered off. Not a script failure; report it softly.
    echo "💤 $name unreachable (asleep or powered off)"
    ISSUE_SUMMARY+=("💤  $name — unreachable (asleep/off)")
    ASLEEP_N=$((ASLEEP_N+1))
    rm -f "$TMPLOG"
    continue
  elif [[ $ssh_ok -eq 255 ]] && grep -qE '^Timeout, server .* not responding' "$TMPLOG"; then
    # Connected, then the host stopped answering keepalives: it went to
    # sleep (or lost the network) mid-run. Typically a sleeping Mac that
    # answered in a dark wake. Not a script failure.
    echo "💤 $name went to sleep mid-run (stopped responding)"
    ISSUE_SUMMARY+=("💤  $name — went to sleep mid-run")
    ASLEEP_N=$((ASLEEP_N+1))
    rm -f "$TMPLOG"
    continue
  else
    big_error "Failed updating $name ($host)"
    host_failed=true
  fi

  # Boil this host's output down to ONE summary line listing its problems.
  # Flagged lines are cleaned of banner "#" / emoji prefixes, banner titles
  # ("OH MY ZSH WARNING", "ERROR") are dropped, and repeats are collapsed.
  host_issues=()
  disk_level="" disk_free="" disk_used=""
  while IFS= read -r line; do
    if [[ "$line" == *"CRITICAL STORAGE"* ]]; then
      disk_level=critical
    elif [[ "$line" == *"STORAGE WARNING"* ]]; then
      [[ -n $disk_level ]] || disk_level=low
    elif [[ -n $disk_level && "$line" =~ 'FREE: +([^ ]+)' ]]; then
      disk_free=$match[1]
    elif [[ -n $disk_level && "$line" =~ 'USED: +([^ ]+)' ]]; then
      disk_used=$match[1]
    elif [[ "$line" =~ '\* Label: (.*Command Line Tools.*)' ]]; then
      host_issues+=("CLT update available: $match[1]")
    elif [[ "$line" == *"Command Line Tools"* ]]; then
      :   # the "Title:" line of the same softwareupdate item
    elif [[ "$line" =~ '(⚠️|🚨| failed|Failed)' ]]; then
      clean=$(print -r -- "$line" | sed -E 's/^[#[:space:]]*//; s/^(⚠️|🚨)+[[:space:]]*//; s/[[:space:]]+$//')
      [[ -z "$clean" || "$clean" =~ '^[A-Z ]*(WARNING|ERROR)$' ]] && continue
      (( ${host_issues[(Ie)$clean]} )) || host_issues+=("$clean")
    fi
  done < <(sed $'s/\e\\[[0-9;]*m//g' "$TMPLOG")

  if [[ -n $disk_level ]]; then
    disk="low disk: ${disk_free:-?} free, ${disk_used:-?} used"
    [[ $disk_level == critical ]] && disk="CRITICAL disk: ${disk_free:-?} free, ${disk_used:-?} used"
    host_issues=("$disk" "${host_issues[@]}")
  fi

  if $host_failed; then
    if [[ $ssh_ok -eq 124 ]]; then
      host_issues=("timed out after $((SSH_COMMAND_TIMEOUT/60)) min" "${host_issues[@]}")
    elif [[ ${#host_issues[@]} -eq 0 ]]; then
      last=$(grep -v '^[[:space:]]*$' "$TMPLOG" | tail -1 | cut -c1-120)
      host_issues=("exit $ssh_ok: ${last:-no output}")
    fi
    ISSUE_SUMMARY+=("🚨  $name — update failed: ${(j:; :)host_issues}")
    FAIL_N=$((FAIL_N+1))
  elif [[ ${#host_issues[@]} -gt 0 ]]; then
    ISSUE_SUMMARY+=("⚠️  $name — ${(j:; :)host_issues}")
    WARN_N=$((WARN_N+1))
  else
    OK_N=$((OK_N+1))
  fi
  rm -f "$TMPLOG"
done

echo
echo "🎉 All updates complete."

# Build summary block: a tally line, then one line per host with a problem.
TALLY="$OK_N OK"
(( FAIL_N ))   && TALLY+=" · $FAIL_N failed"
(( WARN_N ))   && TALLY+=" · $WARN_N with problems"
(( ASLEEP_N )) && TALLY+=" · $ASLEEP_N asleep/off"
(( SKIP_N ))   && TALLY+=" · $SKIP_N skipped"

SUMMARY_LINES=()
SUMMARY_LINES+=("🗓  $(date '+%a %b %d %Y, %I:%M %p') — $TALLY")
SUMMARY_LINES+=("")
if [[ ${#ISSUE_SUMMARY[@]} -eq 0 ]]; then
  SUMMARY_LINES+=("✅  All hosts updated cleanly.")
else
  # Failures first, then problems, then asleep/skipped.
  for prefix in "🚨" "⚠️" "💤" "⏭️"; do
    for line in "${ISSUE_SUMMARY[@]}"; do
      [[ "$line" == "$prefix"* ]] && SUMMARY_LINES+=("$line")
    done
  done
fi

# Email subject says at a glance whether anything needs attention.
if (( FAIL_N + WARN_N )); then
  SUBJ_STATUS="$((FAIL_N + WARN_N)) need attention"
elif (( ASLEEP_N + SKIP_N )); then
  SUBJ_STATUS="OK ($((ASLEEP_N + SKIP_N)) not reached)"
else
  SUBJ_STATUS="all OK"
fi

# Print summary to terminal
echo ""
for line in "${SUMMARY_LINES[@]}"; do echo "$line"; done

# Write to log file: summary first, then full run output
# Plain-text copy of this run (colour codes stripped) for the log and the email.
RUN_TXT=$(mktemp -t update-run-txt)
sed $'s/\e\\[[0-9;]*m//g' "$RUN_LOG" > "$RUN_TXT"

ENTRY=$(mktemp -t update-entry)
{
  for line in "${SUMMARY_LINES[@]}"; do echo "$line"; done
  echo ""
  echo "--- FULL OUTPUT ---"
  echo ""
  cat "$RUN_TXT"
  echo ""
} > "$ENTRY"

# Prepend this run's entry to the top of the log file
if [[ -f "$LOG_FILE" ]]; then
  cat "$ENTRY" "$LOG_FILE" > /tmp/update-combined.log
  mv /tmp/update-combined.log "$LOG_FILE"
else
  mv "$ENTRY" "$LOG_FILE"
fi
rm -f "$ENTRY" "$RUN_LOG"

# Send email on --all runs: the short summary is the body, this run's full
# output rides along as a text attachment.
if $UPDATE_ALL; then
  BOUNDARY="update-report-$$-$RANDOM"
  ATTACH_NAME="update-log-$(date '+%Y-%m-%d-%H%M').txt"

  {
    echo "Subject: 🖥️ Fleet updates $(date '+%a %b %d %I:%M %p') — $SUBJ_STATUS"
    echo "To: $EMAIL_TO"
    echo "From: $EMAIL_FROM"
    echo "MIME-Version: 1.0"
    echo "Content-Type: multipart/mixed; boundary=\"$BOUNDARY\""
    echo ""
    echo "--$BOUNDARY"
    echo "Content-Type: text/plain; charset=UTF-8"
    echo "Content-Transfer-Encoding: 8bit"
    echo ""
    for line in "${SUMMARY_LINES[@]}"; do echo "$line"; done
    echo ""
    echo "Full output attached. History: $LOG_FILE"
    echo ""
    echo "--$BOUNDARY"
    echo "Content-Type: text/plain; charset=UTF-8; name=\"$ATTACH_NAME\""
    echo "Content-Disposition: attachment; filename=\"$ATTACH_NAME\""
    echo "Content-Transfer-Encoding: base64"
    echo ""
    base64 < "$RUN_TXT" | fold -w 76
    echo ""
    echo "--$BOUNDARY--"
  } | /opt/homebrew/bin/msmtp "$EMAIL_TO" 2>&1 && echo "📧 Summary emailed." || echo "⚠️  Email failed."
fi
rm -f "$RUN_TXT"
