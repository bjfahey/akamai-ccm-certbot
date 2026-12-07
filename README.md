# Bring your own ACME certificate to Akamai CCM (certbot)

A small, self-contained example showing how to combine **certbot** with
**Akamai Cloud Certificate Manager (CCM)** to issue and renew a publicly
trusted certificate (Let's Encrypt, ZeroSSL, …) for an Akamai-delivered
hostname.

Akamai does **not** run the ACME process for third-party certificates — you do,
with your own ACME client. The one thing that makes this different from other
CDNs: **the private key never leaves Akamai.** CCM generates the key pair and
gives you a CSR; certbot signs that CSR; you upload back only the signed leaf +
trust chain.

```
CCM (POST)            certbot (--csr, DNS-01)          CCM (PATCH)
 create cert  ─────►   sign Akamai's CSR      ─────►   upload leaf + chain
 (holds key)          (no key generated)               (enrollment active)
```

## Requirements

- [HTTPie](https://httpie.io/) with the EdgeGrid plugin, and `jq`:
  ```bash
  pip install httpie httpie-edgegrid
  ```
- [certbot](https://certbot.eff.org/) plus the DNS plugin for wherever your
  domain's DNS is hosted (DNS-01 validation), e.g. `certbot-dns-route53`.
- An Akamai API client with **CCM** read/write. Copy `.edgerc.example` to
  `~/.edgerc` and fill it in.

## Configure

Set your identifiers (export them, or edit the block at the top of the script):

```bash
export AK_HOST="akab-xxxx.luna.akamaiapis.net"   # 'host' from your .edgerc
export CONTRACT_ID="ctr_1-ABCDEF"
export GROUP_ID="grp_12345"

# match your DNS provider:
export CERTBOT_DNS_ARGS="--dns-route53"
```

### Choose a CA

Set `CA` to the certificate authority you want. **Let's Encrypt** works with no
account setup; **ZeroSSL** and **DigiCert** require External Account Binding
(EAB) credentials from your CA account portal.

```bash
# Let's Encrypt (default) — no account binding
export CA="letsencrypt"
export ACME_EMAIL="you@example.com"        # recommended

# ZeroSSL — get EAB credentials from your ZeroSSL dashboard
export CA="zerossl"
export EAB_KID="..." EAB_HMAC_KEY="..."
export ACME_EMAIL="you@example.com"

# DigiCert (CertCentral ACME) — EAB + your account-specific ACME URL
export CA="digicert"
export CA_ACME_URL="https://<your-certcentral-acme-directory-url>"
export EAB_KID="..." EAB_HMAC_KEY="..."
export ACME_EMAIL="you@example.com"
```

| CA | `CA` value | EAB required | ACME directory URL |
|---|---|---|---|
| Let's Encrypt | `letsencrypt` | no | built in |
| ZeroSSL | `zerossl` | **yes** | built in (`…/v2/DV90`) |
| DigiCert | `digicert` | **yes** | **set `CA_ACME_URL`** (from CertCentral) |
| Any other ACME CA | `custom` | if your CA needs it | set `CA_ACME_URL` |

## Use

```bash
chmod +x ccm-certbot.sh

# 1. create the CCM enrollment (Akamai generates + holds the key)
./ccm-certbot.sh create "app.example.com" "app.example.com,www.app.example.com"
#   -> prints certificateId

# 2. sign Akamai's CSR via ACME (DNS-01)
./ccm-certbot.sh sign   <certificateId>

# 3. upload the signed cert + chain back to CCM
./ccm-certbot.sh upload <certificateId>

# check status any time
./ccm-certbot.sh status <certificateId>
```

## Bind it to your hostname

CCM holds the certificate; **Property Manager binds it to live traffic.** In
Control Center → Property Manager, set the hostname's certificate to this CCM
cert (`certProvisioningType: CCM`), then activate the property version in
staging → production. You re-do this whenever the certificate ID changes — which
includes every legacy-mode renewal (lineage mode avoids this — see [Renew](#renew)).

## Renew

### Lineage mode (recommended): renew in place, no re-bind

With CCM **certificate lineage** (v2 API), a lineage is a stable certificate
identity and each renewal adds a new **generation** to it. Property Manager binds
to the lineage, so **the binding stays valid across renewals**. Akamai reuses the
stored key and SANs; certbot signs the new generation's CSR.

```bash
# one-time: create the lineage (prints lineageId + generationId)
./ccm-certbot.sh lineage-create "app.example.com" "app.example.com,www.app.example.com"
./ccm-certbot.sh lineage-sign   <lineageId> <generationId>
./ccm-certbot.sh lineage-upload <lineageId> <generationId>
./ccm-certbot.sh lineage-deploy <lineageId> <generationId>   # STAGING,PRODUCTION

# every renewal: new generation -> sign -> upload -> deploy
./ccm-certbot.sh lineage-renew  <lineageId>

# inspect a lineage or one generation
./ccm-certbot.sh lineage-status <lineageId> [generationId]
```

`DEPLOY_NETWORKS` (default `STAGING,PRODUCTION`) sets where generations are
promoted; set `AUTO_DEPLOY=0` to have `lineage-renew` stop after upload.
On `lineage-create`, bind the lineage to your hostname in Property Manager once.

```cron
0 3 1 */2 *  cd /path/to/akamai-ccm-certbot && ./ccm-certbot.sh lineage-renew <lineageId> >> renew.log 2>&1
```

### Legacy mode: new enrollment per renewal

The original `create` / `sign` / `upload` / `renew` commands use the v1
certificate API, where a certificate ID is bound to a single signed certificate.
`renew` there creates a **new enrollment (new `certificateId`)** that you must
**re-bind** in Property Manager.

```bash
./ccm-certbot.sh renew "app.example.com" "app.example.com,www.app.example.com"
```

## Notes

- Every CCM call is EdgeGrid-signed and requires **both** `contractId` and
  `groupId`. Legacy signed-cert upload uses `application/json-patch+json`; lineage uploads use plain `application/json`.
- No secrets are stored in this repo — `.edgerc`, `ccm-work/`, and any `*.pem`
  are git-ignored. Keep it that way.
- Example only, provided as-is. Test in a non-production contract/group first.
