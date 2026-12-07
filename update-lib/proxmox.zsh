# proxmox.zsh
# Proxmox update functions:
#   update_proxmox

#!/bin/zsh

update_proxmox() {
cat <<'EOF'
export LC_ALL=C LANGUAGE= LANG=C

apt-get update &&
apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" dist-upgrade &&
apt-get -y autoremove &&
apt-get clean

echo ""
echo "Updating LXCs..."

for CTID in $(pct list | awk 'NR>1 {print $1}')
do
    STATUS=$(pct status $CTID | awk '{print $2}')

    if [ "$STATUS" = "running" ]; then
        echo "Updating CT $CTID"

        pct exec $CTID -- bash -c '
            export LC_ALL=C LANGUAGE= LANG=C
            apt-get update &&
            apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" dist-upgrade &&
            apt-get -y autoremove &&
            apt-get clean

            # Pull any Docker Compose stacks running in this CT
            for DIR in $(find /opt /root /home -maxdepth 4 -name "docker-compose.yml" -o -name "compose.yml" 2>/dev/null | xargs -I{} dirname {} | sort -u); do
                echo "🐳 Pulling Docker stack in $DIR"
                cd "$DIR" && docker compose pull && docker compose up -d --remove-orphans || true
            done
        '
    fi
done

echo ""
echo "Updating VMs..."

# qm guest exec prints JSON and exits 0 even when the guest command fails, so
# unpack it: print stdout, stderr (minus PowerShell's CLIXML progress noise),
# and report a non-zero exit or a command that outlived the timeout (it keeps
# running inside the guest; the next run picks up whatever is left).
guest_run() {
    local vmid="$1" timeout="$2" label="$3"; shift 3
    qm guest exec "$vmid" --timeout "$timeout" -- "$@" 2>&1 |
    GR_VMID="$vmid" GR_TIMEOUT="$timeout" GR_LABEL="$label" perl -MJSON -0777 -ne '
        my ($vmid, $timeout, $label) = @ENV{qw(GR_VMID GR_TIMEOUT GR_LABEL)};
        my $j = eval { decode_json($_) };
        if (!$j) { s/\s+$//; print "⚠️  VM $vmid: $label: guest agent error: $_\n"; exit }
        if (!$j->{exited}) {
            print "ℹ️  VM $vmid: $label still running after ${timeout}s (continues in the guest)\n"; exit
        }
        my $out = $j->{"out-data"} // ""; $out =~ s/\r//g; print $out;
        my $err = $j->{"err-data"} // "";
        if ($err =~ /^#< CLIXML/) {
            my @e = ($err =~ m{<S S="Error">(.*?)</S>}g);
            $err = join "", map { s/_x000D_//g; s/_x000A_/\n/g; $_ } @e;
        }
        $err =~ s/\r//g; print $err if $err =~ /\S/;
        print "⚠️  VM $vmid: $label failed (exit $j->{exitcode})\n" if $j->{exitcode};
    '
}

# Windows Update through the built-in Windows Update Agent COM API (no modules
# to install). Runs as SYSTEM via the guest agent. Never reboots: it reports
# when a reboot is needed.
WIN_PS=$(cat <<'PSEOF'
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
try {
  $s = New-Object -ComObject Microsoft.Update.Session
  $s.ClientApplicationID = "update_all_servers"
  $found = $s.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0").Updates
  $todo = New-Object -ComObject Microsoft.Update.UpdateColl
  foreach ($u in $found) {
    if (-not $u.EulaAccepted) { $u.AcceptEula() }
    if ($u.InstallationBehavior.CanRequestUserInput) { "Skipping (needs user input): " + $u.Title; continue }
    [void]$todo.Add($u)
  }
  if ($todo.Count -eq 0) { "Windows Update: nothing to install" }
  else {
    "Windows Update: installing " + $todo.Count + " update(s)"
    $d = $s.CreateUpdateDownloader(); $d.Updates = $todo; [void]$d.Download()
    $i = $s.CreateUpdateInstaller(); $i.Updates = $todo; $res = $i.Install()
    for ($n = 0; $n -lt $todo.Count; $n++) {
      $rc = $res.GetUpdateResult($n).ResultCode
      $t = $todo.Item($n).Title
      if ($rc -eq 2) { "  installed: $t" }
      elseif ($rc -eq 3) { "  installed, but part of it failed: $t" }
      else { "Windows Update failed (result $rc): $t" }
    }
  }
  if ((New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired) {
    "REBOOT_NEEDED"
  }
} catch { "Windows Update failed: " + $_.Exception.Message }
PSEOF
)
WIN_PS_ENC=$(printf '%s' "$WIN_PS" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)

qm list | awk 'NR>1 {print $1 "|" $2 "|" $3}' |
while IFS="|" read VMID NAME STATUS
do
    [ "$STATUS" != "running" ] && continue

    # Pick the update method from what the guest agent says the OS is.
    OSID=$(qm guest cmd "$VMID" get-osinfo 2>/dev/null |
           perl -MJSON -0777 -ne 'my $j = eval { decode_json($_) }; print $j ? ($j->{id} // "") : ""')

    case "$OSID:$NAME" in
        haos:*|*:*homeassistant*|*:*haos*|*:*hass*)
            echo "Skipping HA VM $VMID"
        ;;
        mswindows:*)
            echo "Updating Windows VM $VMID ($NAME)"
            guest_run "$VMID" 600 "Windows Update" \
                powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$WIN_PS_ENC" |
                sed "s/^REBOOT_NEEDED\$/⚠️  VM $VMID ($NAME) needs a reboot to finish Windows updates/"
        ;;
        :*)
            echo "⚠️  Guest agent not responding on VM $VMID ($NAME)"
        ;;
        *)
            echo "Updating VM $VMID ($NAME, $OSID)"
            guest_run "$VMID" 600 "apt upgrade" sh -c '
                command -v apt-get >/dev/null || { echo "⚠️  no apt-get in this guest ('"$OSID"'); add its update command to proxmox.zsh"; exit 0; }
                export LC_ALL=C LANGUAGE= LANG=C DEBIAN_FRONTEND=noninteractive
                apt-get update &&
                apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" dist-upgrade &&
                apt-get -y autoremove &&
                apt-get clean
            '
        ;;
    esac
done

EOF
}