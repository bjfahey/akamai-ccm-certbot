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
# ZeroSSL / custom ACME CA with External Account Binding:
# export CERTBOT_EXTRA="--server https://acme.zerossl.com/v2/DV90 --eab-kid <kid> --eab-hmac-key <key>"
```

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
staging → production. This is a one-time step per hostname.

## Renew

Renewal re-signs and re-uploads against the **same** `certificateId`, so the
binding keeps working with no further changes:

```bash
./ccm-certbot.sh renew <certificateId>
```

Schedule it before expiry (e.g. every 60 days for a 90-day cert) with cron:

```cron
0 3 1 */2 *  cd /path/to/ccm-certbot && ./ccm-certbot.sh renew ENR-123456 >> renew.log 2>&1
```

## Notes

- Every CCM call is EdgeGrid-signed and requires **both** `contractId` and
  `groupId`. The signed-cert upload uses `application/json-patch+json`.
- No secrets are stored in this repo — `.edgerc`, `ccm-work/`, and any `*.pem`
  are git-ignored. Keep it that way.
- Example only, provided as-is. Test in a non-production contract/group first.
