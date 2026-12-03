# How to set up a domain for Platforma on GCP

The HTTPS ingress needs a **Cloud DNS managed zone** that controls your
Platforma hostname. The installer creates two records in that zone: an `A`
record for the load-balancer IP and a `CNAME` for the Certificate Manager DNS
authorization.

| Installer input | Example | What it is |
|---|---|---|
| Domain (`DOMAIN_NAME`, `domain_name`) | `platforma.mycompany.bio` | Hostname users enter in the Desktop App |
| DNS zone name (`DNS_ZONE_NAME`, `dns_zone_name`) | `mycompany-bio` | Cloud DNS managed-zone resource name (Console: **Network Services → Cloud DNS → Zones**) |
| DNS zone project (`DNS_ZONE_PROJECT`, `dns_zone_project`) | `your-network-project` | Only when the zone is in another project. See [permissions.md](permissions.md#cross-project-cloud-dns-zone). |

---

## Scenario A — your domain's DNS is already in Cloud DNS

Run the installer. Its zone picker lists the zones of the active project and
asks for a subdomain prefix. If your zone is missing, check that the active
gcloud project is the one that hosts it, or set `DNS_ZONE_PROJECT`.

---

## Scenario B — your domain is hosted elsewhere; delegate a subdomain to Cloud DNS

Create a Cloud DNS zone for a subdomain (recommended: `platforma.<your-domain>`)
and delegate it with `NS` records at your current DNS host. The rest of your DNS
stays where it is. One-time setup, ~10 min.

```
Your DNS host (Route53, Cloudflare, ...)
  └── mycompany.bio                            (stays where it is)
       └── platforma            NS records  →  Cloud DNS in your GCP project
                                                  └── platforma.mycompany.bio
                                                        ├── A     → load-balancer IP
                                                        └── CNAME → cert validation
```

### Step 1 — create the Cloud DNS zone in GCP

The zone name is a Cloud DNS resource ID: lowercase letters, digits and dashes,
unique in the project. Common pattern: `platforma.mycompany.bio` →
`platforma-mycompany-bio`.

```bash
PROJECT_ID=your-gcp-project
ZONE_NAME=platforma-mycompany-bio
DNS_NAME=platforma.mycompany.bio.   # trailing dot is REQUIRED

gcloud dns managed-zones create "$ZONE_NAME" \
  --project="$PROJECT_ID" \
  --dns-name="$DNS_NAME" \
  --description="Platforma deployment subdomain" \
  --visibility=public
```

Console: **Network Services → Cloud DNS → Create zone**, type **Public**.

### Step 2 — read the 4 nameservers Cloud DNS assigned

```bash
gcloud dns managed-zones describe "$ZONE_NAME" \
  --project="$PROJECT_ID" \
  --format="value(nameServers)"
```

Output looks like `ns-cloud-c1.googledomains.com.` … `ns-cloud-c4.googledomains.com.`.
Most DNS hosts add the trailing dot themselves, so paste without it unless your
host says otherwise.

### Step 3 — delegate at your existing DNS host

Add an `NS` record on the parent zone: name = subdomain prefix (`platforma`),
value = the 4 nameservers.

| Host | Where | Notes |
|---|---|---|
| Route53 | **Hosted zones → `mycompany.bio` → Create record**, type **NS**, name `platforma` | All 4 values in one record, one per line. TTL 300 (172800 also works). |
| Cloudflare | **mycompany.bio → DNS → Records → Add record**, type **NS**, name `platforma` | One record per nameserver (4 records). TTL Auto. NS records are always DNS-only (no proxy). |
| GoDaddy | **My Products → DNS → mycompany.bio → DNS Management → Add → NS**, host `platforma` | One record per nameserver. TTL 1 hour. |
| Namecheap | **Domain List → mycompany.bio → Manage → Advanced DNS → Add new record → NS Record**, host `platforma` | One record per nameserver. |

### Step 4 — verify the delegation

```bash
dig +short NS platforma.mycompany.bio
# the 4 ns-cloud-*.googledomains.com. hostnames

dig +short SOA platforma.mycompany.bio
# ns-cloud-c1.googledomains.com. cloud-dns-hostmaster.google.com. <serial> ...
```

Propagation usually takes 1-5 min, up to 48 h with a long parent TTL. If `dig`
returns nothing or your old nameservers, wait and check again. Then run
`install.sh`. Its pre-check also verifies the delegation.

---

## Common pitfalls

- **Trailing dot**: Cloud DNS requires it in `--dns-name`. External hosts
  usually accept either form.
- **Resolver caching**: if `dig +trace` shows the right path but `dig +short`
  does not, a resolver caches the old parent NS answer. Flush or wait.
- **Do not delegate the root** (`mycompany.bio`) unless you move all DNS to
  Google. Delegate only the Platforma subdomain.
- **No wildcard** is needed. Platforma uses one hostname.

---

## Multiple deployments

Each deployment needs its own hostname. Options:

- Separate zones per deployment, e.g. `platforma.mycompany.bio` and
  `platforma-staging.mycompany.bio` (isolates changes).
- One zone, different hostnames: `prod.platforma.mycompany.bio` and
  `staging.platforma.mycompany.bio` in the `platforma-mycompany-bio` zone. The
  records do not conflict.
