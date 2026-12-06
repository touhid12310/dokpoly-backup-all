#!/bin/bash
# Installs (or updates) dokploy-backup on this server. Run as root, either from your PC with
# "Add server.bat", or on the server itself:
#   bash <(curl -fsSL https://raw.githubusercontent.com/touhid12310/dokpoly-backup-all/main/install.sh)
# It asks only what it cannot work out. Answers can also come from the environment:
#   DOKPLOY_BACKUP_NAME       this server's folder name in Google Drive
#   DOKPLOY_BACKUP_CODE_FILE  a file holding a connection code (deleted after use)
#   DOKPLOY_BACKUP_NOW        yes / no: run the first backup right away
set -euo pipefail

REPO_RAW=https://raw.githubusercontent.com/touhid12310/dokpoly-backup-all/main
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)
CODE_FILE=${DOKPLOY_BACKUP_CODE_FILE:-}
trap '[ -n "$CODE_FILE" ] && rm -f "$CODE_FILE"' EXIT   # the code opens the backups: never leave it lying around

ask()    { local a; read -rp "$1${2:+ [$2]}: " a < /dev/tty; echo "${a:-${2:-}}"; }
secret() { local a; read -rsp "$1: " a < /dev/tty; echo > /dev/tty; echo "$a"; }
step()   { echo; echo "== $*"; }

[ "$(id -u)" = 0 ] || { echo "Please run this as root."; exit 1; }
command -v docker >/dev/null || { echo "Docker is not installed here: this is made for Dokploy servers."; exit 1; }

step "1/5 rclone (the program that talks to Google Drive)"
if ! command -v rclone >/dev/null; then
  command -v unzip >/dev/null || { apt-get update -qq && apt-get install -y -qq unzip >/dev/null; }
  curl -fsSL https://rclone.org/install.sh | bash >/dev/null
fi
rclone version | head -1

step "2/5 dokploy-backup"
mkdir -p /opt/dokploy-backup
SRC=$(mktemp -d)
if [ -f "$DIR/dokploy-backup.sh" ]; then
  cp "$DIR"/dokploy-backup.sh "$DIR"/install.sh "$DIR"/README.md "$SRC"/
else
  for f in dokploy-backup.sh install.sh README.md; do curl -fsSL "$REPO_RAW/$f" -o "$SRC/$f"; done
fi
sed -i 's/\r$//' "$SRC"/*.sh   # in case Windows line endings slipped in
bash -n "$SRC/dokploy-backup.sh"
# install writes a new file instead of overwriting: a backup running right now keeps its old copy.
install -m 755 "$SRC/dokploy-backup.sh" "$SRC/install.sh" /opt/dokploy-backup/
install -m 644 "$SRC/README.md" /opt/dokploy-backup/
rm -rf "$SRC"
ln -sf /opt/dokploy-backup/dokploy-backup.sh /usr/local/bin/dokploy-backup
echo "installed in /opt/dokploy-backup, command: dokploy-backup"

step "3/5 settings"
NEW_CONF=false
if [ -f /etc/dokploy-backup.conf ]; then
  # shellcheck disable=SC1091
  . /etc/dokploy-backup.conf
  echo "keeping /etc/dokploy-backup.conf (SERVER_NAME=$SERVER_NAME)"
else
  SERVER_NAME=${DOKPLOY_BACKUP_NAME:-}
  until [[ $SERVER_NAME =~ ^[A-Za-z0-9._-]+$ ]]; do
    SERVER_NAME=$(ask "Name for this server in Google Drive (letters, digits, - _ .)" "$(hostname -s)")
  done
  cat > /etc/dokploy-backup.conf <<EOF
# dokploy-backup settings. Everything else is found automatically every night.
SERVER_NAME=$SERVER_NAME   # folder in Google Drive: dokploy-all-backups/$SERVER_NAME/
KEEP_DAYS=15   # days of database backups and of old file versions to keep
EXCLUDE=""     # names to skip, separated by spaces: app/service names, volume names, or host/<path>
EOF
  NEW_CONF=true
  echo "saved /etc/dokploy-backup.conf (SERVER_NAME=$SERVER_NAME)"
fi

step "4/5 Google Drive"
first_connect() {
  echo "Connecting Google Drive for the first time. You need the Client ID and Client secret of your"
  echo "Google OAuth \"Desktop app\" (README, \"First server only\")."
  echo "On your PC, open a terminal and run this, and keep it open while you sign in:"
  echo "    ssh -L 53682:127.0.0.1:53682 root@<this server's IP>"
  ask "Press Enter when it is open" >/dev/null
  local cid csec pw pw2
  cid=$(ask "Client ID"); csec=$(secret "Client secret (hidden)")
  echo "Open the link rclone prints in your PC's browser and allow access."
  rclone config create gdrive drive client_id="$cid" client_secret="$csec" scope=drive.file >/dev/null
  echo "Choose the backup encryption password and keep it in your password manager:"
  echo "without it nobody can open the backups."
  while :; do
    pw=$(secret "Encryption password (16+ characters, hidden)"); pw2=$(secret "Same password again")
    [ "$pw" = "$pw2" ] && [ ${#pw} -ge 16 ] && break
    echo "They differ, or it is shorter than 16 characters."
  done
  rclone config create gcrypt crypt remote=gdrive:dokploy-all-backups password="$pw" \
    filename_encryption=off directory_name_encryption=false --obscure >/dev/null
}
if rclone listremotes | grep -qx 'gcrypt:'; then
  echo "already connected"
else
  rclone config delete gdrive >/dev/null 2>&1 || true   # a half-finished earlier attempt
  CODE=
  if [ -n "$CODE_FILE" ] && [ -s "$CODE_FILE" ]; then
    CODE=$(tr -d '[:space:]' < "$CODE_FILE")
  else
    echo "If another server already backs up to your Google Drive, run this there:"
    echo "    dokploy-backup connection-code"
    echo "and paste the code here (it stays hidden). Connecting Google Drive for the very first time? Just press Enter."
    CODE=$(secret "Connection code")
  fi
  mkdir -p /root/.config/rclone && chmod 700 /root/.config/rclone
  if [ -n "$CODE" ]; then
    CONF_TEXT=$(echo "$CODE" | base64 -d 2>/dev/null | gunzip 2>/dev/null || true)
    grep -q '^\[gdrive\]' <<< "$CONF_TEXT" && grep -q '^\[gcrypt\]' <<< "$CONF_TEXT" \
      || { echo "That connection code is not valid. Copy it again, all of it."; exit 1; }
    (umask 077; printf '%s\n' "$CONF_TEXT" >> /root/.config/rclone/rclone.conf)
  else
    first_connect
  fi
  chmod 600 /root/.config/rclone/rclone.conf
  echo "connect test" | rclone rcat "gcrypt:.connect-test-$SERVER_NAME"
  rclone deletefile --drive-use-trash=false "gcrypt:.connect-test-$SERVER_NAME"
  echo "connected: backups go to Google Drive, folder dokploy-all-backups/$SERVER_NAME/"
fi
if $NEW_CONF && rclone lsf --dirs-only gcrypt: 2>/dev/null | grep -qx "$SERVER_NAME/"; then
  echo "Google Drive already has backups called \"$SERVER_NAME\"."
  if [[ ! $(ask "Is this the same server, installed again? (y/N)" n) =~ ^[Yy] ]]; then
    rm -f /etc/dokploy-backup.conf
    echo "Run the installer again and pick another name, so two servers never mix their backups."
    exit 1
  fi
fi

step "5/5 nightly schedule"
if ! command -v cron >/dev/null && ! command -v crond >/dev/null; then
  apt-get update -qq && apt-get install -y -qq cron >/dev/null
fi
cat > /etc/cron.d/dokploy-backup <<'EOF'
# dokploy-backup: nightly backup to Google Drive at 21:30 UTC. https://github.com/touhid12310/dokpoly-backup-all
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
30 21 * * * root /usr/local/bin/dokploy-backup >> /var/log/dokploy-backup.log 2>&1
EOF
systemctl reload cron 2>/dev/null || systemctl restart cron 2>/dev/null || service cron reload 2>/dev/null || true
echo "every night at 21:30 UTC"

echo
dokploy-backup list
echo
NOW=${DOKPLOY_BACKUP_NOW:-}
[ -n "$NOW" ] || NOW=$(ask "Run the first backup now? (Y/n)" y)
if [[ $NOW =~ ^[Yy] ]]; then
  nohup dokploy-backup >> /var/log/dokploy-backup.log 2>&1 &
  echo "First backup started in the background. Watch it with:  tail -f /var/log/dokploy-backup.log"
fi
cat <<'EOF'

Done. Useful commands on this server:
  dokploy-backup status    recent runs and the backup days in Google Drive
  dokploy-backup list      what gets backed up (found automatically every night)
  dokploy-backup           back up now
Every backup day in Google Drive has a RESTORE.md with the exact restore commands.
EOF
