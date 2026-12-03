# How to register a domain in AWS

Platforma needs a registered domain (for example `example.com`) and a Route53 hosted zone that serves it. The CloudFormation stack writes the ACM validation record and the load balancer record into that zone.

Domain registered elsewhere (GoDaddy, Namecheap, ...)? Go to [Using an existing domain](#using-an-existing-domain).

## Registering a new domain in Route53

1. **Route53 → Registered domains → Register domain**.
2. Search for a name. Prices vary by TLD: `.com` is ~$13/year, `.io` ~$40/year.
3. Add it to the cart and fill in the contact form (valid email, name and address, required by ICANN). Turn on the free **privacy protection** to hide your details from public WHOIS.
4. Confirm the order. Registration takes a few minutes to a few hours, and AWS sends a confirmation email.

Route53 creates the hosted zone for a domain registered through it. You do not create one.

## Finding your hosted zone ID

**Route53 → Hosted zones** → your domain. The ID is at the top, for example `Z0123456789ABCDEF`. Use it for the CloudFormation parameter **Route53 hosted zone ID**.

## Using an existing domain

| Option | What to do |
|--------|------------|
| A: Transfer the domain to Route53 | Route53 becomes registrar and DNS provider. See the [AWS domain transfer guide](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/domain-transfer-to-route-53.html). |
| B: Keep the registrar, delegate DNS | **Route53 → Hosted zones → Create hosted zone**. Copy the 4 assigned nameservers into the registrar's DNS settings (they replace the existing ones). Propagation takes up to 48 hours. |

Option B is enough for CloudFormation: it only needs Route53 to manage DNS.

## Choosing a subdomain for Platforma

A subdomain such as `platforma.example.com` keeps Platforma apart from other services on the domain.

- **Domain name** parameter: the full endpoint, `platforma.example.com` (not `example.com`).
- **Route53 hosted zone ID** parameter: the zone that serves that name, usually the root domain zone (`example.com`).
