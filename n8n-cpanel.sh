#!/usr/bin/env bash
# n8n installer and manager for a cPanel account on CloudLinux (no root needed).
#
# n8n runs as a normal background process of the account, listening on 127.0.0.1,
# and Apache reaches it through a reverse proxy rule in the domain's .htaccess.
# A cron job restarts it if it stops (for example after a server reboot).
#
# One-line install:
#   curl -fsSL https://dl.hostomega.com/n8n.sh | bash -s -- install --domain n8n.example.com
#
# Usage:
#   bash n8n-cpanel.sh install --domain n8n.example.com [--db sqlite|postgres]
#                              [--version stable] [--tz Asia/Dhaka] [--memory 512]
#   ~/n8n/n8n-cpanel.sh status|start|stop|restart|logs|update [version]
#   ~/n8n/n8n-cpanel.sh uninstall [--purge]      (--purge also deletes workflows/data)
#
# Files:
#   ~/n8n/                 app (node_modules), this script, n8n.env, logs/
#   ~/.n8n/                n8n data (SQLite database, encryption key, settings)
set -euo pipefail

APP="$HOME/n8n"
ENV_FILE="$APP/n8n.env"
LOG_DIR="$APP/logs"
PID_FILE="$APP/n8n.pid"
CRON_TAG="# n8n-cpanel keepalive"
SELF="$APP/n8n-cpanel.sh"
SCRIPT_URL="${N8N_SCRIPT_URL:-https://dl.hostomega.com/n8n.sh}"

say()  { printf '%s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is not available on this server"; }

usage() { cat <<'EOF2'
n8n installer and manager for a cPanel account (no root needed).

  bash n8n-cpanel.sh install --domain n8n.example.com [--db sqlite|postgres]
                             [--version stable] [--tz Asia/Dhaka] [--memory 512]
  ~/n8n/n8n-cpanel.sh status|start|stop|restart|repair|logs|update [version]
  ~/n8n/n8n-cpanel.sh uninstall [--purge]      (--purge also deletes workflows/data)

One-line install:
  curl -fsSL https://dl.hostomega.com/n8n.sh | bash -s -- install --domain n8n.example.com
EOF2
}

save_self() { # keep a copy of this script in ~/n8n for cron and later commands
  local tmp="$SELF.new"
  if [ -f "$0" ] && grep -q 'n8n-cpanel keepalive' "$0" 2>/dev/null; then
    if [ "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" = "$SELF" ]; then
      # already the installed copy: refresh it from the web when possible (bash keeps reading the old file)
      if curl -fsSL -m 60 "$SCRIPT_URL" -o "$tmp" 2>/dev/null && grep -q 'n8n-cpanel keepalive' "$tmp"; then
        chmod 700 "$tmp"; mv -f "$tmp" "$SELF"
      else rm -f "$tmp"; fi
      return 0
    fi
    cp -f "$0" "$tmp"
  else # run through a pipe (curl ... | bash): fetch the script itself
    curl -fsSL -m 60 "$SCRIPT_URL" -o "$tmp" || { rm -f "$tmp"; die "cannot download $SCRIPT_URL"; }
  fi
  grep -q 'n8n-cpanel keepalive' "$tmp" || { rm -f "$tmp"; die "downloaded script looks wrong"; }
  chmod 700 "$tmp"; mv -f "$tmp" "$SELF"
}

# ---------- Node.js -------------------------------------------------------------

node_bin_dir() { # highest CloudLinux alt-nodejs that satisfies the given major version
  local want="$1" d v best="" bestv=0
  for d in /opt/alt/alt-nodejs*/root/usr/bin; do
    [ -x "$d/node" ] || continue
    v=$("$d/node" -p 'process.versions.node.split(".")[0]' 2>/dev/null) || continue
    if [ "$v" -ge "$want" ] && [ "$v" -gt "$bestv" ]; then best="$d"; bestv="$v"; fi
  done
  [ -n "$best" ] || die "no Node.js >= $want found under /opt/alt (ask your host to enable it)"
  echo "$best"
}

use_node() { # put the right node/npm first in PATH
  local dir
  if [ -f "$ENV_FILE" ] && grep -q '^NODE_DIR=' "$ENV_FILE"; then
    dir=$(sed -n 's/^NODE_DIR=//p' "$ENV_FILE")
  else
    dir=$(node_bin_dir "${1:-24}")
  fi
  export PATH="$dir:$PATH"
}

json() { # json '<js expression on d>'  (reads JSON on stdin; node is our only JSON tool)
  command -v node >/dev/null 2>&1 || use_node
  node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>{const d=JSON.parse(s);const r=('"$1"');if(r!==undefined)console.log(typeof r==="object"?JSON.stringify(r):r)})'
}

# ---------- cPanel helpers ------------------------------------------------------

uapi_json() { uapi --output=json "$@"; }

uapi_ok() { # uapi_ok <module> <function> [k=v ...]  -> exit 1 and print errors when it fails
  local out
  out=$(uapi_json "$@")
  if [ "$(printf '%s' "$out" | json 'd.result.status')" != "1" ]; then
    printf '%s' "$out" | json '(d.result.errors||[]).join("; ")' >&2
    return 1
  fi
}

domain_docroot() { # docroot of a domain in this account, empty if the account does not have it
  uapi_json DomainInfo single_domain_data domain="$1" 2>/dev/null |
    json 'd.result.status==1 && d.result.data ? d.result.data.documentroot : ""'
}

ensure_domain() { # make sure $DOMAIN exists in the account; create it as a subdomain if possible
  local root sub dir
  DOCROOT=$(domain_docroot "$DOMAIN")
  if [ -n "$DOCROOT" ]; then say "Domain $DOMAIN exists, docroot $DOCROOT"; return; fi
  # find an account domain that $DOMAIN is a subdomain of
  root=$(uapi_json DomainInfo list_domains | json '[d.result.data.main_domain,...d.result.data.addon_domains,...d.result.data.parked_domains].join("\n")' |
    while read -r r; do if [ -n "$r" ] && [ "${DOMAIN%.$r}" != "$DOMAIN" ]; then echo "$r"; fi; done | awk '{ print length, $0 }' | sort -rn | head -1 | cut -d' ' -f2)
  [ -n "$root" ] || die "$DOMAIN is not in this account. Add it in cPanel (Domains) first, or use a subdomain of one of your domains."
  sub="${DOMAIN%.$root}"; dir="$DOMAIN"
  say "Creating subdomain $DOMAIN (docroot ~/$dir) ..."
  uapi_ok SubDomain addsubdomain domain="$sub" rootdomain="$root" dir="$dir" || die "could not create subdomain $DOMAIN"
  DOCROOT=$(domain_docroot "$DOMAIN")
  [ -n "$DOCROOT" ] || DOCROOT="$HOME/$dir"
}

setup_postgres() { # creates <user>_n8n database + user; writes DB_* lines to stdout
  local name="${USER}_n8n" pw
  pw=$(openssl rand -base64 30 | tr -dc 'A-Za-z0-9' | head -c 28)
  uapi_ok Postgresql create_database name="$name" >/dev/null 2>&1 || say "  (database $name exists, reusing)" >&2
  uapi_ok Postgresql create_user name="$name" password="$pw" >/dev/null 2>&1 ||
    uapi_ok Postgresql set_password user="$name" password="$pw" || die "could not create PostgreSQL user $name"
  uapi_ok Postgresql grant_all_privileges user="$name" database="$name" || die "could not grant PostgreSQL privileges"
  printf 'DB_TYPE=postgresdb\nDB_POSTGRESDB_HOST=localhost\nDB_POSTGRESDB_PORT=5432\nDB_POSTGRESDB_DATABASE=%s\nDB_POSTGRESDB_USER=%s\nDB_POSTGRESDB_PASSWORD=%s\n' "$name" "$name" "$pw"
}

free_port() {
  local p i
  for i in $(seq 1 50); do
    p=$((20000 + RANDOM % 20000))
    (echo > "/dev/tcp/127.0.0.1/$p") 2>/dev/null || { echo "$p"; return; }
  done
  die "no free local port found"
}

ge_regex() { # ge_regex N -> a regex that matches every integer >= N (LiteSpeed has no numeric compare)
  local n=$1 k=${#1} i d out="[1-9][0-9]{${#1},}|$1"
  for ((i = 0; i < k; i++)); do
    d=${n:i:1}
    [ "$d" -lt 9 ] || continue
    out="$out|${n:0:i}[$((d + 1))-9]"
    [ $((k - i - 1)) -gt 0 ] && out="$out[0-9]{$((k - i - 1))}"
  done
  printf '^(%s)$' "$out"
}

payload_mb() { # N8N_PAYLOAD_SIZE_MAX from n8n.env when it is a whole number, else empty
  sed -n 's/^N8N_PAYLOAD_SIZE_MAX=\([0-9][0-9]*\)$/\1/p' "$ENV_FILE" 2>/dev/null | tail -1
}

write_htaccess() { # reverse proxy from the domain to n8n; keeps .well-known for SSL renewal
  local f="$DOCROOT/.htaccess" mb limit=""
  mkdir -p "$DOCROOT"
  [ -f "$f" ] && ! grep -q 'n8n-cpanel' "$f" && cp -p "$f" "$f.before-n8n"
  # A request body over n8n's limit gets a clear 413 here instead of a 500 from n8n.
  mb=$(payload_mb)
  if [ -n "$mb" ]; then
    limit="# n8n-cpanel payload limit: $mb MB
RewriteCond %{HTTP:Content-Length} $(ge_regex $((mb * 1048576 + 1)))
RewriteRule ^ - [R=413,L]
"
  fi
  cat > "$f" <<EOF
# n8n-cpanel: reverse proxy to n8n on 127.0.0.1:$PORT (managed by ~/n8n/n8n-cpanel.sh)
DirectoryIndex disabled
Options -Indexes
RewriteEngine On
RewriteCond %{HTTPS} !=on
RewriteCond %{REQUEST_URI} !^/\.well-known/
RewriteRule ^ https://%{HTTP_HOST}%{REQUEST_URI} [R=301,L]
${limit}RewriteCond %{REQUEST_URI} !^/\.well-known/
RewriteRule ^(.*)$ http://127.0.0.1:$PORT/\$1 [P,L]
EOF
  chmod 644 "$f"
}

cron_install() { # an account without a crontab makes "crontab -l" fail, which is fine here
  ( { crontab -l 2>/dev/null || true; } | { grep -vF "$CRON_TAG" || true; }
    echo "* * * * * $SELF ensure >/dev/null 2>&1 $CRON_TAG"
    echo "@reboot sleep 60; $SELF ensure >/dev/null 2>&1 $CRON_TAG" ) | crontab -
}
cron_remove() { { crontab -l 2>/dev/null || true; } | { grep -vF "$CRON_TAG" || true; } | crontab - || true; }

# ---------- process control -----------------------------------------------------

is_running() { [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; }

port_busy() { (echo > "/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# Every account gets its own fixed pair of ports, derived from its UID (UIDs are unique on a
# server): main = 20000 + 2*(uid % 10000), task broker = main + 1. A random free port is only
# used when the preferred one is taken by some other program.
uid_port() { echo $(( 20000 + 2 * ($(id -u) % 10000) + ${1:-0} )); }

pick_port() { # pick_port <preferred> <current> <avoid>: preferred if free, else current if free, else random
  local p
  for p in "$1" "${2:-}"; do
    [ -n "$p" ] && [ "$p" != "${3:-}" ] && ! port_busy "$p" && { echo "$p"; return; }
  done
  for p in $(seq 1 20); do p=$(free_port); [ "$p" != "${3:-}" ] && { echo "$p"; return; }; done
  die "no free local port found"
}

set_env() { # set_env KEY VALUE (replace or append in n8n.env)
  if grep -q "^$1=" "$ENV_FILE"; then sed -i "s#^$1=.*#$1=$2#" "$ENV_FILE"; else printf '%s=%s\n' "$1" "$2" >> "$ENV_FILE"; fi
}

ports_check() { # run before every start: make sure our two ports are free, move them if not
  local cur bcur p bp
  cur=$(sed -n 's/^N8N_PORT=//p' "$ENV_FILE")
  bcur=$(sed -n 's/^N8N_RUNNERS_BROKER_PORT=//p' "$ENV_FILE")
  p=$(pick_port "$(uid_port 0)" "$cur")
  bp=$(pick_port "$(uid_port 1)" "$bcur" "$p")
  [ "$bp" = "$bcur" ] || { set_env N8N_RUNNERS_BROKER_PORT "$bp"; say "Task broker port: $bp"; }
  set_env N8N_RUNNERS_BROKER_LISTEN_ADDRESS 127.0.0.1
  if [ "$p" != "$cur" ]; then
    set_env N8N_PORT "$p"; PORT="$p"; say "n8n port: $p"
    DOMAIN=$(sed -n 's/^N8N_HOST=//p' "$ENV_FILE"); DOCROOT=$(domain_docroot "$DOMAIN")
    if [ -n "$DOCROOT" ]; then write_htaccess; say "Proxy rule in $DOCROOT/.htaccess updated"; fi
  fi
}

limit_check() { # run before every start: the 413 rule in .htaccess follows N8N_PAYLOAD_SIZE_MAX
  local mb have
  mb=$(payload_mb)
  DOMAIN=$(sed -n 's/^N8N_HOST=//p' "$ENV_FILE"); DOCROOT=$(domain_docroot "$DOMAIN")
  [ -n "$DOCROOT" ] && grep -q 'n8n-cpanel' "$DOCROOT/.htaccess" 2>/dev/null || return 0
  have=$(sed -n 's/^# n8n-cpanel payload limit: \([0-9]*\) MB$/\1/p' "$DOCROOT/.htaccess")
  [ "$mb" = "$have" ] && return 0
  PORT=$(sed -n 's/^N8N_PORT=//p' "$ENV_FILE")
  write_htaccess; say "Request size limit in $DOCROOT/.htaccess: ${mb:-none} MB"
}

start() {
  [ -f "$ENV_FILE" ] || die "n8n is not installed (no $ENV_FILE)"
  if is_running; then say "n8n is already running (pid $(cat "$PID_FILE"))"; return; fi
  use_node
  ports_check
  limit_check || true
  mkdir -p "$LOG_DIR"
  # keep the log small: rotate at 20 MB, keep one old copy
  [ -f "$LOG_DIR/n8n.log" ] && [ "$(stat -c %s "$LOG_DIR/n8n.log")" -gt 20971520 ] && mv -f "$LOG_DIR/n8n.log" "$LOG_DIR/n8n.log.1"
  ( set -a; . "$ENV_FILE"; set +a
    [ -x "$PY_DIR/.venv/bin/python3" ] && PATH="$PY_DIR/.venv/bin:$PATH"
    cd "$APP"
    exec setsid nohup "$APP/node_modules/.bin/n8n" start >> "$LOG_DIR/n8n.log" 2>&1 < /dev/null ) &
  echo $! > "$PID_FILE"
  say "n8n started (pid $(cat "$PID_FILE")), log: $LOG_DIR/n8n.log"
}

stop() {
  if ! is_running; then say "n8n is not running"; rm -f "$PID_FILE"; return; fi
  local pid; pid=$(cat "$PID_FILE")
  kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  kill -0 "$pid" 2>/dev/null && { kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid"; }
  rm -f "$PID_FILE"; say "n8n stopped"
}

health() { # 0 when n8n answers on its local port
  local port; port=$(sed -n 's/^N8N_PORT=//p' "$ENV_FILE")
  curl -fsS -m 10 "http://127.0.0.1:$port/healthz" >/dev/null 2>&1
}

ensure() { # called by cron: start n8n if it is not running (no output unless something happens)
  [ -f "$ENV_FILE" ] || exit 0
  exec 9>"$APP/.ensure.lock"; flock -n 9 || exit 0
  is_running || start
}

status() {
  local port domain; port=$(sed -n 's/^N8N_PORT=//p' "$ENV_FILE"); domain=$(sed -n 's/^N8N_HOST=//p' "$ENV_FILE")
  use_node
  say "URL:      https://$domain/"
  say "Version:  $(node -p "require('$APP/node_modules/n8n/package.json').version" 2>/dev/null || echo '?')"
  say "Node:     $(node -v)"
  if is_running; then say "Process:  running (pid $(cat "$PID_FILE"))"; else say "Process:  NOT running"; fi
  if health; then say "Health:   OK (127.0.0.1:$port/healthz)"; else say "Health:   not answering on 127.0.0.1:$port"; fi
  say "Data:     $HOME/.n8n ($(du -sh "$HOME/.n8n" 2>/dev/null | cut -f1))"
}

# ---------- install / update / uninstall ---------------------------------------

# Prebuilt bundles (node_modules built for CloudLinux/glibc 2.34) are published here.
# Installing from npm on the account itself needs well over 1 GB of RAM, more than
# most hosting packages allow, so the bundle is the default.
BUNDLE_BASE="${N8N_BUNDLE_BASE:-https://dl.hostomega.com}"

fetch_meta() { # fetch_meta <version|stable>  -> sets B_VERSION B_NODE B_URL B_SHA
  local url meta
  if [ "$1" = stable ] || [ "$1" = latest ]; then url="$BUNDLE_BASE/latest.json"; else url="$BUNDLE_BASE/versions/$1.json"; fi
  meta=$(curl -fsSL -m 30 "$url") || die "no prebuilt bundle for n8n $1 ($url). Available: stable, or ask your host."
  export PATH="$(node_bin_dir 18):$PATH"   # any node can parse JSON
  B_VERSION=$(printf '%s' "$meta" | json 'd.version')
  B_NODE=$(printf '%s' "$meta" | json 'd.node_major')
  B_URL=$(printf '%s' "$meta" | json 'd.url')
  B_SHA=$(printf '%s' "$meta" | json 'd.sha256')
  [ -n "$B_VERSION" ] && [ -n "$B_URL" ] || die "bad bundle metadata at $url"
}

# ---------- Python for the Code node ---------------------------------------------

PY_DIR="$APP/node_modules/@n8n/task-runner-python"

python_bin() { # newest Python >= 3.13 (CloudLinux alt-python or the system one), empty if none
  local c best="" bestv=0 v
  for c in /opt/alt/python3*/bin/python3 "$(command -v python3 2>/dev/null || true)"; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    v=$("$c" -c 'import sys;print(sys.version_info[0]*1000+sys.version_info[1])' 2>/dev/null) || continue
    if [ "$v" -ge 3013 ] && [ "$v" -gt "$bestv" ]; then best="$c"; bestv="$v"; fi
  done
  echo "$best"
}

python_setup() { # optional: n8n's Python runner is not in the npm package, so add it here
  local py ver tgz deps
  if "$PY_DIR/.venv/bin/python" -c 'import websockets' 2>/dev/null; then return 0; fi
  py=$(python_bin)
  if [ -z "$py" ]; then say "Note: no Python 3.13+ on this server, so the Code node runs JavaScript only."; return 0; fi
  ver=$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$APP/node_modules/n8n/package.json" | head -1)
  say "Setting up Python for the Code node ($("$py" -V 2>&1)) ..."
  tgz="$APP/.pyrunner.tar.gz"
  if ! curl -fsSL -m 120 -o "$tgz" "$BUNDLE_BASE/python/task-runner-python-$ver.tar.gz" 2>>"$LOG_DIR/install.log"; then
    rm -f "$tgz"; say "Note: no Python runner published for n8n $ver; the Code node runs JavaScript only."; return 0
  fi
  rm -rf "$PY_DIR"; mkdir -p "$(dirname "$PY_DIR")"
  if tar -xzf "$tgz" -C "$(dirname "$PY_DIR")" && "$py" -m venv "$PY_DIR/.venv" >>"$LOG_DIR/install.log" 2>&1; then
    deps=$("$PY_DIR/.venv/bin/python" -c 'import tomllib,sys;print("\n".join(tomllib.load(open(sys.argv[1],"rb"))["project"]["dependencies"]))' "$PY_DIR/pyproject.toml")
    if printf '%s\n' "$deps" | xargs -d '\n' "$PY_DIR/.venv/bin/python" -m pip install -q --disable-pip-version-check >>"$LOG_DIR/install.log" 2>&1; then
      rm -f "$tgz"; say "Python is ready for the Code node."; return 0
    fi
  fi
  rm -rf "$PY_DIR" "$tgz"
  say "Note: Python setup failed (see $LOG_DIR/install.log); the Code node runs JavaScript only."
}

NEED_MB=3000        # bundle download + unpacked program files
NEED_INODES=270000  # n8n is about 255,000 files

space_check() { # stop early, with a clear message, when the account cannot hold n8n
  [ "${N8N_SKIP_SPACE_CHECK:-0}" = 1 ] && return 0
  local q ml mu il iu free ifree
  q=$(uapi_json Quota get_quota_info 2>/dev/null || true)
  if [ -n "$q" ]; then
    ml=$(printf '%s' "$q" | json 'Math.floor(Number(d.result.data.megabyte_limit)||0)'); mu=$(printf '%s' "$q" | json 'Math.ceil(Number(d.result.data.megabytes_used)||0)')
    il=$(printf '%s' "$q" | json 'Math.floor(Number(d.result.data.inode_limit)||0)');    iu=$(printf '%s' "$q" | json 'Math.ceil(Number(d.result.data.inodes_used)||0)')
    if [ "${ml:-0}" -gt 0 ] && [ $((ml - mu)) -lt "$NEED_MB" ]; then
      die "not enough disk quota: n8n needs about $NEED_MB MB free, this account has $((ml - mu)) MB left of $ml MB. Free some space or ask your hosting company for a bigger plan."
    fi
    if [ "${il:-0}" -gt 0 ] && [ $((il - iu)) -lt "$NEED_INODES" ]; then
      die "not enough file (inode) quota: n8n needs about $NEED_INODES files, this account can create $((il - iu)) more (limit $il). Ask your hosting company to raise the inode limit."
    fi
  fi
  free=$(df -Pm "$HOME" 2>/dev/null | awk 'NR==2 {print $4}'); ifree=$(df -Pi "$HOME" 2>/dev/null | awk 'NR==2 {print $4}')
  if [ -n "$free" ] && [ "$free" -lt "$NEED_MB" ]; then die "the server disk has only $free MB free; n8n needs about $NEED_MB MB"; fi
  if [ -n "$ifree" ] && [ "$ifree" -gt 0 ] && [ "$ifree" -lt "$NEED_INODES" ]; then die "the server disk has too few free inodes for n8n"; fi
  return 0
}

bundle_install() { # download, verify and unpack the bundle for $B_VERSION into $APP
  local tgz="$APP/.download.tar.gz" stage="$APP/.stage"
  space_check
  say "Downloading n8n $B_VERSION bundle ..."
  curl -fSL --retry 3 -m 1800 -o "$tgz" "$B_URL" 2>>"$LOG_DIR/install.log" || die "download failed: $B_URL"
  [ "$(sha256sum "$tgz" | cut -d' ' -f1)" = "$B_SHA" ] || { rm -f "$tgz"; die "checksum mismatch for $B_URL"; }
  say "Unpacking ..."
  rm -rf "$stage"; mkdir -p "$stage"
  tar -xzf "$tgz" -C "$stage" || die "could not unpack the bundle (disk quota?)"
  rm -f "$tgz"
  rm -rf "$APP/node_modules.old"
  [ -d "$APP/node_modules" ] && mv "$APP/node_modules" "$APP/node_modules.old"
  mv "$stage/n8n/node_modules" "$APP/node_modules"
  cp -f "$stage/n8n/package.json" "$APP/package.json"
  rm -rf "$stage" "$APP/node_modules.old" "$APP/package-lock.json"
  say "Installed n8n $B_VERSION"
  python_setup
}

install() {
  local db=sqlite version=stable tz="Asia/Dhaka" mem=512
  DOMAIN=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --domain) DOMAIN="$2"; shift 2;;
      --db) db="$2"; shift 2;;
      --version) version="$2"; shift 2;;
      --tz) tz="$2"; shift 2;;
      --memory) mem="$2"; shift 2;;
      *) die "unknown option $1";;
    esac
  done
  if [ -f "$ENV_FILE" ]; then repair "$DOMAIN" "$version"; return; fi
  [ -n "$DOMAIN" ] || die "use --domain n8n.example.com"
  case "$db" in sqlite|postgres) ;; *) die "--db must be sqlite or postgres";; esac
  need uapi; need crontab; need curl; need openssl

  fetch_meta "$version"
  local nodedir; nodedir=$(node_bin_dir "$B_NODE")
  say "n8n $B_VERSION needs Node $B_NODE; using $nodedir"
  export PATH="$nodedir:$PATH"

  mkdir -p "$APP" "$LOG_DIR"; chmod 700 "$APP"
  save_self

  ensure_domain
  PORT=$(pick_port "$(uid_port 0)")
  BROKER_PORT=$(pick_port "$(uid_port 1)" "" "$PORT")

  local dbenv=""
  if [ "$db" = postgres ]; then say "Creating PostgreSQL database ..."; dbenv=$(setup_postgres); fi

  bundle_install

  umask 077
  cat > "$ENV_FILE" <<EOF
# n8n settings (managed by n8n-cpanel.sh). Restart after editing: ~/n8n/n8n-cpanel.sh restart
NODE_DIR=$nodedir
N8N_HOST=$DOMAIN
N8N_PROTOCOL=https
N8N_PORT=$PORT
N8N_RUNNERS_BROKER_PORT=$BROKER_PORT
N8N_RUNNERS_BROKER_LISTEN_ADDRESS=127.0.0.1
N8N_LISTEN_ADDRESS=127.0.0.1
WEBHOOK_URL=https://$DOMAIN/
N8N_EDITOR_BASE_URL=https://$DOMAIN/
N8N_PROXY_HOPS=1
N8N_PUSH_BACKEND=sse
N8N_ENCRYPTION_KEY=$(openssl rand -hex 32)
GENERIC_TIMEZONE=$tz
TZ=$tz
N8N_DIAGNOSTICS_ENABLED=false
EXECUTIONS_DATA_PRUNE=true
EXECUTIONS_DATA_MAX_AGE=168
N8N_RUNNERS_MAX_CONCURRENCY=2
N8N_RUNNERS_STDLIB_ALLOW=*
NODE_FUNCTION_ALLOW_BUILTIN=*
NODE_ENV=production
N8N_RELEASE_TYPE=stable
N8N_PAYLOAD_SIZE_MAX=8
N8N_RESTRICT_FILE_ACCESS_TO=$HOME/n8n-files
UV_THREADPOOL_SIZE=2
NODE_OPTIONS=--max-old-space-size=$mem
${dbenv}
EOF
  umask 022

  mkdir -p "$HOME/n8n-files"
  write_htaccess
  start
  cron_install
  wait_ready "Open it in your browser and create the owner account."
}

wait_ready() { # wait_ready <extra line to print on success>
  say "Waiting for n8n to come up ..."
  local i; for i in $(seq 1 60); do health && break; sleep 3; done
  if health; then
    say ""
    say "n8n is running: https://$DOMAIN/"
    say "$1"
    say "If the browser warns about the certificate, wait until cPanel AutoSSL has issued one"
    say "(the domain must already point to this server)."
  else
    say "n8n did not answer yet. Check: ~/n8n/n8n-cpanel.sh status   and   tail -50 $LOG_DIR/n8n.log"
  fi
}

env_defaults() { # settings added after the first release: add each one unless the owner already set it
  local kv k
  for kv in 'N8N_RUNNERS_STDLIB_ALLOW=*' 'NODE_FUNCTION_ALLOW_BUILTIN=*' \
            'NODE_ENV=production' 'N8N_RELEASE_TYPE=stable' \
            'N8N_PAYLOAD_SIZE_MAX=8' "N8N_RESTRICT_FILE_ACCESS_TO=$HOME/n8n-files"; do
    k=${kv%%=*}
    grep -q "^$k=" "$ENV_FILE" || set_env "$k" "${kv#*=}"
  done
  mkdir -p "$HOME/n8n-files"
}

repair() { # repair [requested domain] [version]: re-run of install on an existing install
  local want="${1:-}" version="${2:-stable}" nodedir
  DOMAIN=$(sed -n 's/^N8N_HOST=//p' "$ENV_FILE")
  PORT=$(sed -n 's/^N8N_PORT=//p' "$ENV_FILE")
  need uapi; need crontab; need curl
  local before; before=$(cksum < "$SELF" 2>/dev/null || true)
  save_self
  if [ "${N8N_REEXEC:-0}" != 1 ] && [ "$(cksum < "$SELF")" != "$before" ]; then
    say "Installer updated; continuing with the new version."
    N8N_REEXEC=1 exec bash "$SELF" install ${want:+--domain "$want"} --version "$version"
  fi
  if [ -n "$want" ] && [ "$want" != "$DOMAIN" ]; then
    say "n8n is installed for $DOMAIN; moving it to $want (workflows and data are kept)."
    restore_htaccess "$DOMAIN"
    DOMAIN="$want"; ensure_domain
    sed -i -e "s#^N8N_HOST=.*#N8N_HOST=$DOMAIN#" -e "s#^WEBHOOK_URL=.*#WEBHOOK_URL=https://$DOMAIN/#" \
           -e "s#^N8N_EDITOR_BASE_URL=.*#N8N_EDITOR_BASE_URL=https://$DOMAIN/#" "$ENV_FILE"
  else
    say "n8n is already installed for $DOMAIN: updating the script, checking the setup and restarting."
  fi
  nodedir=$(sed -n 's/^NODE_DIR=//p' "$ENV_FILE")
  if [ ! -x "$nodedir/node" ]; then # Node path changed on the server
    nodedir=$(node_bin_dir 24); sed -i "s#^NODE_DIR=.*#NODE_DIR=$nodedir#" "$ENV_FILE"; say "Node path updated: $nodedir"
  fi
  export PATH="$nodedir:$PATH"
  if [ ! -x "$APP/node_modules/.bin/n8n" ]; then
    say "n8n program files are missing; downloading them again."
    fetch_meta "$version"; bundle_install
  fi
  DOCROOT=$(domain_docroot "$DOMAIN")
  if [ -n "$DOCROOT" ] && ! grep -q "127.0.0.1:$PORT/" "$DOCROOT/.htaccess" 2>/dev/null; then
    say "Proxy rule in $DOCROOT/.htaccess was missing or wrong; writing it again."
    write_htaccess
  fi
  python_setup
  env_defaults
  cron_install >/dev/null
  stop >/dev/null 2>&1 || true
  start
  wait_ready "Your workflows and data in ~/.n8n are unchanged."
}

update() {
  local version="${1:-stable}"
  fetch_meta "$version"
  local nodedir; nodedir=$(node_bin_dir "$B_NODE")
  sed -i "s#^NODE_DIR=.*#NODE_DIR=$nodedir#" "$ENV_FILE"
  space_check   # before stopping anything
  say "Backing up ~/.n8n to ~/n8n-data-backup-$(date +%Y%m%d%H%M).tar.gz ..."
  tar -czf "$HOME/n8n-data-backup-$(date +%Y%m%d%H%M).tar.gz" -C "$HOME" .n8n
  stop
  bundle_install
  start
  # refresh this script too (bash keeps reading the old file, so replacing it is safe)
  if curl -fsSL -m 60 "$SCRIPT_URL" -o "$SELF.new" 2>/dev/null && grep -q 'n8n-cpanel keepalive' "$SELF.new"; then
    chmod 700 "$SELF.new"; mv -f "$SELF.new" "$SELF"
  else rm -f "$SELF.new"; fi
}

restore_htaccess() { # put back the domain's .htaccess from before n8n
  local docroot; [ -n "${1:-}" ] || return 0
  docroot=$(domain_docroot "$1")
  if [ -n "$docroot" ] && grep -q 'n8n-cpanel' "$docroot/.htaccess" 2>/dev/null; then
    if [ -f "$docroot/.htaccess.before-n8n" ]; then mv -f "$docroot/.htaccess.before-n8n" "$docroot/.htaccess"; else rm -f "$docroot/.htaccess"; fi
  fi
}

uninstall() {
  stop; cron_remove
  restore_htaccess "$(sed -n 's/^N8N_HOST=//p' "$ENV_FILE" 2>/dev/null || true)"
  rm -rf "$APP/node_modules" "$APP/package.json" "$APP/package-lock.json"
  if [ "${1:-}" = "--purge" ]; then
    rm -rf "$HOME/.n8n" "$APP"
    say "n8n and its data were removed. (A PostgreSQL database, if used, is kept: delete it in cPanel.)"
  else
    say "n8n was removed. Your data is kept in ~/.n8n and the settings in $ENV_FILE."
  fi
}

case "${1:-}" in
  install)   shift; install "$@";;
  repair)    [ -f "$ENV_FILE" ] || die "n8n is not installed"; repair "" "${2:-stable}";;
  start)     start;;
  stop)      stop;;
  restart)   stop; start;;
  status)    status;;
  ensure)    ensure;;
  cron)      cron_install; crontab -l;;
  logs)      tail -n "${2:-100}" "$LOG_DIR/n8n.log";;
  update)    update "${2:-stable}";;
  uninstall) uninstall "${2:-}";;
  *) usage; exit 1;;
esac
