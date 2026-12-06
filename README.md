# dokploy-backup

Nightly backup of your Dokploy servers to Google Drive. Nothing to set up per project: every night
it finds what is on the server by itself, so a site you add tomorrow is backed up tomorrow night.

## Add a server

On your PC, double-click **`Add server.bat`** and type the server's IP.

- If the server does not know your PC yet, it asks for its root password once.
- It asks for a name for the server in Google Drive (Enter takes the server's hostname).
- Your Google Drive connection is copied from the main server; you never type or paste it.
- At the end it lists what it found and offers to run the first backup.

Running it again on a server updates it.

Without the PC app, run this as root on the server (it asks the same questions; paste the code
from `dokploy-backup connection-code` on a server that is already connected):

```
bash <(curl -fsSL https://raw.githubusercontent.com/touhid12310/dokpoly-backup-all/main/install.sh)
```

To update a server that is already set up: `dokploy-backup update`.

## What it backs up, every night at 21:30 UTC

| What | How |
|---|---|
| Every database container: Postgres (Supabase too), MySQL, MariaDB, MongoDB | A proper dump of each database, using the container's own password |
| Every app's files: Docker volumes and data folders (uploads, media, storage) | A mirror: only new and changed files are uploaded |
| Dokploy: `/etc/dokploy` (compose files, `.env`, Traefik, certificates) and its secrets | Mirror and a copy of the secrets |

Not backed up: app code (Dokploy rebuilds it from git), Redis (a cache), logs.
Everything is encrypted before it leaves the server.

## In Google Drive

```
dokploy-all-backups/
  <server>/
    2026-12-07/     databases/, secrets/, files-meta/, RESTORE.md, COMPLETE, FILES-DONE
    files/          the latest copy of every app's files
    files-old/      files changed or deleted on a day, per day
```

15 days are kept (`KEEP_DAYS`). A day counts only if its folder has `COMPLETE` (databases) and
`FILES-DONE` (files). The files are encrypted: read them with rclone, not in the Drive website.

## On a server

```
dokploy-backup status    recent runs and the backup days in Google Drive
dokploy-backup list      what gets backed up
dokploy-backup           back up now
```

Log: `/var/log/dokploy-backup.log`. Settings: `/etc/dokploy-backup.conf`:

```
SERVER_NAME=shop1   # folder in Google Drive
KEEP_DAYS=15        # days to keep
EXCLUDE=""          # names to skip: app/service names, volume names, or host/<path>
```

## Restore

Every day's folder has a **RESTORE.md** written that night, listing each database and each files
folder with the exact commands. To read it and restore:

1. Get a server connected to the same Google Drive: an existing one, or a new one through
   `Add server.bat` (copying the connection is all you need).
2. Read the guide: `rclone cat gcrypt:<server>/<day>/RESTORE.md`
3. Redeploy the app in Dokploy, so its database container exists again, then run the commands
   from the guide.

`files/` always holds the latest copy; to get a file as it was before a change, look in
`files-old/<day>/`.

**Keep safe:** the backup encryption password (in your password manager). Without it nobody can
open the backups. `dokploy-backup connection-code` prints a code that opens them too: paste it only
into your own server's installer, never into a chat.

## First server only

Done once, for the main server: Google Cloud project `dokploy-all-backups`, Google Auth Platform,
an OAuth client of type **Desktop app**, app published to production. The installer then asks
for that client's ID and secret, signs in to Google through an SSH tunnel and sets the encryption
password. Every later server copies that connection.
