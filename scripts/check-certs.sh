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
# exits 1, and emails CERT_ALERT_EMAIL if set, using the email settings
# saved in the app (Settings > Email, Mongo `configs` collection), read via
# `docker exec` into the Mongo container. Same rule as the API: provider
# "resend" uses RESEND_API_KEY, anything else uses SMTP (OUTLOOK_* keys).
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
#   MONGO_CONTAINER   Mongo container holding app settings (default: welfare-mongodb)
#   MONGO_DB          database name (default: welfare)

set -uo pipefail

MONGO_CONTAINER="${MONGO_CONTAINER:-welfare-mongodb}"
MONGO_DB="${MONGO_DB:-welfare}"
CERT_HOSTS="${CERT_HOSTS:-welfarems.internal.nacoc.gov.gh api.welfarems.internal.nacoc.gov.gh minio.welfarems.internal.nacoc.gov.gh}"
CERT_CONNECT="${CERT_CONNECT:-127.0.0.1:443}"
CERT_MIN_HOURS="${CERT_MIN_HOURS:-2}"
CERT_ALERT_EMAIL="${CERT_ALERT_EMAIL:-}"

# Load the app's email settings from Mongo into CFG[key]=value.
# Uses the container's own root credentials, so nothing secret is passed here.
declare -A CFG=()
load_email_config() {
  local out key val
  out="$(docker exec "$MONGO_CONTAINER" sh -c \
    'mongosh --quiet -u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin "$1" --eval "
      db.configs.find({ key: { \$in: [\"EMAIL_PROVIDER\",\"EMAIL_FROM_ADDRESS\",\"EMAIL_FROM_NAME\",\"RESEND_API_KEY\",\"OUTLOOK_HOST\",\"OUTLOOK_PORT\",\"OUTLOOK_USERNAME\",\"OUTLOOK_PASSWORD\"] } })
        .forEach(d => print(d.key + \"\t\" + String(d.value).replace(/[\r\n]/g, \"\")))"' \
    _ "$MONGO_DB" 2>&1)" || { echo "alert: could not read email settings from $MONGO_CONTAINER: $out" >&2; return 1; }
  while IFS=$'\t' read -r key val; do
    [[ -n "$key" ]] && CFG["$key"]="$val"
  done <<<"$out"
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
  load_email_config || return 1
  local from from_name subject body provider
  from="${CFG[EMAIL_FROM_ADDRESS]:-noreply@welfare.local}"
  from_name="${CFG[EMAIL_FROM_NAME]:-Welfare System}"
  subject="[welfare] TLS certificate check FAILED on $(hostname)"
  body="$(printf '%s\n\n%s\n\nFix: stop caddy, delete /data/caddy/certificates/local in the caddy_data volume (keep pki/), start caddy. Never delete root.crt/root.key.\n' "$summary" "$details")"
  provider="${CFG[EMAIL_PROVIDER]:-outlook365}"

  if [[ "$provider" != "resend" ]]; then
    # Same transport as the API: OUTLOOK_* host/port, STARTTLS required (465 = implicit TLS).
    local h port user pass url msg cfg rc
    h="${CFG[OUTLOOK_HOST]:-smtp.office365.com}"; port="${CFG[OUTLOOK_PORT]:-587}"
    user="${CFG[OUTLOOK_USERNAME]:-}"; pass="${CFG[OUTLOOK_PASSWORD]:-}"
    if [[ "$port" == "465" ]]; then url="smtps://$h:$port"; else url="smtp://$h:$port"; fi
    msg="$(mktemp)"; cfg="$(mktemp)"; chmod 600 "$cfg"
    printf 'From: "%s" <%s>\nTo: %s\nSubject: %s\nDate: %s\n\n%s\n' \
      "$from_name" "$from" "$CERT_ALERT_EMAIL" "$subject" "$(date -R)" "$body" > "$msg"
    # Credentials go in a 0600 curl config file, not on the command line (ps-visible).
    if [[ -n "$user" ]]; then
      local u="${user//\\/\\\\}" p="${pass//\\/\\\\}"
      printf 'user = "%s:%s"\n' "${u//\"/\\\"}" "${p//\"/\\\"}" > "$cfg"
    fi
    curl -sS --ssl-reqd --crlf --config "$cfg" --url "$url" \
      --mail-from "$from" --mail-rcpt "$CERT_ALERT_EMAIL" --upload-file "$msg"
    rc=$?; rm -f "$msg" "$cfg"
    (( rc == 0 )) || echo "alert: SMTP send via $h:$port failed (curl exit $rc)" >&2
    return $rc
  else
    local key="${CFG[RESEND_API_KEY]:-}"
    [[ -z "$key" ]] && { echo "alert: RESEND_API_KEY not set in Settings, email skipped" >&2; return 1; }
    local json
    json="$(printf '{"from":"%s","to":["%s"],"subject":"%s","text":"%s"}' \
      "$(json_esc "$from")" "$(json_esc "$CERT_ALERT_EMAIL")" "$(json_esc "$subject")" "$(json_esc "$body")")"
    curl -sS -o /dev/null -w '%{http_code}' -X POST https://api.resend.com/emails \
      -H "Authorization: Bearer $key" -H 'Content-Type: application/json' -d "$json" | grep -q '^2'
  fi
}

if send_alert; then
  [[ -n "$CERT_ALERT_EMAIL" ]] && echo "alert email sent to $CERT_ALERT_EMAIL" >&2
else
  logger -p user.err -t welfare-cert-check "alert email to $CERT_ALERT_EMAIL failed" 2>/dev/null || true
fi
exit 1
