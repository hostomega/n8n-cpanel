# n8n for cPanel accounts

Runs [n8n](https://n8n.io) inside a normal cPanel/CloudLinux account: no root, no Docker.
Apache proxies the domain to n8n on 127.0.0.1 through `.htaccess`, and a cron job keeps it running.

## Install (one command, as the cPanel user over SSH)

```bash
curl -fsSL https://dl.hostomega.com/n8n.sh | bash -s -- install --domain n8n.example.com
```

The same script from GitHub:

```bash
curl -fsSL https://raw.githubusercontent.com/hostomega/n8n-cpanel/main/n8n-cpanel.sh | bash -s -- install --domain n8n.example.com
```

Options: `--db sqlite|postgres` (default sqlite), `--version 2.49.9` (default: latest bundle),
`--tz Asia/Dhaka`, `--memory 512` (Node heap MB).

- The domain must point to the server. The subdomain is created if missing; SSL comes from AutoSSL.
- Install takes 2–3 minutes: a prebuilt bundle (~400 MB) is downloaded, nothing is compiled.
- Then open the domain in a browser and create the owner account right away.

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
| crontab | `*/5 ensure` and `@reboot` keepalive |

## Ports

Each account gets its own pair of local ports from its UID (unique per server):
n8n on `20000 + 2*(uid % 10000)` and the task broker on the next port. Before every start the
script checks both; if another program holds one, it picks a free port and updates `.htaccess`.
It moves back to the UID ports once they are free again.

## Server requirements

- CloudLinux alt-nodejs 24 (`/opt/alt/alt-nodejs24`), glibc ≥ 2.34, x86_64.
- Per account: about 650 MB RAM in use (a 1 GB LVE limit is enough), ~20 threads.
- mod_proxy allowed for `.htaccess` `[P]` rules, SSH access for the user.

## Bundles and releases

`build-bundle.sh` builds the bundle in an AlmaLinux 9 container (Node 24, same glibc as the servers)
and uploads it to https://dl.hostomega.com (`latest.json`, `versions/<v>.json`, `bundles/*.tar.gz`
with sha256). `publish.sh` pushes this repo and copies `n8n-cpanel.sh` to `dl.hostomega.com/n8n.sh`.

## Limits

- Real-time push uses SSE, so live collaboration features are off.
- n8n logs "Running n8n outside a container is deprecated". A future n8n version may require
  Docker; then this method stops working for new versions.
- One n8n per cPanel account.
