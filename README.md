# n8n for cPanel accounts

Runs [n8n](https://n8n.io) inside a normal cPanel/CloudLinux account: no root, no Docker.
Apache proxies the domain to n8n on 127.0.0.1 through `.htaccess`, and a cron job keeps it running.

## Requirement: shell (SSH) access

The installer runs as the cPanel user in a shell, so the account needs **shell access**.
If cPanel has no **Terminal** and SSH logins are refused, shell access is not enabled for your
account: contact your hosting company and ask them to enable it (Shell / SSH access, jailed
shell is fine). Root access is not needed.

## Install

1. Log in to cPanel.
2. Open **cPanel > Advanced > Terminal** (or connect with SSH as the cPanel user).
3. Paste this command, with your own domain or subdomain, and press Enter:

```bash
curl -fsSL https://dl.hostomega.com/n8n.sh | bash -s -- install --domain n8n.example.com
```

4. Wait until it prints `n8n is running: https://n8n.example.com/` (2–3 minutes).
5. Open that address in your browser and create the owner account right away.

The same script from GitHub:

```bash
curl -fsSL https://raw.githubusercontent.com/hostomega/n8n-cpanel/main/n8n-cpanel.sh | bash -s -- install --domain n8n.example.com
```

Options: `--db sqlite|postgres` (default sqlite), `--version 2.49.9` (default: latest bundle),
`--tz Asia/Dhaka`, `--memory 512` (Node heap MB).

- The domain must point to the server. The subdomain is created if missing; SSL comes from AutoSSL.
- Install takes 2–3 minutes: a prebuilt bundle (~400 MB) is downloaded, nothing is compiled.
- Running the same command again is safe (see below).

## Manage

```
~/n8n/n8n-cpanel.sh status|start|stop|restart|repair|logs|update [version]|uninstall [--purge]
```

- Running the install command again is safe: on an existing install it refreshes the script,
  fixes the setup (program files, proxy rule, cron, ports) and restarts n8n. Data is not touched.
  With a different `--domain` it moves n8n to that domain. `repair` does the same without a domain.

- `update` backs up `~/.n8n` to a tar first, and refreshes the script itself.
- `uninstall` stops n8n, removes the cron and restores the old `.htaccess`; `--purge` also deletes the data.

## Layout

| Path | What |
|---|---|
| `~/n8n/` | program (node_modules), `n8n.env` (settings + encryption key), `logs/`, a copy of the script |
| `~/.n8n/` | data: SQLite DB, credentials, settings |
| docroot `.htaccess` | proxy rule; the previous one is kept as `.htaccess.before-n8n` |
| crontab | keepalive: `ensure` every minute and at `@reboot` |
| `~/n8n-files/` | the only folder workflows may read and write files in |

## Code node defaults

The installer sets `NODE_FUNCTION_ALLOW_BUILTIN=*` (JavaScript code may `require` Node's built-in
modules such as `crypto`) and `N8N_RUNNERS_STDLIB_ALLOW=*` (Python, see below). Edit or empty the
lines in `~/n8n/n8n.env` and restart to tighten this. Binary data (files in workflows) is stored
on disk, which is n8n's default.

## Other defaults set by the installer

| Setting | Why |
|---|---|
| `NODE_ENV=production`, `N8N_RELEASE_TYPE=stable` | no stack traces with server paths in error responses, no "[DEV]" in the page title |
| `N8N_PAYLOAD_SIZE_MAX=8` (MB) | a larger request body is refused instead of exhausting the account's memory and taking n8n down |
| a 413 rule in `.htaccess` | a request whose `Content-Length` is over that limit gets a clear "413 Request Entity Too Large" from the web server; it follows `N8N_PAYLOAD_SIZE_MAX` at every start |
| `N8N_RESTRICT_FILE_ACCESS_TO=~/n8n-files` | file nodes work inside this folder only |

All of them are lines in `~/n8n/n8n.env`; change a value and restart. A line that is already there
is never overwritten by `install` or `repair`. With a 1 GB memory limit keep the payload limit
low; raise it only together with the account's memory limit.

## Optional settings (off by default)

n8n 2 ships with these closed, and the installer leaves them closed. Add the line to
`~/n8n/n8n.env` and run `~/n8n/n8n-cpanel.sh restart` to open one.

| Line in `n8n.env` | What it opens | Mind |
|---|---|---|
| `NODE_FUNCTION_ALLOW_EXTERNAL=lodash,moment` | `require()` of those npm packages in the JavaScript Code node | Name the packages. `*` opens every package n8n itself depends on. |
| `NODES_EXCLUDE=[]` | the Execute Command and Local File Trigger nodes | A workflow can then run any shell command as your cPanel user. Do not combine with webhooks that take outside input. |
| `N8N_BLOCK_ENV_ACCESS_IN_NODE=false` | `$env` in expressions and the Code node | Not recommended: n8n's own environment holds the encryption key and the database password, and every workflow could read them. |

A request over the payload limit that arrives without a `Content-Length` header (chunked upload)
still reaches n8n, which answers it with a 500.

## Python in the Code node

If the server has Python 3.13 or newer (CloudLinux `alt-python313`, or a system `python3`), the
installer also sets up n8n's native Python runner in its own virtualenv, so the Code node can run
Python as well as JavaScript. Without Python 3.13+ the Code node runs JavaScript only.

The installer sets `N8N_RUNNERS_STDLIB_ALLOW=*` in `~/n8n/n8n.env`, so Python code can import
any standard-library module (`json`, `math`, `datetime`, `re`, ...). n8n's own default blocks all
imports; to go back to that, or to allow only some modules, edit the line (for example
`N8N_RUNNERS_STDLIB_ALLOW=json,math`, or leave the value empty) and restart. Third-party packages
such as `requests` are not included.

Existing installs get Python by running the install command again, or `~/n8n/n8n-cpanel.sh repair`.

## Ports

Each account gets its own pair of local ports from its UID (unique per server):
n8n on `20000 + 2*(uid % 10000)` and the task broker on the next port. Before every start the
script checks both; if another program holds one, it picks a free port and updates `.htaccess`.
It moves back to the UID ports once they are free again.

## Server requirements

- CloudLinux alt-nodejs 24 (`/opt/alt/alt-nodejs24`), glibc ≥ 2.34, x86_64.
- Per account: about 650 MB RAM in use (a 1 GB LVE limit is enough), ~20 threads.
- Per account: about 3 GB of free disk space and 270,000 free inodes (n8n is ~255,000 files).
  The installer checks the quota first and stops with a clear message if it is too small.
- mod_proxy allowed for `.htaccess` `[P]` rules.
- Shell access enabled for the cPanel user (cPanel Terminal or SSH).
- Optional: Python 3.13+ (`/opt/alt/python313`) for Python in the Code node.

## Bundles and releases

`build-bundle.sh` builds the bundle in an AlmaLinux 9 x86_64 container (Node 24, same glibc as the
servers) and uploads it to https://dl.hostomega.com (`latest.json`, `versions/<v>.json`,
`bundles/*.tar.gz` with sha256, `python/task-runner-python-<v>.tar.gz`). It runs on a Linux build
server, or on a Mac with podman (`brew install podman`; about 20 minutes on Apple Silicon because
the container is emulated):

```bash
bash build-bundle.sh stable              # build the current stable n8n and upload it
NO_UPLOAD=1 bash build-bundle.sh stable  # build only, files stay in build/out/
```

`publish.sh` pushes this repo and copies `n8n-cpanel.sh` to `dl.hostomega.com/n8n.sh`.
Accounts then update with `~/n8n/n8n-cpanel.sh update`.

## Limits

- Real-time push uses SSE, so live collaboration features are off.
- n8n logs "Running n8n outside a container is deprecated". A future n8n version may require
  Docker; then this method stops working for new versions.
- One n8n per cPanel account.
