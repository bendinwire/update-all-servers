#!/bin/zsh

update_linux() {
cat <<'EOF'
export LC_ALL=C LANGUAGE= LANG=C
# A fresh index can still name a .deb the mirror hasn't got yet (Beelink
# 2026-12-16: python3.12 ...ubuntu0.19 and xxd 404'd from security.ubuntu.com
# mid-publish; the next run was fine). On a fetch error, wait, refresh the
# index and try once more; only the final attempt's output is shown.
apt_du() {
    sudo apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" dist-upgrade >/tmp/apt-dist-upgrade.log 2>&1
}
sudo apt-get update &&
{
    if apt_du; then
        cat /tmp/apt-dist-upgrade.log
    elif grep -qE '^E: (Failed to fetch|Unable to fetch)' /tmp/apt-dist-upgrade.log; then
        echo "ℹ️  apt couldn't fetch some packages (mirror mid-publish?); refreshing the index and retrying in 60 s..."
        sleep 60
        sudo apt-get update >/dev/null 2>&1
        apt_du; apt_rc=$?
        cat /tmp/apt-dist-upgrade.log
        [ "$apt_rc" -eq 0 ]
    else
        cat /tmp/apt-dist-upgrade.log
        false
    fi
} &&
sudo apt-get -y autoremove &&
sudo apt-get clean

if command -v snap >/dev/null 2>&1; then
    sudo snap refresh || true
fi

if [ -d "$HOME/.oh-my-zsh" ]; then
    export DISABLE_UPDATE_PROMPT=true
    "$HOME/.oh-my-zsh/tools/upgrade.sh"
fi
EOF
}

restart_pm2_all() {
cat <<'EOF'
if command -v pm2 >/dev/null 2>&1; then
    pm2 restart all --update-env || true
    pm2 save || true
fi
EOF
}

update_ohmyzsh_linux() {
cat <<'EOF'
if [ -d "$HOME/.oh-my-zsh" ]; then
  echo ""
  echo "Updating Oh My Zsh..."
  export DISABLE_UPDATE_PROMPT=true
  "$HOME/.oh-my-zsh/tools/upgrade.sh" >/tmp/omz-update.log 2>&1 || {
    echo "############################################################"
    echo "# ⚠️ OH MY ZSH WARNING"
    echo "# Oh My Zsh update failed. See /tmp/omz-update.log"
    echo "############################################################"
  }
fi
EOF
}

warn_skip_os() {
  local name="$1"

cat <<EOF
echo ""
echo "############################################################"
echo "# ⚠️ ATTENTION REQUIRED"
echo "# Skipping $name OS packages because sudo requires a password."
echo "############################################################"
EOF
}
