#!/bin/bash
# dokploy-backup: nightly backup of a Dokploy server to Google Drive, with no setup per project.
# Every run finds the database containers and the apps' files on this server by itself.
#
#   dokploy-backup                  back up now (cron runs this every night)
#   dokploy-backup list             show what would be backed up; uploads nothing
#   dokploy-backup status           recent runs, and the backup days in Google Drive
#   dokploy-backup connection-code  print this server's Google Drive connection, for another server's installer
#   dokploy-backup update           install the latest version from GitHub
#
# Settings: /etc/dokploy-backup.conf. Google Drive: rclone remote "gcrypt:" (encrypted).
# https://github.com/touhid12310/dokpoly-backup-all
set -uo pipefail   # no -e: one failing item must not stop the others; failures are counted

REPO_RAW=https://raw.githubusercontent.com/touhid12310/dokpoly-backup-all/main
CONF=${DOKPLOY_BACKUP_CONF:-/etc/dokploy-backup.conf}
LOG=/var/log/dokploy-backup.log
RC=(--drive-use-trash=false --drive-chunk-size 64M)   # removed backups would otherwise fill the Drive trash

log()  { echo "$(date -u +%FT%TZ) $*"; }
fail() { log "FAILED: $*"; FAILED=$((FAILED + 1)); }
skip() { [[ " $EXCLUDE " == *" $1 "* ]]; }
up()   { rclone rcat "${RC[@]}" "$DEST/$1"; }
g()    { printf '%s\n' "$*" >> "$GUIDE"; }   # a line of today's restore guide

load_conf() {
  [ -r "$CONF" ] || { echo "$CONF is missing: run the installer first."; exit 1; }
  # shellcheck disable=SC1090
  . "$CONF"
  : "${SERVER_NAME:?SERVER_NAME is not set in $CONF}"
  KEEP_DAYS=${KEEP_DAYS:-15}
  EXCLUDE=${EXCLUDE:-}
  REMOTE="gcrypt:$SERVER_NAME"
  DAY=$(date -u +%Y-%m-%d)
  DEST="$REMOTE/$DAY"
  FAILED=0
}

# postgres | mysql | mongo | nothing, from a container's image name.
db_kind() {
  local img=${1%%@*}; img=${img##*/}; img=${img%%:*}
  case $img in
    postgres|postgresql|postgis|timescaledb|timescaledb-ha|pgvector) echo postgres ;;
    mysql|mariadb|percona|percona-server|mysql-server) echo mysql ;;
    mongo|mongodb|mongodb-community-server) echo mongo ;;
  esac
}

# Reads a container's labels into: SVC (swarm service), PROJ/SRV (compose), NAME, IMG, ID.
inspect() {
  IFS='|' read -r SVC PROJ SRV NAME IMG < <(docker inspect -f \
    '{{index .Config.Labels "com.docker.swarm.service.name"}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{.Name}}|{{.Config.Image}}' "$1")
  SVC=${SVC//<no value>/}; PROJ=${PROJ//<no value>/}; SRV=${SRV//<no value>/}; NAME=${NAME#/}; ID=$1
}
# A name that survives redeploys: the swarm service, or compose project-service, or the container name.
stable_name() {
  local n
  if [ -n "$SVC" ]; then n=$SVC; elif [ -n "$PROJ" ]; then n="$PROJ-$SRV"; else n=$NAME; fi
  echo "${n//[^A-Za-z0-9._-]/_}"
}
# Shell text that finds this container again after a redeploy, for the restore guide.
find_cmd() {
  if [ -n "$SVC" ]; then echo "\$(docker ps -qf label=com.docker.swarm.service.name=$SVC)"
  elif [ -n "$PROJ" ]; then echo "\$(docker ps -qf label=com.docker.compose.project=$PROJ -f label=com.docker.compose.service=$SRV)"
  else echo "$NAME"; fi
}
mounts() { docker inspect -f '{{range .Mounts}}{{.Type}}|{{.Name}}|{{.Source}}|{{.Destination}}{{println}}{{end}}' "$1"; }

# --- databases ---------------------------------------------------------------------------------

# Runs a command in a Postgres container with the container's own password, if it has one.
# No -i: inside a `while read` loop it would swallow the loop's input.
pgx() { local c=$1; shift; docker exec "$c" sh -c 'PGPASSWORD="${POSTGRES_PASSWORD:-}" exec "$@"' sh "$@"; }

backup_postgres() {   # container stable-name find-cmd
  local c=$1 n=$2 f=$3 u dbs db
  # The first superuser of POSTGRES_USER, supabase_admin (Supabase) and postgres.
  u=$(docker exec "$c" sh -c 'for u in "${POSTGRES_USER:-}" supabase_admin postgres; do [ -n "$u" ] || continue
        [ "$(PGPASSWORD="${POSTGRES_PASSWORD:-}" psql -U "$u" -d postgres -Atc "select rolsuper from pg_roles where rolname = current_user" 2>/dev/null)" = t ] && { echo "$u"; exit 0; }
      done; exit 1') || { fail "$n: no Postgres superuser found"; return; }
  dbs=$(pgx "$c" psql -U "$u" -d postgres -Atc "select datname from pg_database where not datistemplate and datallowconn order by 1") \
    || { fail "$n: could not list databases"; return; }
  if $LIST_ONLY; then echo "  database  postgres  $n: $(echo $dbs)"; return; fi
  g "### $n (Postgres)"
  g "Container: \`C=$f\`  (redeploy the app in Dokploy first if it is gone)"
  g '```'
  if pgx "$c" pg_dumpall -U "$u" --globals-only | gzip | up "databases/$n/globals.sql.gz"; then
    g "rclone cat $DEST/databases/$n/globals.sql.gz | gunzip | docker exec -i \$C psql -U $u -d postgres   # roles; \"already exists\" is fine"
  else fail "$n: roles"; fi
  while read -r db; do
    [ -n "$db" ] || continue
    if pgx "$c" pg_dump -U "$u" -d "$db" -Fc | up "databases/$n/$db.dump"; then
      if [ "$db" = postgres ]; then
        g "rclone cat $DEST/databases/$n/$db.dump | docker exec -i \$C pg_restore -U $u -d postgres --clean --if-exists"
      else
        g "rclone cat $DEST/databases/$n/$db.dump | docker exec -i \$C pg_restore -U $u -d postgres --create --clean --if-exists"
      fi
      log "database $n/$db"
    else fail "$n/$db"; fi
  done <<< "$dbs"
  g '```'
}

# Shell run inside a MySQL/MariaDB container: root if it has the root password, else the app user.
# One line: the restore guide prints it as is.
MY_LOGIN='P="${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"; U=root; DBS=--all-databases; if [ -z "$P" ]; then U="${MARIADB_USER:-${MYSQL_USER:-}}"; P="${MARIADB_PASSWORD:-${MYSQL_PASSWORD:-}}"; DBS="--databases ${MARIADB_DATABASE:-${MYSQL_DATABASE:-}}"; fi; export MYSQL_PWD="$P";'

backup_mysql() {
  local c=$1 n=$2 f=$3
  if $LIST_ONLY; then echo "  database  mysql     $n: all databases"; return; fi
  # --no-tablespaces: an app user without the PROCESS privilege could not dump otherwise.
  if docker exec "$c" sh -c "$MY_LOGIN"' D=$(command -v mariadb-dump || command -v mysqldump) || exit 1
      [ "$U" = root ] && DBS="$DBS --routines --events"
      exec "$D" -u"$U" $DBS --single-transaction --triggers --hex-blob --no-tablespaces' \
      | gzip | up "databases/$n/all.sql.gz"; then
    log "database $n"
    g "### $n (MySQL / MariaDB)"
    g "Container: \`C=$f\`  (redeploy the app in Dokploy first if it is gone)"
    g '```'
    g "rclone cat $DEST/databases/$n/all.sql.gz | gunzip | docker exec -i \$C sh -c '$MY_LOGIN exec \$(command -v mariadb || command -v mysql) -u\"\$U\"'"
    g '```'
  else fail "$n: mysql dump"; fi
}

backup_mongo() {
  local c=$1 n=$2 f=$3
  if $LIST_ONLY; then echo "  database  mongo     $n: all databases"; return; fi
  local auth='${MONGO_INITDB_ROOT_USERNAME:+--username=$MONGO_INITDB_ROOT_USERNAME --password=$MONGO_INITDB_ROOT_PASSWORD --authenticationDatabase=admin}'
  if docker exec "$c" sh -c "exec mongodump --archive --gzip --quiet $auth" | up "databases/$n/all.archive.gz"; then
    log "database $n"
    g "### $n (MongoDB)"
    g "Container: \`C=$f\`  (redeploy the app in Dokploy first if it is gone)"
    g '```'
    g "rclone cat $DEST/databases/$n/all.archive.gz | docker exec -i \$C sh -c 'exec mongorestore --archive --gzip --drop $auth'"
    g '```'
  else fail "$n: mongo dump"; fi
}

declare -A DB_DATA=()   # host paths / volumes holding a running database's raw files: the dumps cover them

backup_databases() {
  local c kind n type vname src dst
  for c in $(docker ps -q); do
    inspect "$c"
    kind=$(db_kind "$IMG"); [ -n "$kind" ] || continue
    n=$(stable_name)
    if skip "$n"; then log "skip database $n (EXCLUDE)"; continue; fi
    while IFS='|' read -r type vname src dst; do
      case $dst in /var/lib/postgresql*|/var/lib/mysql*|/data/db*|/data/configdb*|/bitnami/*)
        DB_DATA[$src]=1; [ -n "$vname" ] && DB_DATA["vol:$vname"]=1 ;;
      esac
    done < <(mounts "$c")
    "backup_$kind" "$c" "$n" "$(find_cmd)"
  done
}

# Swarm secrets (Dokploy keeps its own in /run/secrets): they decrypt settings stored in its database.
backup_secrets() {
  local s c
  for s in $(docker service ls -q 2>/dev/null); do
    [ "$(docker service inspect -f '{{len .Spec.TaskTemplate.ContainerSpec.Secrets}}' "$s")" -gt 0 ] || continue
    local name; name=$(docker service inspect -f '{{.Spec.Name}}' "$s")
    c=$(docker ps -qf "label=com.docker.swarm.service.name=$name" | head -1); [ -n "$c" ] || continue
    if $LIST_ONLY; then echo "  secrets   swarm     $name"; continue; fi
    if docker exec "$c" tar -C /run/secrets -czf - . | up "secrets/$name.tar.gz"; then
      log "secrets $name"
      g "- Secrets of swarm service \`$name\`: \`$DEST/secrets/$name.tar.gz\` (the files of /run/secrets)"
    else fail "secrets $name"; fi
  done
}

# --- files -------------------------------------------------------------------------------------

declare -A MIRRORS=()   # Drive key -> host directory
declare -A SKIPPED_CACHE=()

find_files() {
  local c n type vname src dst
  [ -d /etc/dokploy ] && ! skip host/etc/dokploy && MIRRORS[host/etc/dokploy]=/etc/dokploy
  for c in $(docker ps -aq); do
    inspect "$c"; n=$(stable_name)
    skip "$n" && continue
    while IFS='|' read -r type vname src dst; do
      [ -n "$src" ] && [ -z "${DB_DATA[$src]:-}" ] || continue
      case $type in
        volume)
          # A cache (deno-cache, npm_cache, ...) rebuilds itself, and thousands of small files
          # upload slowly: Google Drive takes only a few new files a second.
          if [[ $vname =~ (^|[-_.])cache([-_.]|$) ]]; then SKIPPED_CACHE[$vname]=1; continue; fi
          [ -z "${DB_DATA["vol:$vname"]:-}" ] && ! skip "$vname" && MIRRORS["volumes/$vname"]=$src ;;
        bind)
          [ -d "$src" ] && [ "$src" != / ] || continue
          case "$src/" in /etc/*|/proc/*|/sys/*|/dev/*|/run/*|/var/run/*|/var/lib/docker/*|/var/log/*|/usr/*|/boot/*|/lib*|/bin/*|/sbin/*|/tmp/*) continue ;; esac
          skip "host$src" || MIRRORS["host$src"]=$src ;;
      esac
    done < <(mounts "$c")
  done
}

mirror_all() {
  local key src meta args p
  for key in $(printf '%s\n' "${!MIRRORS[@]}" | sort); do
    src=${MIRRORS[$key]}
    args=()
    if [ "$key" = host/etc/dokploy ]; then
      # Database files (the dumps cover them), logs, and code Dokploy clones from git again anyway.
      for p in "${!DB_DATA[@]}"; do [[ $p == /etc/dokploy/* ]] && args+=(--exclude "/${p#/etc/dokploy/}/**"); done
      args+=(--exclude '/logs/**' --exclude '/applications/*/code/**' --exclude '.git/**' --exclude 'node_modules/**')
    fi
    if $LIST_ONLY; then echo "  files     $key  <-  $src"; continue; fi
    meta="files-meta/${key//\//_}.txt.gz"
    if rclone sync "$src" "$REMOTE/files/$key" --backup-dir "$REMOTE/files-old/$DAY/$key" \
         --links --create-empty-src-dirs --fast-list "${RC[@]}" "${args[@]}" -q; then
      (cd "$src" && find . -printf '%U:%G %m %P\n') | gzip | up "$meta" || fail "files $key: owners list"
      log "files $key"
      g "### $key"
      g '```'
      g "rclone copy $REMOTE/files/$key $src --links"
      g "rclone cat $DEST/$meta | gunzip | (cd $src && while read -r o m p; do [ -n \"\$p\" ] || continue; chown -h \"\$o\" \"\$p\"; [ -L \"\$p\" ] || chmod \"\$m\" \"\$p\"; done)   # owners and permissions"
      g '```'
    else fail "files $key"; fi
  done
}

# --- run ---------------------------------------------------------------------------------------

prune() {
  local cutoff base d
  cutoff=$(date -u -d "-$KEEP_DAYS days" +%Y-%m-%d)
  for base in "$REMOTE" "$REMOTE/files-old"; do
    rclone lsf --dirs-only "$base" 2>/dev/null | tr -d / | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' | while read -r d; do
      [[ $d < $cutoff ]] && rclone purge "${RC[@]}" "$base/$d" && log "removed old $base/$d"
    done
  done
}

guide_head() {
  GUIDE=$(mktemp)
  g "# Restore guide: $SERVER_NAME, $DAY"
  g ""
  g "Written by dokploy-backup at $(date -u +%H:%M) UTC. Run these commands as root on the server you restore to,"
  g "after connecting it to Google Drive with the installer (paste the connection code)."
  g "Use only a day whose folder has a COMPLETE file. Full help: https://github.com/touhid12310/dokpoly-backup-all"
  g ""
  g "## Databases"
}

run() {
  exec 8>/run/dokploy-backup.lock
  flock -n 8 || { log "another backup is still running"; exit 1; }
  log "start $SERVER_NAME $DAY"
  rclone purge "${RC[@]}" "$DEST" 2>/dev/null   # a second run on one day starts that day over
  guide_head
  backup_databases
  g ""; g "## Secrets"
  backup_secrets
  up RESTORE.md < "$GUIDE"
  if [ "$FAILED" = 0 ]; then echo "$(date -u +%FT%TZ)" | up COMPLETE; fi
  flock -u 8   # the next night's database backup may run while a long files copy goes on

  exec 9>/run/dokploy-backup-files.lock
  if flock -n 9; then
    find_files
    g ""; g "## Files"
    g "\`files/\` always holds the latest copy; files changed or deleted on a day are in \`files-old/<day>/\`."
    local before=$FAILED
    mirror_all
    up RESTORE.md < "$GUIDE"
    [ "$FAILED" = "$before" ] && echo "$(date -u +%FT%TZ)" | up FILES-DONE
  else
    log "files skipped: the previous files copy is still running"
  fi
  prune
  rm -f "$GUIDE"
  log "finished $SERVER_NAME $DAY: $FAILED failed"
  [ "$FAILED" = 0 ]
}

list() {
  echo "dokploy-backup would back up, to Google Drive $REMOTE/:"
  GUIDE=/dev/null
  backup_databases
  backup_secrets
  find_files
  mirror_all
  [ ${#SKIPPED_CACHE[@]} -gt 0 ] && echo "  skipped (cache volumes): ${!SKIPPED_CACHE[*]}"
  [ -n "$EXCLUDE" ] && echo "  skipped (EXCLUDE): $EXCLUDE"
  return 0
}

status() {
  echo "Recent runs ($LOG):"
  grep -E ' (start|finished|FAILED)' "$LOG" 2>/dev/null | tail -8 || echo "  none yet"
  echo
  echo "Backup days in Google Drive ($REMOTE):"
  local marks; marks=$(rclone lsf -R --files-only --max-depth 2 --include COMPLETE --include FILES-DONE "$REMOTE" 2>/dev/null)
  rclone lsf --dirs-only "$REMOTE" 2>/dev/null | tr -d / | grep -E '^[0-9]{4}-' | sort | while read -r d; do
    printf '  %s  databases:%s  files:%s\n' "$d" \
      "$(grep -qx "$d/COMPLETE" <<< "$marks" && echo ok || echo MISSING)" \
      "$(grep -qx "$d/FILES-DONE" <<< "$marks" && echo ok || echo -)"
  done
}

connection_code() {
  rclone listremotes | grep -qx 'gcrypt:' || { echo "Google Drive is not connected on this server."; exit 1; }
  echo "Connection code. It opens your backups: paste it only into your own server's installer," >&2
  echo "never into a chat, ticket or document." >&2
  # The two sections exactly as stored: `rclone config show` would print the crypt password un-obscured,
  # and a config holding that form cannot open the backups.
  awk '/^\[/ { keep = ($0 == "[gdrive]" || $0 == "[gcrypt]") } keep' "$(rclone config file | tail -1)" | gzip -9 | base64 -w0
  echo
}

# The installer from GitHub: it keeps this server's settings and Google Drive connection.
update() { DOKPLOY_BACKUP_NOW=no bash <(curl -fsSL "$REPO_RAW/install.sh"); }

LIST_ONLY=false
case "${1:-run}" in
  run)             load_conf; run ;;
  list)            load_conf; LIST_ONLY=true; list ;;
  status)          load_conf; status ;;
  connection-code) connection_code ;;
  update)          update ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
