#!/usr/bin/env bash
# End-to-end check of `install.sh --local` against a real image. Needs a working Docker.
#
#   docker build -t iexcat:dev . && bash test/deploy/local_install_test.sh [image]
set -euo pipefail

IMAGE="${1:-iexcat:dev}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
JAR="$WORK/cookies"

cleanup() {
  (cd "$WORK/iexcat-data" 2>/dev/null && docker compose down -v >/dev/null 2>&1) || true
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

cd "$WORK"
IEXCAT_PASSWORD=test-pass "$REPO/install.sh" --local --image "$IMAGE"

[ "$(curl -fsS http://127.0.0.1:4000/healthz)" = ok ] || fail "/healthz did not return ok"

# Sign in with the installer's password (via localhost, where curl sends secure cookies over http).
page="$(curl -fsS -c "$JAR" http://localhost:4000/login)"
csrf="$(printf '%s' "$page" | sed -n 's/.*name="_csrf_token"[^>]*value="\([^"]*\)".*/\1/p' | head -n 1)"
[ -n "$csrf" ] || fail "no CSRF token on /login"

response="$(curl -sS -b "$JAR" -c "$JAR" -o /dev/null -w '%{http_code} %{redirect_url}' \
  --data-urlencode "_csrf_token=$csrf" --data-urlencode "password=test-pass" \
  http://localhost:4000/login)"
case "$response" in
  "302 http://localhost:4000/") ;;
  *) fail "POST /login returned '$response', expected a 302 to /" ;;
esac

# A rerun keeps the secrets.
before="$(grep '^SECRET_KEY_BASE=' "$WORK/iexcat-data/.env")"
"$REPO/install.sh" --local --image "$IMAGE" >/dev/null
[ "$before" = "$(grep '^SECRET_KEY_BASE=' "$WORK/iexcat-data/.env")" ] || fail "rerun changed SECRET_KEY_BASE"

echo "PASS: local install, /healthz, sign-in and rerun"
