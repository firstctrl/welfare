#!/usr/bin/env bash
# Daily TLS certificate check for the Caddy-served prod hosts.
#
# Caddy uses `local_certs` (internal CA): leaf certs live ~12h, the
# intermediate ~7d. On 2026-12-15 an intermediate rollover produced leaf
# certs whose notAfter was BEFORE notBefore, breaking every browser.
# This script catches that and plain expiry.
#
# For each host it fetches the served leaf cert (via 127.0.0.1:443 + SNI,
# so it does not depend on DNS from the server) and fails if:
#   - no certificate could be fetched
#   - notAfter <= notBefore          (inverted dates)
#   - now is outside notBefore..notAfter
#   - fewer than CERT_MIN_HOURS left (Caddy renews well before that)
#
# On failure it logs to syslog (tag: welfare-cert-check), prints to stderr,
# exits 1, and emails CERT_ALERT_EMAIL if set, using the app's own email
# settings from the repo .env (SMTP_* or RESEND_API_KEY).
#
# Install (as root on the prod server), runs daily at 06:00:
#   chmod +x /path/to/welfare/scripts/check-certs.sh
#   echo '0 6 * * * root CERT_ALERT_EMAIL=ops@example.org /path/to/welfare/scripts/check-certs.sh' \
#     > /etc/cron.d/welfare-cert-check
#
# Env overrides:
#   CERT_HOSTS        space-separated hostnames (default: the three in Caddyfile)
#   CERT_CONNECT      host:port to connect to (default: 127.0.0.1:443)
#   CERT_MIN_HOURS    minimum remaining validity in hours (default: 2)
#   CERT_ALERT_EMAIL  recipient for alert emails (unset = no email)
#   ENV_FILE          app env file to read email settings from (default: repo .env)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$SCRIPT_DIR/../.env}"
CERT_HOSTS="${CERT_HOSTS:-welfarems.internal.nacoc.gov.gh api.welfarems.internal.nacoc.gov.gh minio.welfarems.internal.nacoc.gov.gh}"
CERT_CONNECT="${CERT_CONNECT:-127.0.0.1:443}"
CERT_MIN_HOURS="${CERT_MIN_HOURS:-2}"
CERT_ALERT_EMAIL="${CERT_ALERT_EMAIL:-}"

# Read KEY from the environment, falling back to ENV_FILE (no sourcing).
env_get() {
  local key="$1" val="${!1:-}"
  if [[ -z "$val" && -f "$ENV_FILE" ]]; then
    val="$(grep -E "^[[:space:]]*${key}=" "$ENV_FILE" | tail -n1 | cut -d= -f2- \
      | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")"
  fi
  printf '%s' "$val"
}

# Minimal JSON string escaping (backslash, quote, newline, CR, tab).
json_esc() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

now=$(date -u +%s)
min_secs=$(( CERT_MIN_HOURS * 3600 ))
problems=()
report=()

for host in $CERT_HOSTS; do
  pem="$(echo | timeout 15 openssl s_client -connect "$CERT_CONNECT" -servername "$host" 2>/dev/null \
    | openssl x509 2>/dev/null)"
  if [[ -z "$pem" ]]; then
    problems+=("$host: could not fetch certificate from $CERT_CONNECT")
    continue
  fi

  nb_str="$(openssl x509 -noout -startdate <<<"$pem" | cut -d= -f2)"
  na_str="$(openssl x509 -noout -enddate   <<<"$pem" | cut -d= -f2)"
  nb=$(date -u -d "$nb_str" +%s)
  na=$(date -u -d "$na_str" +%s)
  report+=("$host: notBefore=$nb_str notAfter=$na_str")

  if (( na <= nb )); then
    problems+=("$host: INVERTED dates (notAfter $na_str <= notBefore $nb_str)")
  elif (( now < nb )); then
    problems+=("$host: not yet valid (notBefore $nb_str)")
  elif (( now >= na )); then
    problems+=("$host: EXPIRED (notAfter $na_str)")
  elif (( na - now < min_secs )); then
    problems+=("$host: expires in $(( (na - now) / 60 )) min (notAfter $na_str), renewal may be failing")
  fi
done

if (( ${#problems[@]} == 0 )); then
  logger -t welfare-cert-check "OK: ${report[*]}" 2>/dev/null || true
  printf '%s\n' "OK" "${report[@]}"
  exit 0
fi

summary="$(printf '%s\n' "${problems[@]}")"
details="$(printf '%s\n' "${report[@]}")"
for p in "${problems[@]}"; do logger -p user.err -t welfare-cert-check "$p" 2>/dev/null || true; done
printf 'CERT CHECK FAILED on %s\n%s\n\n%s\n' "$(hostname)" "$summary" "$details" >&2

send_alert() {
  [[ -z "$CERT_ALERT_EMAIL" ]] && return 0
  local from subject body provider
  from="$(env_get EMAIL_FROM_ADDRESS)"; from="${from:-noreply@welfare.local}"
  subject="[welfare] TLS certificate check FAILED on $(hostname)"
  body="$(printf '%s\n\n%s\n\nFix: stop caddy, delete /data/caddy/certificates/local in the caddy_data volume (keep pki/), start caddy. Never delete root.crt/root.key.\n' "$summary" "$details")"
  provider="$(env_get EMAIL_PROVIDER)"; provider="${provider:-resend}"

  if [[ "$provider" == "smtp" ]]; then
    local h port user pass url tmp
    h="$(env_get SMTP_HOST)"; port="$(env_get SMTP_PORT)"; port="${port:-587}"
    user="$(env_get SMTP_USER)"; pass="$(env_get SMTP_PASS)"
    [[ -z "$h" ]] && { echo "alert: SMTP_HOST not set, email skipped" >&2; return 1; }
    if [[ "$port" == "465" ]]; then url="smtps://$h:$port"; else url="smtp://$h:$port"; fi
    tmp="$(mktemp)"
    printf 'From: %s\r\nTo: %s\r\nSubject: %s\r\n\r\n%s\r\n' "$from" "$CERT_ALERT_EMAIL" "$subject" "$body" > "$tmp"
    local auth=(); [[ -n "$user" ]] && auth=(--user "$user:$pass")
    curl -sS --ssl --url "$url" "${auth[@]}" --mail-from "$from" --mail-rcpt "$CERT_ALERT_EMAIL" --upload-file "$tmp"
    local rc=$?; rm -f "$tmp"; return $rc
  else
    local key; key="$(env_get RESEND_API_KEY)"
    [[ -z "$key" ]] && { echo "alert: RESEND_API_KEY not set, email skipped" >&2; return 1; }
    local json
    json="$(printf '{"from":"%s","to":["%s"],"subject":"%s","text":"%s"}' \
      "$(json_esc "$from")" "$(json_esc "$CERT_ALERT_EMAIL")" "$(json_esc "$subject")" "$(json_esc "$body")")"
    curl -sS -o /dev/null -w '%{http_code}' -X POST https://api.resend.com/emails \
      -H "Authorization: Bearer $key" -H 'Content-Type: application/json' -d "$json" | grep -q '^2'
  fi
}

send_alert || logger -p user.err -t welfare-cert-check "alert email to $CERT_ALERT_EMAIL failed" 2>/dev/null || true
exit 1
