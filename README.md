# Home server setup: Tailscale, Caddy, Baikal, Jellyfin, Seafile

I wanted a way to easily deploy and redeploy my server if required. I run my system on Debian 13 and thanks to podman kube I can store pod configurations in YAML files for easy deployment. 
Note that this readme and the script were generated  by a LLM. There may be errors or weird choices in terms of bash scripting.

One script that sets up a home server where:

- **Tailscale** and **Caddy** run directly on the host.
- **Baikal** (calendar/contacts), **Jellyfin** (media) and **Seafile** (files, with MariaDB) run as **rootful Podman pods** started from YAML (`podman kube play`).
- Everything is reachable over HTTPS on your **tailnet only**, using Tailscale's certificates. This means Tailscale must also be installed on all client devices  and be running.
- Seafile's `seahub_settings.py` is updated automatically during install, and again whenever you re-run the `seahub` step.

---

## Contents

1. [How it fits together](#1-how-it-fits-together)
2. [Before you start](#2-before-you-start)
3. [Install](#3-install)
4. [What you get](#4-what-you-get)
5. [First-run setup of each service](#5-first-run-setup-of-each-service)
6. [Configuration](#6-configuration)
7. [Ports: what to update](#7-ports-what-to-update)
8. [Script commands](#8-script-commands)
9. [Managing the pods by hand (rootful)](#9-managing-the-pods-by-hand-rootful)
10. [Disk space and partitions](#10-disk-space-and-partitions)
11. [SSH: keys only](#11-ssh-keys-only)
12. [SSH key hardening](#12-ssh-key-hardening)
13. [Firewall (ufw)](#13-firewall-ufw)
14. [Tailscale access policy](#14-tailscale-access-policy)
15. [Certificates](#15-certificates)
16. [Renaming the tailnet or machine](#16-renaming-the-tailnet-or-machine)
17. [Updating, backups and moving data](#17-updating-backups-and-moving-data)
18. [Checking that it works, and troubleshooting](#18-checking-that-it-works-and-troubleshooting)
19. [Security notes](#19-security-notes)
20. [Limitations](#20-limitations)

---

## 1. How it fits together

```mermaid
flowchart LR
    C["Your devices<br/>(on the tailnet)"] -->|"HTTPS"| T["Tailscale<br/>(host)"]
    T --> CD["Caddy (host)<br/>:443 and :9445<br/>Tailscale certificates"]
    CD -->|"/ -> 127.0.0.1:8082"| S["Pod: seafile-stack<br/>MariaDB + Seafile"]
    CD -->|"/jellyfin -> 127.0.0.1:8096"| J["Pod: jellyfin-prod<br/>Jellyfin"]
    CD -->|":9445 -> 127.0.0.1:8081"| B["Pod: baikal-prod<br/>Baikal"]
```

| Piece | Runs | Listens on (default) | Reached at |
|---|---|---|---|
| Tailscale | host | tailnet | your `*.ts.net` name |
| Caddy | host | `:80`, `:443`, `:9445` | public entry point (tailnet) |
| Seafile + MariaDB | pod `seafile-stack` | `127.0.0.1:8082` | `https://<host>/` |
| Jellyfin | pod `jellyfin-prod` | `127.0.0.1:8096` | `https://<host>/jellyfin/` |
| Baikal | pod `baikal-prod` | `127.0.0.1:8081` | `https://<host>:9445/` |

Design choices worth knowing:

- **Rootful pods.** The pods run under **root's** Podman (the script runs as root and installs systemd units for them). That means every `podman` command needs `sudo`. A plain `podman ps` as your own user shows nothing, because your user has a separate, empty Podman. See [section 9](#9-managing-the-pods-by-hand-rootful).
- **The pods only listen on `127.0.0.1`.** Nothing is exposed except through Caddy.
- **Seafile owns the root path**, so Baikal gets its **own HTTPS port (9445)** on the same hostname, and Jellyfin lives under `/jellyfin`. This avoids the root-path conflict between Seafile and Baikal. Baikal's admin UI and `dav.php` use root-relative links and break under a subpath.
- **Jellyfin's "Base URL" must be set to `/jellyfin` by hand**, once, in its dashboard ([section 5](#5-first-run-setup-of-each-service)). Without that, Jellyfin does not work under a subpath, and `https://<host>/jellyfin/` returns 404.
- **Pods start at boot** through systemd (Podman Quadlet), and each unit waits for the disks holding its data to be mounted.

---

## 2. Before you start

### Requirements

- A machine running **Debian 13** with root (sudo) access and internet access. Other Debian-family systems may work, but the script warns and was written for 13.
- **Enough free disk space on the right partitions.** The script checks this before installing and refuses to continue if a partition is too small. See [section 10](#10-disk-space-and-partitions).
- A free **Tailscale account**.

### Tailscale setup instructions

You need a tailnet before running the script. These are the official pages:

| What | Link |
|---|---|
| Install Tailscale on Linux (the script does this for you, this is the reference) | <https://tailscale.com/docs/install/linux> |
| Enabling HTTPS certificates for your tailnet | <https://tailscale.com/docs/how-to/set-up-https-certificates> |
| Using Caddy with Tailscale certificates (what `CERT_MODE=caddy` relies on) | <https://tailscale.com/docs/integrations/web-servers/caddy/caddy-certificates> |
| Admin console: Machines | <https://console.tailscale.com/admin/machines> |
| Admin console: DNS (MagicDNS and HTTPS) | <https://console.tailscale.com/admin/dns> |
| Admin console: Keys (auth keys, optional) | <https://console.tailscale.com/admin/settings/keys> |

**Two things you must do by hand in the admin console** (the script cannot do them):

1. On the **DNS** page, make sure **MagicDNS** is enabled.
2. On the same page, under **HTTPS Certificates**, click **Enable HTTPS**.

Without these, HTTPS will not work. The script warns if it detects HTTPS is not enabled.

**Recommended for a server:** after the machine joins, open the **Machines** page, choose the machine's menu, and **disable key expiry**. Otherwise the server will drop off your tailnet when its key expires and need re-authenticating. Read what that trades away on Tailscale's key expiry page before deciding.

### Optional: an auth key

To avoid opening a login URL in a browser during install, create an auth key on the **Keys** page and put it in `homeserver.conf` as `TS_AUTHKEY`.

---

## 3. Install

```bash
# 1. Copy this folder to the server and enter it
cd homeserver

# 2. Create your config and set at least the Seafile admin email
cp homeserver.conf.example homeserver.conf
vim homeserver.conf

# 3. (Optional) check the partitions are big enough, before anything is installed
sudo ./homeserver.sh check-space

# 4. Run it
sudo ./homeserver.sh install
```

What `install` does, in order:

| Step | What happens |
|---|---|
| `prereqs` | Runs the disk space check, then installs `podman`, `caddy`, `vim`, `curl`, `jq`, `gettext-base`, `openssl`, `python3` |
| `tailscale` | Installs Tailscale (official installer), joins your tailnet, and reads this machine's `*.ts.net` name |
| secrets | Generates random MariaDB and Seafile admin passwords into `/etc/homeserver/secrets.env` (root only). Existing files are never overwritten |
| `pods` | Creates data folders, renders the three pod YAMLs, starts them, then **updates `seahub_settings.py`** |
| `caddy` | Writes `/etc/caddy/Caddyfile`, validates it, and reloads Caddy (the old one is backed up) |

The first run takes a while: it pulls several images, and Seafile's first start initialises its database. The script waits for Seafile (up to 10 minutes) before touching its settings. **It is safe to re-run.**

If `tailscale up` prints a login URL, open it in a browser on any device and approve the machine.

When it finishes, follow [section 18](#18-checking-that-it-works-and-troubleshooting) to check each service yourself. The script does not run diagnostics for you.

Ensure that you restart the server so that tailscale and caddy services run up properly.

---

## 4. What you get

| Service | URL (default ports) |
|---|---|
| Seafile | `https://<host>/` |
| Jellyfin | `https://<host>/jellyfin/` |
| Baikal admin | `https://<host>:9445/admin/` |
| CalDAV / CardDAV | `https://<host>:9445/dav.php` |

`<host>` is your machine's full Tailscale name, for example `myserver.tail1234.ts.net`. Open these from any device connected to your tailnet. If you change `HTTPS_PORT` from 443, add `:<port>` to the Seafile and Jellyfin URLs.

Files and folders created:

```
/etc/homeserver/               (root only)
├── secrets.env                generated passwords
├── state.env                  the detected Tailscale hostname
└── pods/                      rendered YAMLs (contain passwords, mode 600)
    ├── baikal-prod.yaml
    ├── jellyfin-prod.yaml
    └── seafile-prod.yaml

/srv/homeserver/               (all service data: back this up)
├── seafile/{mariadb,shared}
├── baikal/{config,data}
└── jellyfin/{config,cache}

/srv/media/{movies,shows}      put your media here

/etc/containers/systemd/hs-*.kube    start-at-boot units
/etc/caddy/Caddyfile                 generated Caddy config
```

---

## 5. First-run setup of each service

**Seafile.** Log in at `https://<host>/` with the admin email from `homeserver.conf` and the `SEAFILE_ADMIN_PASSWORD` from `/etc/homeserver/secrets.env` (read it with `sudo vim /etc/homeserver/secrets.env`). Change the password after logging in.

**Jellyfin.** Open `http://127.0.0.1:<PORT>` (by default `http://127.0.0.1:8096`) and complete the setup wizard. This only works in a browser on the server itself. From another machine, first run `ssh -L 8096:127.0.0.1:8096 youruser@<server-address>` (use your own port if you changed `JELLYFIN_PORT`) and then open `http://localhost:8096`. When adding libraries, use the paths **`/movies`** and **`/shows`** (they map to `/srv/media/movies` and `/srv/media/shows` on the host). Once logged in, go to Dashboard and then select Networking under Advanced. Set **Base URL** to `/jellyfin`.  Use `sudo podman restart jellyfin-prod-jellyfin` to restart the pod and then attempt logging in at `https://<host>/jellyfin/`

**Baikal.** Open `https://<host>:9445/admin/`, run the setup wizard (choose an admin password and SQLite for the simplest setup), then create a user and a calendar or address book. Point CalDAV/CardDAV clients at `https://<host>:9445/dav.php`.

---

## 6. Configuration

Edit `homeserver.conf` (copy it from `homeserver.conf.example`) with `vim`. It is sourced as shell, and anything you leave out uses the default.

| Setting | Default | Purpose |
|---|---|---|
| `SEAFILE_ADMIN_EMAIL` | `admin@example.com` | **Change this.** Seafile admin login |
| `TS_AUTHKEY` | *(none)* | Join the tailnet without a browser login |
| `TS_NODE_NAME` | current hostname | Machine name on the tailnet |
| `TS_HOSTNAME` | auto-detected | Force a specific full `*.ts.net` name |
| `CERT_MODE` | `caddy` | `caddy` = Caddy fetches and renews certs itself; `files` = `tailscale cert` files plus a weekly renewal timer |
| `HS_TZ` | host timezone | Timezone inside the containers |
| `BOOT_START` | `1` | `1` = start pods at boot via systemd; `0` = plain `podman kube play` |
| `SEAFILE_IMAGE` | `seafile-mc:11.0-latest` | Pinned to the 11.0 series (see [limitations](#20-limitations)) |
| `MARIADB_IMAGE` | `mariadb:11.4` | Database version |
| `BAIKAL_IMAGE` / `JELLYFIN_IMAGE` | `ckulka/baikal:nginx` / `jellyfin:latest` | Other images |
| Ports | see [section 7](#7-ports-what-to-update) | All customisable |
| `DATA_DIR` | `/srv/homeserver` | Parent of all service data |
| `MEDIA_MOVIES` / `MEDIA_SHOWS` | `/srv/media/...` | Media folders |
| `*_DIR` per service | under `DATA_DIR` | Override to reuse existing folders |
| `MIN_FREE_GB_*`, `SKIP_SPACE_CHECK` | see [section 10](#10-disk-space-and-partitions) | Disk space guard |

After changing the config, re-run the relevant step, or `sudo ./homeserver.sh install` to apply everything.

The YAML templates are in `templates/`. To change a pod's definition permanently, edit the template with `vim` and run `sudo ./homeserver.sh pods`. Do not edit the rendered files in `/etc/homeserver/pods/`, because they are regenerated.

---

## 7. Ports: what to update

Defaults are chosen so that URLs stay clean and nothing collides with common services. Change them only if you need to.

| Setting | Default | What it is | Reachable from |
|---|---|---|---|
| `HTTP_PORT` | `80` | Caddy redirects plain HTTP to HTTPS | tailnet / LAN |
| `HTTPS_PORT` | `443` | Caddy: Seafile at `/`, Jellyfin at `/jellyfin` | tailnet / LAN |
| `BAIKAL_HTTPS_PORT` | `9445` | Caddy: Baikal | tailnet / LAN |
| `SEAFILE_PORT` | `8082` | Seafile backend | this machine only (`127.0.0.1`) |
| `BAIKAL_PORT` | `8081` | Baikal backend | this machine only |
| `JELLYFIN_PORT` | `8096` | Jellyfin backend (its own default) | this machine only |

The script refuses to run if any two ports are the same, or a value is not a valid port number. The ports *inside* the containers (80 for Seafile and Baikal, 8096 for Jellyfin) never change; only the host side does.

### The easy way: change the config and re-run

1. Edit the port in `homeserver.conf` (`vim homeserver.conf`). It must be named exactly `homeserver.conf` and sit in the **same folder as `homeserver.sh`**. The script never reads `homeserver.conf.example`.
2. Run `sudo ./homeserver.sh install` (safe to re-run). This re-renders the YAMLs, restarts the pods, rewrites `seahub_settings.py` and regenerates the Caddyfile. At the start it prints which config file it loaded and the ports it will use. Check that line: if it says no config file was found, your edit was not picked up.
3. Then do the parts the script cannot do for you:

| If you changed | You must also update |
|---|---|
| `HTTPS_PORT` (not 443) | Every Seafile and Jellyfin URL, bookmark and app now needs `:<port>`, e.g. `https://<host>:8443/`. Check the Seafile admin settings page shows the same URL (see [section 16](#16-renaming-the-tailnet-or-machine)). Update your firewall rule |
| `HTTP_PORT` | Firewall rule. If it is not 80, nothing redirects plain `http://<host>/` any more |
| `BAIKAL_HTTPS_PORT` | The CalDAV/CardDAV account URL on every phone and computer. Firewall rule |
| `SEAFILE_PORT` / `BAIKAL_PORT` / `JELLYFIN_PORT` | Nothing outside the server: these are internal only |

If you use the firewall from [section 13](#13-firewall-ufw), replace the old port with the new one in your `ufw` rule, and in the access policy from [section 14](#14-tailscale-access-policy) if you wrote one.

**Which command applies a port change.** Pods and Caddy are configured by separate steps, so a port that appears in both needs both:

| Command | Re-reads `homeserver.conf` and rewrites | Does not touch |
|---|---|---|
| `install` | the pod YAMLs, the pods, `seahub_settings.py` and the Caddyfile | |
| `pods` | the pod YAMLs and the pods, and `seahub_settings.py` | the Caddyfile |
| `caddy` | the Caddyfile | the pods |
| `update` | the pod YAMLs and the pods (after pulling images) | the Caddyfile |

For example, running only `pods` after changing `SEAFILE_PORT` leaves Caddy pointing at the old port and gives a `502`. Use `install` unless you know you only need one part.

### Check that the change took effect (run these yourself)

```bash
# 1. The pod definitions Podman will run (hostPort is the port on this machine)
sudo grep -n hostPort /etc/homeserver/pods/*.yaml

# 2. What Caddy listens on and where it forwards
grep -nE '^:|^[a-z0-9.-]+\.ts\.net|reverse_proxy' /etc/caddy/Caddyfile

# 3. What is actually listening right now
sudo ss -tlnp
```

Compare each with the ports in `homeserver.conf`. They show where a change stopped:

| Result | Meaning |
|---|---|
| The YAMLs and the Caddyfile still show old ports | The new value never reached the script. Wrong file name or folder, a commented-out line (`#SEAFILE_PORT=...`), or you edited a different copy of the folder |
| The YAMLs show new ports but `ss` still shows the old ones | The pods were not restarted. Run `sudo systemctl restart hs-seafile hs-jellyfin hs-baikal` |
| The Caddyfile still shows old ports but the YAMLs are new | You ran `pods` or `update`, not `install` or `caddy`. Run `sudo ./homeserver.sh caddy` |
| Everything matches but a URL fails | Firewall or access policy still has the old port ([section 13](#13-firewall-ufw), [section 14](#14-tailscale-access-policy)), or the client still uses the old URL |

### The manual way: edit the files yourself

Use this only if you are not using the script to manage these files. The same port appears in more than one place:

| Port | Where it appears | What to edit |
|---|---|---|
| `SEAFILE_PORT` | the pod YAML | `hostPort:` of the Seafile container in `/etc/homeserver/pods/seafile-prod.yaml` |
| | the Caddyfile | `reverse_proxy 127.0.0.1:<port>` in the main site block |
| `BAIKAL_PORT` | the pod YAML | `hostPort:` in `baikal-prod.yaml` |
| | the Caddyfile | `reverse_proxy 127.0.0.1:<port>` in the Baikal site block |
| `JELLYFIN_PORT` | the pod YAML | `hostPort:` in `jellyfin-prod.yaml` |
| | the Caddyfile | `reverse_proxy 127.0.0.1:<port>` inside `handle /jellyfin/*` |
| `HTTPS_PORT` | the Caddyfile | the site address becomes `<host>:<port>`, and the `redir` target in the HTTP block must include `:<port>` |
| | Seafile | `SERVICE_URL`, `FILE_SERVER_ROOT`, `CSRF_TRUSTED_ORIGINS` in `seahub_settings.py` must include `:<port>` |
| | Jellyfin | `JELLYFIN_PublishedServerUrl` in `jellyfin-prod.yaml` |
| `HTTP_PORT` | the Caddyfile | the `:<port>` block that does the redirect |
| `BAIKAL_HTTPS_PORT` | the Caddyfile | the `<host>:<port>` site address for Baikal |

After a manual edit, validate and apply:

```bash
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
sudo systemctl reload caddy
sudo systemctl restart hs-seafile hs-jellyfin hs-baikal
```

Note that the next run of `homeserver.sh` regenerates these files from `homeserver.conf` and the templates, overwriting manual edits.

---

## 8. Script commands

```bash
sudo ./homeserver.sh <command>
```

| Command       | What it does                                                                                 |
| ------------- | -------------------------------------------------------------------------------------------- |
| `install`     | Run every setup step in order (safe to re-run)                                               |
| `prereqs`     | Disk space check, then install packages                                                      |
| `check-space` | Only check that the partitions are big enough                                                |
| `tailscale`   | Install Tailscale and join the tailnet                                                       |
| `pods`        | Render YAMLs, (re)start the three pods, update `seahub_settings.py` |
| `seahub`      | Re-apply the hostname in Seafile's `seahub_settings.py` and restart Seafile if it changed    |
| `caddy`       | Regenerate the Caddyfile and reload Caddy                                                    |
| `update`      | Pull newer images, re-render the pod YAMLs from `homeserver.conf`, and restart the pods      |
| `uninstall`   | Remove the pods and units, stop Caddy and remove its Caddyfile (a backup is kept; data is kept) |

The script is for **setup**. It does not run diagnostics. Checking and troubleshooting are commands you run yourself in a terminal ([section 18](#18-checking-that-it-works-and-troubleshooting)). When something fails, the script's error message tells you which command to run.

### What `uninstall` does with Caddy

`uninstall` removes the three pods, their start-at-boot units and the certificate renewal timer. It then deals with Caddy:

1. It **backs up** `/etc/caddy/Caddyfile` into **the directory you ran the script from**, as `Caddyfile.backup-<date>-<time>` (owned by you, not root).
2. It **stops and disables** Caddy (`systemctl disable --now caddy`).
3. It **removes** `/etc/caddy/Caddyfile`.

Safeguards:

- It only does this if the Caddyfile was **generated by this script** (its first line says `# Managed by homeserver.sh`). A Caddyfile you wrote yourself, or that serves other sites, is left alone with a warning.
- If it cannot write the backup (for example, you ran it from a folder you cannot write to), it leaves Caddy and the Caddyfile untouched and tells you. Run it again from a writable folder.
- Older `Caddyfile.bak.*` backups in `/etc/caddy/` are not touched.

Left in place: Tailscale, your data in `/srv/homeserver`, and `/etc/homeserver` (including `secrets.env`). Keep `secrets.env` unless you are also deleting the data: the existing database was created with those passwords.

**Coming back later:** `sudo ./homeserver.sh install` re-enables Caddy and regenerates the Caddyfile from `homeserver.conf`, so you do not need the backup. You also do not need to uninstall just to change a port ([section 7](#7-ports-what-to-update)).

**To keep Caddy running anyway** (for example for other sites), restore the file and start it again:

```bash
sudo cp Caddyfile.backup-<date>-<time> /etc/caddy/Caddyfile
sudo systemctl enable --now caddy
```

### What the `seahub_settings.py` update does

Seafile only reads its hostname from your YAML the **first** time it initialises, so changing the YAML later does nothing. The script therefore edits `seafile/conf/seahub_settings.py` directly (in `/srv/homeserver/seafile/shared`):

- It backs the file up first (`seahub_settings.py.bak.<timestamp>`).
- It removes existing `SERVICE_URL`, `FILE_SERVER_ROOT` and `CSRF_TRUSTED_ORIGINS` assignments.
- It appends a marked block with the three correct values for your URL (including the port if `HTTPS_PORT` is not 443).
- It restarts Seafile only if something actually changed.
- Re-running replaces the block, so it never stacks up duplicates.

Edits you make inside the marked `BEGIN/END homeserver-setup` block are overwritten on the next run. If you need extra trusted origins, add your own `CSRF_TRUSTED_ORIGINS` line **after** the block (the last assignment in the file wins), and re-check it after each run.

---

## 9. Managing the pods by hand (rootful)

The pods belong to **root's** Podman. Always use `sudo`:

```bash
sudo podman ps --pod          # shows the pods. Without sudo this shows nothing.
```

### Names you will need

| Service | Pod | Container(s) | systemd unit | Rendered YAML |
|---|---|---|---|---|
| Seafile | `seafile-stack` | `seafile-stack-seafile`, `seafile-stack-mariadb` | `hs-seafile` | `/etc/homeserver/pods/seafile-prod.yaml` |
| Jellyfin | `jellyfin-prod` | `jellyfin-prod-jellyfin` | `hs-jellyfin` | `/etc/homeserver/pods/jellyfin-prod.yaml` |
| Baikal | `baikal-prod` | `baikal-prod-baikal` | `hs-baikal` | `/etc/homeserver/pods/baikal-prod.yaml` |

### With systemd (the default, `BOOT_START=1`): recommended

```bash
sudo systemctl start   hs-seafile          # run
sudo systemctl stop    hs-seafile          # stop (removes the pod; data is kept)
sudo systemctl restart hs-seafile          # stop and start again
sudo systemctl status  hs-seafile --no-pager

# all three at once
sudo systemctl stop    hs-seafile hs-jellyfin hs-baikal
sudo systemctl start   hs-seafile hs-jellyfin hs-baikal
```

### With `podman` directly

```bash
# Run a pod from its YAML
sudo podman kube play /etc/homeserver/pods/baikal-prod.yaml

# Replace a running pod (tear it down and recreate it from the YAML)
sudo podman kube play --replace /etc/homeserver/pods/baikal-prod.yaml

# Stop and remove the pod defined in a YAML
sudo podman kube down /etc/homeserver/pods/baikal-prod.yaml

# Stop, start or restart the pod without recreating it
sudo podman pod stop    baikal-prod
sudo podman pod start   baikal-prod
sudo podman pod restart baikal-prod

# Remove a pod completely
sudo podman pod rm -f baikal-prod

# Restart just one container
sudo podman restart seafile-stack-seafile
```

### Rules of thumb

- **Your data is never deleted by these commands.** The pods mount folders from `/srv/homeserver` and `/srv/media`, and stopping, removing or replacing a pod leaves them alone.
- **If a systemd unit manages the pod, stop the unit before using `kube play` yourself**, for example `sudo systemctl stop hs-baikal` first. Otherwise systemd and your manual command fight over the same pod name. To hand it back: `sudo podman kube down <yaml>` then `sudo systemctl start hs-baikal`.
- **To change a pod's configuration, do not edit the rendered YAML.** Change `homeserver.conf` or the template, then run `sudo ./homeserver.sh pods`, which re-renders and replaces the pods properly.
- **With `BOOT_START=0` there are no `hs-*` units**, so the `podman kube play/down` commands above are the only way to run the pods, and they do not start at boot.

---

## 10. Disk space and partitions

Pods mount folders from the host, so the partitions holding those folders must be large enough, and images live under `/var/lib/containers`, which is often a **small separate `/var` partition**.

### What the script checks

Before installing anything (`prereqs`, and so `install`), and any time you run `sudo ./homeserver.sh check-space`, it works out which partition each folder is on, adds up the requirements for folders that share a partition, and **stops if any partition has too little free space**.

| Setting | Default | Applies to |
|---|---|---|
| `MIN_FREE_GB_IMAGES` | `10` | container images (`/var/lib/containers`) |
| `MIN_FREE_GB_SEAFILE` | `20` | Seafile library data (plus a fixed 2 GB for its database) |
| `MIN_FREE_GB_JELLYFIN` | `5` | **each** of Jellyfin's config and cache folders |
| `MIN_FREE_GB_MEDIA` | `50` | **each** of the movies and shows folders |
| `SKIP_SPACE_CHECK` | `0` | set to `1` to skip the check |

These are starting points. **Set them to what you actually plan to store**, especially media. Folders on the same partition add up: if `/srv` is one partition holding both media folders and all service data, it needs roughly the sum.

### Look at your disks yourself

```bash
df -h                      # free space per mounted partition
lsblk -f                   # disks, partitions and where they are mounted
sudo podman system df      # how much space images and containers use
sudo du -sh /var/lib/containers
```

### If a partition is too small

**1. Enlarge it, if the disk uses LVM** (the Debian installer's default for guided LVM installs):

```bash
sudo vgs                                   # does the volume group have free space?
sudo lvs                                   # logical volume names
sudo lvextend -r -L +20G /dev/mapper/<vg>-<lv>
```

`-r` grows the filesystem as well. If `vgs` shows no free space, add a disk or partition to the volume group first.

**2. Use a bigger disk for the data.** Mount it, then point the folders at it in `homeserver.conf`:

```bash
sudo blkid                                 # find the new disk's UUID
sudo mkdir -p /srv/media
sudo vim /etc/fstab                        # add the line below
sudo mount -a
```

```
UUID=<uuid-from-blkid>  /srv/media  ext4  defaults,nofail  0  2
```

Then set `MEDIA_MOVIES` and `MEDIA_SHOWS` (or `DATA_DIR`) to folders on it and re-run `sudo ./homeserver.sh install`.

**3. Moving Podman's image storage off a small `/var`** affects every image and pod on the machine, so plan it carefully rather than doing it casually.

**4. On a new install, pick a simpler layout.** In the Debian installer, "All files in one partition" avoids a small separate `/var`.

### Disks that are not mounted yet at boot

Each pod's boot unit includes `RequiresMountsFor=` for its own folders, so systemd will not start a pod before the disks holding its data and media are mounted. Without that, Jellyfin could start against an empty folder and think your library is gone. Keep `nofail` on non-essential disks in `/etc/fstab` so a missing disk does not stop the whole machine booting.

---

## 11. SSH: keys only

Password logins over SSH are the most common way home servers get broken into. Switch to key-based login, then turn passwords off.

**Order matters.** Set up and test the key **first**, and only turn password login off ([section 12](#12-ssh-key-hardening)) once key login works from your computer. If you disable passwords before a key works, you will be locked out and need physical access to the server.

### Step 1: create a key on your local computer

Run this on **your own machine** (client laptop or desktop), not the server:

```bash
ssh-keygen -t ed25519 -C "you@your-laptop"
```

Accept the default location and **set a passphrase**. This creates a private key (`~/.ssh/id_ed25519`, never share it) and a public key (`~/.ssh/id_ed25519.pub`).

### Step 2: copy the public key to the server

On Linux or macOS:

```bash
ssh-copy-id -i ~/.ssh/id_ed25519.pub youruser@<server-address>
```

On Windows (PowerShell), where `ssh-copy-id` is not available:

```powershell
type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh youruser@<server-address> "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
```

`<server-address>` can be the LAN address or the server's Tailscale name.

### Step 3: test key login

```bash
ssh youruser@<server-address>
```

You should be asked for the **key's passphrase** (or nothing, if it is in your ssh-agent), not the server password. To make it easy, add an entry to `~/.ssh/config` on your local machine:

```
Host homeserver
    HostName <server-address>
    User youruser
    IdentityFile ~/.ssh/id_ed25519
```

then `ssh homeserver` works.

### Step 4: turn password login off

Once key login works, follow [section 12](#12-ssh-key-hardening) to disable password logins and root login on the server.

---

## 12. SSH key hardening

Ensure you have ssh keys set up first (steps 1 to 3 of [section 11](#11-ssh-keys-only)), if you lock yourself out from sshing you will need to have physical access to the server to make further changes.

### Configure the server
Edit `/etc/ssh/sshd_config` and set:

```
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
```

`KbdInteractiveAuthentication no` matters because, with PAM enabled, keyboard-interactive login can still ask for a password even when `PasswordAuthentication` is `no`.

**Watch for settings that override yours.** sshd uses the *first* value it finds for each setting, and Debian reads `/etc/ssh/sshd_config.d/*.conf` before the rest of `sshd_config`. A line such as `PasswordAuthentication yes` in a drop-in file, or earlier in `sshd_config`, wins over what you add. Look for them:

```bash
sudo grep -rniE 'PasswordAuthentication|KbdInteractiveAuthentication|PermitRootLogin|PubkeyAuthentication' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/
```

Edit or remove any conflicting line you find.

### Test before closing your session

- Keep your current SSH session open, and keep console access available if possible.
- Open a second terminal and confirm you can log in with your key and use `sudo`.
- Check the configuration for syntax errors with `sudo sshd -t`.

### Restart the service for the hardening to take affect
```
sudo sshd -t && sudo systemctl restart ssh
```

### Check the result

```bash
sudo sshd -T | grep -E 'passwordauthentication|kbdinteractiveauthentication|permitrootlogin'
```

All three should say `no`. To confirm passwords are refused, run this from your own computer:

```bash
ssh -o PubkeyAuthentication=no youruser@<server-address>
```

It should fail with `Permission denied (publickey)`.

### If you get locked out

Use the machine's physical console (keyboard and monitor), log in, set `PasswordAuthentication yes` again in `/etc/ssh/sshd_config` (and remove or fix any conflicting line), then:

```bash
sudo sshd -t && sudo systemctl restart ssh
```

---

## 13. Firewall (ufw)

The firewall protects the machine's **network interfaces** (your LAN and, if it is exposed, the internet). It is one of two layers:

| Layer | Controls | Where |
|---|---|---|
| **Firewall (this section)** | Which ports the machine accepts connections on, and from which interface | On the server |
| **Tailscale access policy** ([section 14](#14-tailscale-access-policy)) | Which people and devices on your tailnet may reach which ports | Tailscale admin console |

Use both. The firewall stops anything on your LAN or the internet reaching Caddy or SSH. The policy stops tailnet members you did not intend (a shared device, a family member's phone) reaching things they should not. Tailscale's own walkthrough for locking down a server with ufw is at <https://tailscale.com/docs/how-to/secure-ubuntu-server-with-ufw>.

### Why the pods are already safe

The pod ports (8081, 8082, 8096) are bound to `127.0.0.1` in the YAML templates, so they are not reachable from the network at all. Only **Caddy** (80, 443, 9445) and **SSH** (22) listen publicly, and those are the only ports the firewall has to allow. Always keep `hostIP: 127.0.0.1` on any pod port you add later: a port published without it can be reachable from outside regardless of `ufw` rules, because container networking inserts its own firewall rules.

### Step 1: install ufw

Debian does not include it by default:

```bash
sudo apt install ufw
sudo ufw status
```

It should say `Status: inactive`. Nothing is blocked yet.

### Step 2: decide how you reach SSH

Pick **one** of these before enabling anything, so you cannot lock yourself out.

**Option A: SSH over the tailnet only (most secure).** SSH is unreachable from your LAN. If Tailscale is ever down, the only way in is the machine's physical console.

```bash
sudo ufw allow in on tailscale0 to any port 22 proto tcp
```

**Option B: SSH over the tailnet and from your home network (safer fallback).** Find your LAN subnet first:

```bash
ip -4 route | grep -v default
```

The line for your network looks like `192.168.1.0/24 dev eth0 ...`. Use that value:

```bash
sudo ufw allow in on tailscale0 to any port 22 proto tcp
sudo ufw allow from 192.168.1.0/24 to any port 22 proto tcp
```

If you are connected over SSH right now, make sure one of these rules covers the path you are using before you enable the firewall.

### Step 3: set the defaults and allow the services

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing

# Caddy: web services, tailnet only
sudo ufw allow in on tailscale0 to any port 80,443,9445 proto tcp

# Tailscale direct connections (optional: improves speed; it still works without it)
sudo ufw allow 41641/udp
```

If you changed ports in `homeserver.conf` ([section 7](#7-ports-what-to-update)), use your numbers in the Caddy rule. The pod ports need no rules, and loopback traffic is always allowed.

### Step 4: enable it, and test before you close anything

Keep your current SSH session open, then:

```bash
sudo ufw enable
sudo ufw status verbose
```

ufw warns that enabling "may disrupt existing ssh connections". Answer `y`. Existing connections normally stay up.

Now open a **second terminal** and log in with SSH the way you normally do. Only close the first one once that works. Then check the services from a device on your tailnet: open Seafile, Jellyfin and Baikal. They should all load.

### Step 5: check that it blocks what it should

On the server, look at what is listening and where:

```bash
sudo ss -tulpn
```

The pod ports should show `127.0.0.1` only. Caddy and SSH show `0.0.0.0` or `*`, and the firewall is what restricts those. From another computer **on your LAN but not using Tailscale** (or your phone on Wi-Fi with Tailscale turned off), try to reach the server's LAN address:

```bash
curl -m 5 -I https://<server-lan-address>/
```

It should time out (Option A) or fail. If you can reach it, the rules are not doing what you expect.

### Checking IPv6

By default ufw manages IPv6 too. Confirm:

```bash
grep IPV6 /etc/default/ufw
```

It should say `IPV6=yes`. Rules that do not name an address apply to both IPv4 and IPv6.

### Everyday ufw commands

```bash
sudo ufw status numbered           # list rules with numbers
sudo ufw delete 3                  # delete rule number 3
sudo ufw allow in on tailscale0 to any port 9000 proto tcp   # add a rule
sudo ufw disable                   # turn the firewall off (rules are kept)
sudo ufw reset                     # delete all rules and disable (start again)
```

### Getting locked out

If you cannot connect over SSH after enabling the firewall, use the machine's physical console (keyboard and monitor), log in, and run:

```bash
sudo ufw disable
```

Then correct the rules and enable it again.

---

## 14. Tailscale access policy

A new tailnet starts with a policy that lets **every device reach every port on every other device**. Once you write rules, Tailscale switches to **deny by default**: anything you do not explicitly allow is blocked. That is what you want for a server, but it also means a mistake in the policy can cut you off, so read the safety notes below before saving.

Reference pages:

| What | Link |
|---|---|
| Policy file syntax | <https://tailscale.com/docs/reference/syntax/policy-file> |
| Policy examples | <https://tailscale.com/docs/reference/examples/acls> |

### What the policy file is

You edit it in the admin console under **Access controls**. It is written in **HuJSON**: JSON that allows `//` comments and trailing commas. The parts you need:

| Section | Purpose |
|---|---|
| `tagOwners` | Who may put a tag (such as `tag:server`) on a device. A tag cannot be used until it is listed here |
| `groups` | Named sets of people, for example `group:family` |
| `grants` | The access rules: who (`src`) may reach what (`dst`) on which ports (`ip`). **Tailscale recommends grants for new policies** |
| `acls` | The older rule format. It still works and is covered below |
| `tests` | Assertions such as "this person can reach port 443 but not port 22". The editor checks them and refuses to save a policy that fails its own tests |

### The plan

You will tag the server, then write rules in terms of that tag, so access follows the server's role rather than a specific person's login.

| Who | Allowed to reach the server on |
|---|---|
| Family (`group:family`) | 80, 443, 9445 (Seafile, Jellyfin, Baikal) |
| You (`group:admin`) | the same, plus SSH (22) |
| Everyone | their own devices, as before |
| Anyone else, and any other device | nothing |

### Step 1: allow the tag

Open **Access controls**. Before changing any rules, add only a `tagOwners` section to your **existing** policy so nothing else changes yet. Add this section near the top and **leave everything else in the file as it is**:

```jsonc
"tagOwners": {
  "tag:server": ["you@example.com"],
},
```

Replace the address with the email of your Tailscale login. Save.

### Step 2: tag the server

In the admin console, open **Machines**, find the server, open its menu, choose **Edit ACL tags**, and add `tag:server`. Save. A tagged device is owned by the tag instead of by a person, and Tailscale treats its key expiry differently, so look at the server's entry on the **Machines** page afterwards to confirm it still shows as connected.

### Step 3: write the policy

Replace the `grants` (or `acls`) in the file with the following. Change the email addresses to your own.

```jsonc
{
  // Who may apply the "server" tag
  "tagOwners": {
    "tag:server": ["you@example.com"],
  },

  "groups": {
    // People allowed to use Seafile, Jellyfin and Baikal
    "group:family": ["partner@example.com", "kid@example.com"],
    // You: allowed to use SSH as well
    "group:admin":  ["you@example.com"],
  },

  "grants": [
    // Web services (Caddy): family and admin
    {
      "src": ["group:family", "group:admin"],
      "dst": ["tag:server"],
      "ip":  ["tcp:80", "tcp:443", "tcp:9445"],
    },

    // SSH: admin only
    {
      "src": ["group:admin"],
      "dst": ["tag:server"],
      "ip":  ["tcp:22"],
    },

    // Keep access between each person's own devices (phone to laptop, and so on)
    {
      "src": ["autogroup:member"],
      "dst": ["autogroup:self"],
      "ip":  ["*"],
    },
  ],

  // The editor refuses to save if any of these fail
  "tests": [
    {
      "src": "you@example.com",
      "accept": ["tag:server:22", "tag:server:443"],
    },
    {
      "src": "partner@example.com",
      "accept": ["tag:server:443", "tag:server:9445"],
      "deny":   ["tag:server:22"],
    },
  ],
}
```

If you are the only user, you can drop `groups` and put your own address in `src` instead.

If you changed ports in `homeserver.conf`, use your numbers in the `ip` list.

#### The same rules in the older ACL format

If you prefer `acls`, or the editor asks for it, this is equivalent:

```jsonc
"acls": [
  {
    "action": "accept",
    "src":    ["group:family", "group:admin"],
    "dst":    ["tag:server:80,443,9445"],
  },
  {
    "action": "accept",
    "src":    ["group:admin"],
    "dst":    ["tag:server:22"],
  },
  {
    "action": "accept",
    "src":    ["autogroup:member"],
    "dst":    ["autogroup:self:*"],
  },
],
```

Use `grants` **or** `acls`, not duplicate rules in both. If the editor reports a syntax problem in a rule or a test, it tells you which line; the syntax reference above is the authority. The `acls` form follows the examples in Tailscale's documentation; the `grants` form (including the `ip` field) and the format of the `tests` destinations come from general knowledge of the syntax, and none of it has been run on a live tailnet. The editor validates the file before it saves, so a mistake is reported rather than applied.

### Step 4: save, and check it before relying on it

1. Click **Save**. If a test fails, or the syntax is wrong, the editor refuses and tells you why. Nothing changes until it accepts.
2. Keep your current SSH session open, and keep a way into the machine that does not use the tailnet (the physical console, or a LAN SSH rule if you chose Option B in section 13).
3. From **each** kind of device, check what you expect:

```bash
tailscale ping <server-name>                     # reaches the server
curl -I https://<host>/                          # Seafile answers
ssh youruser@<server-name>                       # works for admin, times out for family
```

A blocked connection normally just **times out** rather than being refused.

### Making changes later

- Add a person to `group:family` and save: they get access immediately. Remove them to take it away.
- A new service on a new port needs that port added to the `ip` list, and to the ufw rule in section 13.
- Do not tag your own laptop or phone. Only tag servers. Tagging a personal device changes who owns it.

### If you lock yourself out

- **Revert the change.** The admin console's **Configuration logs** page lets you revert a policy file change.
- **Or reset it.** Deleting the file contents and choosing **Reset to default** restores the original allow-all policy.
- **Or use the console.** If SSH over the tailnet is blocked, connect with the machine's physical console, or over the LAN if you allowed it in the firewall.

### Notes

- The policy governs **tailnet traffic only**. It does nothing about connections that arrive over your LAN or the internet, which is the firewall's job (section 13).
- Turn on **multi-factor authentication** for the account you use to log in to Tailscale. Whoever controls that account controls the policy.
- Remove old or unrecognised machines from the **Machines** page now and then.

---

## 15. Certificates

| `CERT_MODE` | How it works | When to choose it |
|---|---|---|
| `caddy` (default) | Caddy asks the local Tailscale daemon for certificates when a client connects and renews them itself. The script sets `TS_PERMIT_CERT_UID=caddy` in `/etc/default/tailscaled` and restarts `tailscaled` | Nothing to maintain. Use this unless it gives you trouble |
| `files` | The script runs `tailscale cert`, stores the files in `/etc/ssl/tailscale/`, points Caddy at them, and installs a **weekly systemd timer** that renews and reloads Caddy | If you want certificates as explicit files |

Switch modes by changing `CERT_MODE` in `homeserver.conf` and running `sudo ./homeserver.sh caddy`.

Tailscale certificates last 90 days. See what the server is actually presenting:

```bash
echo | openssl s_client -connect <host>:443 -servername <host> 2>/dev/null | openssl x509 -noout -dates
```

In `files` mode, renew by hand at any time with `sudo /usr/local/sbin/hs-renew-cert.sh`, and look at the timer with `systemctl list-timers hs-renew-cert.timer`.

---

## 16. Renaming the tailnet or machine

A new `*.ts.net` name affects several places at once. Re-run:

```bash
sudo ./homeserver.sh install
```

This re-detects the name, re-renders the YAMLs, rewrites `seahub_settings.py`, regenerates the Caddyfile and (in `files` mode) fetches new certificates. If you only need to fix Seafile, `sudo ./homeserver.sh seahub` is enough.

If Seafile still answers **400 Bad Request** afterwards, the old name may be stored in Seafile's database: log in as admin and check **System Admin > Settings** for the Service URL and File Server Root.

---

## 17. Updating, backups and moving data

### Updating

```bash
sudo ./homeserver.sh update
```

This pulls the configured image tags, re-renders the pod YAMLs from `homeserver.conf`, and restarts the pods. It does not rewrite the Caddyfile. Seafile is pinned to a series (`11.0-latest`), so you only get patch releases within it. Jellyfin and Baikal track their moving tags. **Back up before updating.** Keep the host patched too: `sudo apt update && sudo apt upgrade`.

### Backing up

Everything you care about is in `/srv/homeserver`, plus `/etc/homeserver/secrets.env`. For a consistent copy, stop the services first:

```bash
sudo systemctl stop hs-seafile hs-jellyfin hs-baikal
sudo rsync -a /srv/homeserver/ /path/to/backup/homeserver/
sudo cp -a /etc/homeserver/secrets.env /path/to/backup/
sudo systemctl start hs-seafile hs-jellyfin hs-baikal
```

For a database-only dump without stopping Seafile:

```bash
sudo podman exec seafile-stack-mariadb sh -c 'mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --all-databases' > seafile-db.sql
```

Seafile's database and its `shared` folder belong together. Back up both from the same moment. Media in `/srv/media` is not covered by the above; back it up separately if you need to.

### Moving existing data onto this setup

Point the folder settings at your existing data (for example `SEAFILE_MARIADB_DIR=/home/seafile/mariadb`) in `homeserver.conf`. **Before running the script**, create `/etc/homeserver/secrets.env` (mode 600) containing the passwords the database was **originally** created with:

```
MARIADB_ROOT_PASSWORD=...
MARIADB_PASSWORD=...
SEAFILE_ADMIN_PASSWORD=...
```

The script refuses to generate new passwords next to an existing database, because they would not match. Also set `MARIADB_IMAGE` to the version that created the data (a MariaDB data folder cannot be downgraded), and `SEAFILE_IMAGE` to the Seafile series the data came from.

---

## 18. Checking that it works, and troubleshooting

**These are commands you run yourself, in your own terminal.** The script does not run them for you. Copy and paste them one at a time and read the output.

First, store your hostname in a shell variable for the commands below (run this once per terminal session):

```bash
H=$(tailscale status --json | jq -r '.Self.DNSName' | sed 's/\.$//'); echo "$H"
```

It should print your full `*.ts.net` name. If you changed `HTTPS_PORT` or `BAIKAL_HTTPS_PORT`, use your ports in the commands below.

### Is everything running?

```bash
sudo systemctl status hs-seafile hs-jellyfin hs-baikal caddy tailscaled --no-pager
sudo podman ps --pod
tailscale status
```

### Does each backend answer on this machine?

```bash
curl -I http://127.0.0.1:8082/                                   # Seafile
curl -I http://127.0.0.1:8096/jellyfin/System/Info/Public        # Jellyfin
curl -I http://127.0.0.1:8081/                                   # Baikal
```

`200`, `301`, `302` or `401` are good. `502` means the service is still starting.

### Does HTTPS work through Caddy?

`--resolve` pins the name to this machine, so it works even if the server's own DNS cannot resolve `.ts.net` names:

```bash
H=$(tailscale status --json | jq -r '.Self.DNSName' | sed 's/\.$//'); echo "$H"

curl -I --resolve "$H:443:127.0.0.1"  "https://$H/"                                # Seafile
curl -I --resolve "$H:443:127.0.0.1"  "https://$H/jellyfin/System/Info/Public"     # Jellyfin
curl -I --resolve "$H:9445:127.0.0.1" "https://$H:9445/"                           # Baikal
```

`000` means a TLS or connection failure. `400` means a hostname mismatch.

### Symptom guide

| Symptom | What to run, and the likely cause |
|---|---|
| HTTPS gives `000` / certificate errors | `journalctl -u caddy -n 50 --no-pager`. In `caddy` mode confirm **HTTPS Certificates** is enabled in the admin console, and that `grep TS_PERMIT_CERT_UID /etc/default/tailscaled` shows `caddy`. Or set `CERT_MODE=files` and run `sudo ./homeserver.sh caddy` |
| `502` from Caddy | The backend is not up. `sudo podman ps --pod`, then `journalctl -u hs-seafile -n 50 --no-pager` (Seafile can take minutes on first start) |
| Seafile `400 Bad Request` | The hostname or port in `seahub_settings.py` does not match what you browse to. Run `sudo ./homeserver.sh seahub`. Look at `sudo tail -30 /srv/homeserver/seafile/shared/seafile/logs/seahub.log` and the admin **System Admin > Settings** page |
| Seafile shows "mysql is not ready" | `sudo podman logs seafile-stack-mariadb --tail 40`. Usually a password mismatch with an existing database; compare `/etc/homeserver/secrets.env` with what the database was created with |
| I changed a port in `homeserver.conf` but nothing changed | The script prints which config file it loaded when it starts. If it says none was found, the file is not named `homeserver.conf` or is not next to `homeserver.sh`. Otherwise run the three checks in [section 7](#7-ports-what-to-update) to see where the change stopped. Use `install`, not `pods`, `caddy` or `update` alone |
| Jellyfin returns 404 at `/jellyfin/` | The Base URL is not set. Open `http://127.0.0.1:8096` on the server, go to **Dashboard > Networking > Base URL**, set it to `/jellyfin` and save ([section 5](#5-first-run-setup-of-each-service)), then `sudo podman restart jellyfin-prod-jellyfin` |
| Baikal setup wizard cannot save | The container user cannot write the host folders. `sudo podman exec baikal-prod-baikal id nginx`, then `chown -R` the two Baikal folders to that UID |
| `tailscale up` seems to hang | It is waiting for you to approve the login URL it printed. Open it, or use `TS_AUTHKEY` |
| Pod will not start: port in use | `sudo ss -ltnp \| grep -E ':(8081\|8082\|8096)\b'` shows what holds the port. Change it in `homeserver.conf` (section 7) |
| Install stopped: not enough space | `df -h` and `lsblk -f`, then see [section 10](#10-disk-space-and-partitions) |
| Image pull fails with `No space left on device` | `/var` is full. `df -h /var`, then `sudo podman image prune` |
| Pods are not running after a reboot | `sudo systemctl status hs-seafile hs-jellyfin hs-baikal --no-pager`. If you set `BOOT_START=0`, they do not start at boot. If a disk was not mounted, check `findmnt /srv/media` |
| `podman ps` shows nothing | You ran it without `sudo`. The pods belong to root's Podman |
| The server cannot resolve its own `.ts.net` name | Tailscale DNS is not configured on the host. It does not affect other devices. `curl --resolve` (above) bypasses it |

### Useful logs

```bash
sudo podman logs seafile-stack-seafile --tail 100
sudo podman logs seafile-stack-mariadb --tail 50
sudo podman logs jellyfin-prod-jellyfin --tail 100
sudo podman logs baikal-prod-baikal --tail 50
journalctl -u caddy -n 50 --no-pager
journalctl -u hs-seafile -n 50 --no-pager
```

---

## 19. Security notes

- **Tailnet only.** The pods bind to `127.0.0.1`, and access is through Caddy over your tailnet. Caddy itself listens on all interfaces, so turn on the firewall ([section 13](#13-firewall-ufw)) so only the Tailscale interface can reach it, and restrict who on the tailnet can reach the server with an access policy ([section 14](#14-tailscale-access-policy)).
- **SSH:** use keys only ([section 11](#11-ssh-keys-only)).
- **Harden SSH:** to disallow using password to ssh and root over ssh ([section 12](#12-ssh-key-hardening))
- **Passwords are stored in plain text** in `/etc/homeserver/secrets.env` and in the rendered YAMLs, readable only by root. They also appear as environment variables to anyone who can run `sudo podman inspect`.
- **Seafile's admin password** in `secrets.env` is only used for the first initialisation. Change it in the web UI afterwards.
- **Rootful pods** run under root's Podman. A container escape would be more serious than with rootless pods, which is another reason to keep the images patched and the machine off the open internet.
- **Updates are your job:** pull newer images with `sudo ./homeserver.sh update`, and keep the host patched with `apt`.
- Ensure that you aren't port forwarding any ports of the server machine on your router.

---

## 20. Limitations

- **Seafile is pinned to the 11.0 series.** The Seafile YAML uses the environment variable names of 11.x. Seafile 12 and 13 use different variable names, a different layout, and need Redis, so the template would need rewriting to move to them. Seafile upgrades are one-way, so go one major version at a time with a backup.
- **MariaDB defaults to 11.4**, matching the setup this was derived from. Seafile's own documentation recommends 10.11 for some versions. Either works for a fresh install. Do not switch an existing database between them.
- **Written for Debian 13.** Other releases may need package name changes.
- **Jellyfin's Base URL is a manual step.** The script does not set it, so `https://<host>/jellyfin/` returns 404 until you set **Base URL** to `/jellyfin` in Jellyfin's dashboard ([section 5](#5-first-run-setup-of-each-service)).
- **Non-default HTTPS port:** Seafile's image takes only a hostname at first initialisation; the script corrects the port afterwards by editing `seahub_settings.py`. This path is less exercised than the default 443 setup.