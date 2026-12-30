#!/usr/bin/env bash
# iexcat installer. Rerun it any time to update; secrets and settings are kept.
#
#   Server (Linux, as root):  curl -fsSL https://raw.githubusercontent.com/zaalipro/iexcat/main/install.sh | sudo bash
#   Local (Linux or macOS):   ./install.sh --local        -> http://localhost:4000, data in ./iexcat-data
#
# Skip the prompts with IEXCAT_PASSWORD, IEXCAT_DOMAIN and IEXCAT_PORT.
# Use another image with --image <ref> (or IEXCAT_IMAGE), e.g. ghcr.io/zaalipro/iexcat:feat-iexcat-v1.
# --build builds the image from source instead of pulling it; this also happens
# automatically when the prebuilt image can't be pulled.
set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/zaalipro/iexcat/main"
DEFAULT_IMAGE="ghcr.io/zaalipro/iexcat:latest"
SOURCE_IMAGE="iexcat:local"
SOURCE_GIT="https://github.com/zaalipro/iexcat.git#main"
MODE=server
BUILD=""
IMAGE="${IEXCAT_IMAGE:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --local) MODE=local ;;
    --image) IMAGE="${2:?--image needs a value}"; shift ;;
    --build) BUILD=yes ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

say() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required."; }

# Files come from the checkout next to this script, or from GitHub when piped through curl.
SRC_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
fetch() { # fetch <path in repo> <destination>
  if [ -n "$SRC_DIR" ] && [ -f "$SRC_DIR/$1" ]; then
    cp "$SRC_DIR/$1" "$2"
  else
    curl -fsSL "$REPO_RAW/$1" -o "$2"
  fi
}

# .env values are always written single-quoted, so Compose reads them literally.
env_get() { # env_get <name> -> value from an existing .env, or nothing
  if [ -f "$DIR/.env" ]; then sed -n "s/^$1='\(.*\)'\$/\1/p" "$DIR/.env" | head -n 1; fi
}

ask() { # ask <prompt> [silent] -> reads one line from the terminal
  [ -r /dev/tty ] || die "No terminal to ask on. Set IEXCAT_PASSWORD (and IEXCAT_DOMAIN or IEXCAT_PORT)."
  local answer
  if [ "${2:-}" = silent ]; then
    IFS= read -r -s -p "$1" answer </dev/tty || die "No terminal to ask on. Set IEXCAT_PASSWORD (and IEXCAT_DOMAIN or IEXCAT_PORT)."
    printf '\n' >/dev/tty
  else
    IFS= read -r -p "$1" answer </dev/tty || die "No terminal to ask on. Set IEXCAT_PASSWORD (and IEXCAT_DOMAIN or IEXCAT_PORT)."
  fi
  printf '%s' "$answer"
}

# 1. Docker and the install directory.
need curl
need openssl
if [ "$MODE" = server ]; then
  [ "$(uname -s)" = Linux ] || die "Server mode runs on Linux. On a Mac use: ./install.sh --local"
  [ "$(id -u)" -eq 0 ] || die "Run as root, for example: curl -fsSL $REPO_RAW/install.sh | sudo bash"
  if ! command -v docker >/dev/null 2>&1; then
    say "Installing Docker..."
    curl -fsSL https://get.docker.com | sh
  fi
  DIR=/opt/iexcat
else
  command -v docker >/dev/null 2>&1 || die "Docker is required. Install Docker Desktop, start it, and run this again."
  DIR="$PWD/iexcat-data"
fi
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required (docker compose)."
mkdir -p "$DIR/data"
cd "$DIR"

# 2. Settings: keep what an earlier run wrote unless overridden.
IMAGE="${IMAGE:-$(env_get IEXCAT_IMAGE)}"
IMAGE="${IMAGE:-$DEFAULT_IMAGE}"
SECRET_KEY_BASE="$(env_get SECRET_KEY_BASE)"
SECRET_KEY_BASE="${SECRET_KEY_BASE:-$(openssl rand -base64 48 | tr -d '\n')}"
ENCRYPTION_KEY="$(env_get IEXCAT_ENCRYPTION_KEY)"
# A new key would make every stored provider key unreadable.
if [ -z "$ENCRYPTION_KEY" ] && grep -qs '^IEXCAT_ENCRYPTION_KEY=' .env; then
  die "Could not read IEXCAT_ENCRYPTION_KEY from $DIR/.env. Its value must be in single quotes, as the installer writes it."
fi
ENCRYPTION_KEY="${ENCRYPTION_KEY:-$(openssl rand -base64 32 | tr -d '\n')}"
PASSWORD_HASH="$(env_get IEXCAT_PASSWORD_HASH)"

PASSWORD="${IEXCAT_PASSWORD:-}"
if [ -z "$PASSWORD" ] && [ -z "$PASSWORD_HASH" ]; then
  while :; do
    PASSWORD="$(ask "Choose a password: " silent)"
    [ -n "$PASSWORD" ] || { say "The password can't be empty."; continue; }
    [ "$PASSWORD" = "$(ask "Type it again: " silent)" ] && break
    say "The passwords don't match. Try again."
  done
fi

if [ "$MODE" = server ]; then
  if [ -f .env ]; then
    DOMAIN="${IEXCAT_DOMAIN-$(env_get IEXCAT_DOMAIN)}"
  elif [ -z "${IEXCAT_DOMAIN+set}" ] && [ -n "${IEXCAT_PORT:-}" ]; then
    DOMAIN="" # IEXCAT_PORT alone chooses the IP address.
  else
    DOMAIN="${IEXCAT_DOMAIN-$(ask "Domain (leave empty to use this server's IP address): ")}"
  fi
  case "$DOMAIN" in *[!A-Za-z0-9.-]*) die "That doesn't look like a domain: $DOMAIN" ;; esac
  if [ -n "$DOMAIN" ]; then
    PORT=443
    HOST="$DOMAIN"
    PUBLIC_IP=""
  else
    PORT="${IEXCAT_PORT:-$(env_get IEXCAT_PUBLIC_PORT)}"
    if [ -z "$PORT" ]; then
      PORT="$(ask "Port [8443]: ")"
      PORT="${PORT:-8443}"
    fi
    # Asked afresh each run (the IP may have changed); the saved one stands in if that fails.
    PUBLIC_IP="${IEXCAT_PUBLIC_IP:-$(curl -fsS4 https://api.ipify.org || env_get IEXCAT_PUBLIC_IP)}"
    [ -n "$PUBLIC_IP" ] || die "Could not find this server's public IP. Set IEXCAT_PUBLIC_IP."
    HOST="$PUBLIC_IP"
  fi
  SCHEME=https
  URL="https://$HOST"
  [ "$PORT" = 443 ] || URL="$URL:$PORT"
else
  DOMAIN=""
  PUBLIC_IP=""
  HOST=localhost
  PORT=4000
  SCHEME=http
  URL="http://localhost:4000"
fi
case "$PORT" in *[!0-9]* | "") die "The port must be a number." ;; esac
# Caddy needs port 80 for the Let's Encrypt HTTP challenge and the http->https redirect.
[ "$MODE" = local ] || [ "$PORT" != 80 ] || die "Port 80 is needed for the certificate. Choose another port."

# 3. Image and password hash (hashed by the image itself; the password travels in the environment).
# The prebuilt image is pulled; if it can't be (not published yet, or the package is
# private), iexcat is built from source. An image that only exists on this machine
# (e.g. --image iexcat:dev) is used as is.
build_image() {
  IMAGE="$SOURCE_IMAGE"
  say "Building iexcat from source. This takes a few minutes the first time..."
  if [ -n "$SRC_DIR" ] && [ -f "$SRC_DIR/Dockerfile" ]; then
    docker build -t "$IMAGE" "$SRC_DIR"
  else
    docker build -t "$IMAGE" "$SOURCE_GIT"
  fi
}
# A source build is redone on every rerun (that's how it updates) unless the prebuilt image works now.
[ "$IMAGE" != "$SOURCE_IMAGE" ] || IMAGE="$DEFAULT_IMAGE"
if [ -n "$BUILD" ]; then
  build_image
else
  say "Pulling $IMAGE..."
  if docker pull "$IMAGE"; then
    :
  elif [ "$IMAGE" = "$DEFAULT_IMAGE" ]; then
    say "The prebuilt image isn't available, so iexcat will be built from source."
    build_image
  elif docker image inspect "$IMAGE" >/dev/null 2>&1; then
    say "Using the local image $IMAGE."
  else
    die "Could not pull $IMAGE."
  fi
fi
if [ -n "$PASSWORD" ]; then
  PASSWORD_HASH="$(PW="$PASSWORD" SECRET_KEY_BASE="$SECRET_KEY_BASE" IEXCAT_ENCRYPTION_KEY="$ENCRYPTION_KEY" \
    docker run --rm -e PW -e SECRET_KEY_BASE -e IEXCAT_ENCRYPTION_KEY "$IMAGE" \
    bin/iexcat eval 'IO.puts(Iexcat.Release.hash_password(System.get_env("PW")))' | tail -n 1)" || PASSWORD_HASH=""
  case "$PASSWORD_HASH" in '$argon2id$'*) ;; *) die "Could not hash the password with $IMAGE." ;; esac
fi

# 4. Config files.
umask 077
cat >.env <<EOF
SECRET_KEY_BASE='$SECRET_KEY_BASE'
IEXCAT_ENCRYPTION_KEY='$ENCRYPTION_KEY'
IEXCAT_PASSWORD_HASH='$PASSWORD_HASH'
IEXCAT_IMAGE='$IMAGE'
PHX_HOST='$HOST'
PHX_SCHEME='$SCHEME'
IEXCAT_PUBLIC_PORT='$PORT'
IEXCAT_DOMAIN='$DOMAIN'
IEXCAT_PUBLIC_IP='$PUBLIC_IP'
IEXCAT_UID='$(id -u)'
IEXCAT_GID='$(id -g)'
EOF
umask 022

old_caddyfile=""
if [ "$MODE" = server ]; then
  fetch docker-compose.yml docker-compose.yml
  [ ! -f Caddyfile ] || old_caddyfile="$(cat Caddyfile)"
  if [ -n "$DOMAIN" ]; then fetch deploy/Caddyfile.domain Caddyfile; else fetch deploy/Caddyfile.ip Caddyfile; fi
  chown 1000:1000 data
else
  fetch docker-compose.local.yml docker-compose.yml
fi

# 5. Start and wait for the health check.
if [ "$MODE" = server ]; then docker compose pull caddy; fi
docker compose up -d --remove-orphans
# Caddy doesn't watch its config: on a rerun, restart it if the Caddyfile changed
# (e.g. back from the self-signed fallback to Let's Encrypt).
if [ -n "$old_caddyfile" ] && [ "$old_caddyfile" != "$(cat Caddyfile)" ]; then docker compose restart caddy; fi
say "Starting iexcat..."
healthy=""
for _ in $(seq 1 60); do
  # </dev/null: exec forwards stdin, which would eat the rest of this script under `curl | bash`.
  if docker compose exec -T app curl -fsS http://localhost:4000/healthz </dev/null >/dev/null 2>&1; then
    healthy=yes
    break
  fi
  sleep 2
done
[ -n "$healthy" ] || die "iexcat did not become healthy. See: cd $DIR && docker compose logs app"
# A password given here replaces one changed in Settings (which signs every device out).
if [ -n "$PASSWORD" ]; then
  docker compose exec -T app bin/iexcat eval 'Iexcat.Release.reset_password()' </dev/null >/dev/null ||
    die "Could not reset the password. See: cd $DIR && docker compose logs app"
fi

# 6. IP mode: fall back to a self-signed certificate if Let's Encrypt can't issue one.
if [ "$MODE" = server ] && [ -z "$DOMAIN" ]; then
  say "Getting a certificate for $PUBLIC_IP..."
  cert=""
  for _ in $(seq 1 40); do
    if curl -fsS --connect-to "$PUBLIC_IP:$PORT:127.0.0.1:$PORT" "$URL/healthz" >/dev/null 2>&1; then
      cert=yes
      break
    fi
    sleep 3
  done
  if [ -z "$cert" ]; then
    printf '{\n\tdefault_sni {$IEXCAT_PUBLIC_IP}\n}\n\nhttps://{$IEXCAT_PUBLIC_IP}:{$IEXCAT_PUBLIC_PORT} {\n\ttls internal\n\treverse_proxy app:4000 {\n\t\theader_up X-Forwarded-Port {http.request.port}\n\t}\n}\n' >Caddyfile
    docker compose restart caddy
    say ""
    say "Let's Encrypt could not issue a certificate for $PUBLIC_IP. Check that port 80 is open, then run this again."
    say "For now iexcat uses a self-signed certificate: your browser will warn you, and you can continue past the warning."
  fi
fi

say ""
say "iexcat is running at $URL"
say "Config and data: $DIR"
