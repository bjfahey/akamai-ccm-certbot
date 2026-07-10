#!/usr/bin/env bash
#
# ccm-certbot.sh — Bring your own ACME certificate (Let's Encrypt, ZeroSSL, or
# DigiCert) to Akamai Cloud Certificate Manager (CCM), using certbot for the
# ACME order. Pick the CA with the CA env var (see the CA / ACME block below).
#
# The private key is generated and held by Akamai. certbot signs Akamai's CSR
# (via --csr), so the key never leaves Akamai. You upload back only the signed
# leaf + trust chain.
#
# Requires: httpie + httpie-edgegrid, certbot (+ a DNS plugin), jq
#   pip install httpie httpie-edgegrid
#
# Auth: an ~/.edgerc section with CCM read/write. See .edgerc.example.
#
# Usage:
#   ./ccm-certbot.sh create  "app.example.com" "app.example.com,www.app.example.com"
#   ./ccm-certbot.sh sign     <certificateId>
#   ./ccm-certbot.sh upload   <certificateId>
#   ./ccm-certbot.sh status   <certificateId>
#   ./ccm-certbot.sh renew    "app.example.com" "app.example.com,www.app.example.com"
#
# NOTE on renewal: CCM binds one certificate ID to one signed certificate, so a
# renewal today is a NEW enrollment (new certificateId) that must be re-bound in
# Property Manager. Renew-in-place onto an existing certificate ID — via
# certificate lineage — is on the Akamai roadmap for later in 2026.
#
# Configure the environment block below (or export the vars before running).

set -euo pipefail

# ---- configuration ---------------------------------------------------------
: "${EDGERC:=$HOME/.edgerc}"          # path to your .edgerc file
: "${EDGERC_SECTION:=default}"        # section name inside .edgerc
: "${AK_HOST:?set AK_HOST to the 'host' from your .edgerc, e.g. akab-xxxx.luna.akamaiapis.net}"
: "${CONTRACT_ID:?set CONTRACT_ID (e.g. ctr_1-ABCDEF)}"
: "${GROUP_ID:?set GROUP_ID (e.g. grp_12345)}"

: "${KEY_TYPE:=RSA}"                  # RSA | ECDSA
: "${KEY_SIZE:=2048}"                 # 2048 | 4096 (RSA)
: "${SECURE_NETWORK:=ENHANCED_TLS}"   # ENHANCED_TLS | STANDARD_TLS

# certbot DNS plugin + args for DNS-01 validation. Change to match your DNS.
#   e.g. CERTBOT_DNS_ARGS="--dns-route53"
#        CERTBOT_DNS_ARGS="--dns-cloudflare --dns-cloudflare-credentials ~/.secrets/cf.ini"
: "${CERTBOT_DNS_ARGS:=--manual --preferred-challenges dns}"

# CA / ACME provider. Let's Encrypt needs no account binding; ZeroSSL and
# DigiCert require External Account Binding (EAB) credentials issued by your CA
# account portal.
: "${CA:=letsencrypt}"        # letsencrypt | zerossl | digicert | custom
: "${EAB_KID:=}"              # EAB key id      (required: zerossl, digicert)
: "${EAB_HMAC_KEY:=}"         # EAB HMAC key    (required: zerossl, digicert)
: "${ACME_EMAIL:=}"           # contact email for ACME registration (recommended)
# ACME directory URL. Defaulted for letsencrypt/zerossl; REQUIRED for digicert
# (copy it from DigiCert CertCentral -> Automation) and for custom.
: "${CA_ACME_URL:=}"

# Advanced: extra certbot flags appended verbatim to every order.
: "${CERTBOT_EXTRA:=}"

WORKDIR="${WORKDIR:-./ccm-work}"
# ---------------------------------------------------------------------------

api() {
  # api METHOD PATH_AND_QUERY [http-args...]
  local method="$1" path="$2"; shift 2
  http --check-status --ignore-stdin --auth-type=edgegrid \
       --auth="${EDGERC_SECTION}:${EDGERC}" \
       "$method" "https://${AK_HOST}${path}" \
       Accept:application/json "$@"
}

qs() { echo "?contractId=${CONTRACT_ID}&groupId=${GROUP_ID}"; }

# Resolve CA -> certbot ACME flags (--server, EAB, contact email).
ca_flags() {
  local url="$CA_ACME_URL" needs_eab=0
  case "$CA" in
    letsencrypt) : "${url:=https://acme-v02.api.letsencrypt.org/directory}" ;;
    zerossl)     : "${url:=https://acme.zerossl.com/v2/DV90}"; needs_eab=1 ;;
    digicert)    needs_eab=1
                 test -n "$url" || { echo "CA=digicert: set CA_ACME_URL to your CertCentral ACME directory URL" >&2; exit 1; } ;;
    custom)      test -n "$url" || { echo "CA=custom: set CA_ACME_URL" >&2; exit 1; } ;;
    *) echo "unknown CA '$CA' (letsencrypt|zerossl|digicert|custom)" >&2; exit 1 ;;
  esac
  local flags="--server $url"
  if [ "$needs_eab" = 1 ]; then
    test -n "$EAB_KID" && test -n "$EAB_HMAC_KEY" \
      || { echo "CA=$CA requires EAB_KID and EAB_HMAC_KEY" >&2; exit 1; }
  fi
  [ -n "$EAB_KID" ]      && flags="$flags --eab-kid $EAB_KID"           || true
  [ -n "$EAB_HMAC_KEY" ] && flags="$flags --eab-hmac-key $EAB_HMAC_KEY" || true
  if test -n "$ACME_EMAIL"; then flags="$flags -m $ACME_EMAIL"
  else flags="$flags --register-unsafely-without-email"; fi
  echo "$flags"
}

cmd_create() {
  local cn="${1:?usage: create <commonName> [san1,san2,...]}"
  local sans_csv="${2:-$cn}"
  local sans_json
  sans_json=$(printf '%s' "$sans_csv" | jq -Rc 'split(",")')

  echo "Creating THIRD_PARTY certificate for ${cn} ..." >&2
  local resp
  resp=$(api POST "/ccm/v1/certificates$(qs)" \
      certificateName="${cn} (certbot)" \
      certificateType="THIRD_PARTY" \
      sans:="${sans_json}" \
      subject:="$(jq -nc --arg cn "$cn" '{commonName:$cn}')" \
      keyType="${KEY_TYPE}" keySize="${KEY_SIZE}" \
      secureNetwork="${SECURE_NETWORK}")

  local id
  id=$(printf '%s' "$resp" | jq -r '.certificateId // .id')
  echo "certificateId: ${id}"
  echo "Next: ./ccm-certbot.sh sign ${id}" >&2
}

fetch_csr() {
  local id="$1"
  mkdir -p "${WORKDIR}"
  api GET "/ccm/v1/certificates/${id}$(qs)" | jq -r '.csrPem' > "${WORKDIR}/${id}.csr"
  test -s "${WORKDIR}/${id}.csr" || { echo "no CSR returned for ${id}" >&2; exit 1; }
}

cmd_sign() {
  local id="${1:?usage: sign <certificateId>}"
  fetch_csr "$id"
  local ca_args; ca_args="$(ca_flags)"
  echo "Running certbot (DNS-01, CA=${CA}) against Akamai's CSR ..." >&2
  # shellcheck disable=SC2086
  certbot certonly --non-interactive --agree-tos \
    --csr "${WORKDIR}/${id}.csr" \
    ${CERTBOT_DNS_ARGS} ${ca_args} ${CERTBOT_EXTRA} \
    --cert-path      "${WORKDIR}/${id}.signed.pem" \
    --chain-path     "${WORKDIR}/${id}.chain.pem" \
    --fullchain-path "${WORKDIR}/${id}.fullchain.pem"
  echo "Signed. Next: ./ccm-certbot.sh upload ${id}" >&2
}

cmd_upload() {
  local id="${1:?usage: upload <certificateId>}"
  local leaf="${WORKDIR}/${id}.signed.pem" chain="${WORKDIR}/${id}.chain.pem"
  test -s "$leaf" || { echo "missing ${leaf}; run 'sign' first" >&2; exit 1; }

  echo "Uploading signed cert + chain to CCM ..." >&2
  local patch
  patch=$(jq -n --rawfile leaf "$leaf" --rawfile chain "$chain" \
    '[{op:"add",path:"/signedCertificatePem",value:$leaf},
      {op:"add",path:"/trustChainPem",value:$chain}]')

  api PATCH "/ccm/v1/certificates/${id}$(qs)" \
      Content-Type:application/json-patch+json \
      --raw "$patch" >/dev/null
  echo "Uploaded." >&2
  cmd_status "$id"
}

cmd_status() {
  local id="${1:?usage: status <certificateId>}"
  api GET "/ccm/v1/certificates/${id}$(qs)" \
    | jq '{certificateId, status:.certificateStatus,
           expires:.signedCertificateNotValidAfterDate,
           issuer:.signedCertificateIssuer}'
}

cmd_renew() {
  # Renewal today = a NEW CCM enrollment (new certificateId). CCM cannot
  # re-upload a renewed cert onto an existing id yet (see the note up top).
  local cn="${1:?usage: renew <commonName> [san1,san2,...]}"
  local sans_csv="${2:-$cn}"
  echo "Renewal creates a NEW CCM enrollment (new certificateId)." >&2
  local id
  id=$(cmd_create "$cn" "$sans_csv" | sed -n 's/^certificateId: //p')
  test -n "$id" || { echo "could not obtain new certificateId" >&2; exit 1; }
  cmd_sign "$id"
  cmd_upload "$id"
  echo "" >&2
  echo "Renewed as NEW certificateId: ${id}" >&2
  echo "ACTION REQUIRED: re-bind ${id} to your hostname in Property Manager and re-activate." >&2
}

case "${1:-}" in
  create) shift; cmd_create "$@" ;;
  sign)   shift; cmd_sign   "$@" ;;
  upload) shift; cmd_upload "$@" ;;
  status) shift; cmd_status "$@" ;;
  renew)  shift; cmd_renew  "$@" ;;
  *) grep -E '^#( |$)' "$0" | sed -E 's/^# ?//'; exit 1 ;;
esac
