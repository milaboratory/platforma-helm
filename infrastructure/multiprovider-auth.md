# Multi-provider auth (auth.* provider scheme)

The `auth.*` scheme declares one or more auth providers, each with an id and a type.

| Type | Status |
|---|---|
| `sso` (OIDC), `ldap`, `htpasswd` | Supported, in any combination and number (for example two OIDC providers, a directory and a password file) |
| `saml`, `scim` | Reserved, not implemented. See [Reserved namespaces](#reserved-namespaces). |
| `token` | Does not exist. Single-user token auth stays legacy and single-provider (`--auth-token`). |

Rules:

- The legacy flags (`--sso-idp-*`, `--auth-htpasswd`, `--auth-ldap-*`, `--auth-token`) **cannot be combined** with `auth.*`. `--sso-idp-*` and `--auth-htpasswd` still work alone but log a deprecation warning at startup.
- **Adding or removing a provider invalidates every session.** The JWT signing key is derived from the set of auth methods, so all users sign in again.
- A master secret is required for `sso`, `ldap` and `htpasswd` (`--master-secret` / `--master-secret-file`, in Kubernetes `masterSecret.secretName`). Only single-user token auth derives one automatically.
- In Kubernetes, configure providers through the chart's `auth.providers` list ([Helm](#helm)). It is the only way to get the htpasswd file, the OAuth client secret and the LDAP TLS material mounted where the backend reads them. Do not put secret literals in values.
- Every provider-scoped flag is a map keyed by provider id. Repeat the flag, or put several pairs on one line: `--auth.provider-type google=sso local=htpasswd`.
- To convert an OIDC install, start the backend with its current flags plus `--print-auth-config`. It prints the equivalent `auth.*` block and exits. Convert htpasswd and LDAP by hand with the sections below.

## Google OIDC

### Prerequisites

- An OAuth 2.0 **Web application** client in Google Cloud (client ID and secret). Register the desktop loopback redirect URIs (RFC 8252).
- For group-based roles: the Cloud Identity API enabled, and each role-mapped group readable by the signing-in user.

### Final flags example

```
--auth.provider-id=google
--auth.provider-type=google=sso
--auth.sso.issuer=google=https://accounts.google.com
--auth.sso.client-id=google=<CLIENT_ID>.apps.googleusercontent.com
--auth.sso.client-secret=google=<CLIENT_SECRET>          # inject via a Secret in k8s
--auth.sso.scopes=google=openid email profile
--auth.sso.access-type=google=offline                    # Google issues a refresh token only with 'offline'
--auth.sso.redirect-port=google=8765                     # must match a redirect URI registered at the IdP

# user model
--auth.map.login=google=email                            # login = email: match key + "Signed in as <email>"
--auth.map.email=google=email                            # store the email attribute (required for group roles)
--auth.map.display-name=google=name                      # friendly name in the UI
--auth.create-users=google=true                          # provision on first login

# group-based roles (optional)
--auth.google-group-fetch=google=true                    # Google's token has no groups claim
--auth.role.group=google=admin=platforma-admins@example.com

--master-secret=<base64url-32-bytes>
```

### Notes

- **Identity.** `--auth.map.login=google=email` makes the login (the match key, since `look-up-attr` defaults to `login`) the email. It is readable and shown as "Signed in as", but it changes when the user is renamed. For rename-proof identity, drop that line: login stays the OIDC `sub` (a stable numeric id), and "Signed in as" shows the `sub`.
- **Email is required for group roles.** Cloud Identity keys group membership on the email, not the `sub`, so `auth.google-group-fetch` needs `--auth.map.email`.
- **Scope is auto-added.** `--auth.google-group-fetch` adds `https://www.googleapis.com/auth/cloud-identity.groups.readonly`. Do not list it in `--auth.sso.scopes`.
- **Group matching is exact.** `--auth.role.group` matches the full group email/name, no regexp. Repeat the flag for more groups or roles. Google supports only this form (see [Role rules](#role-rules)).
- **Google API tuning:** `--auth.google-api-timeout google=<dur>` (default 5s) and `--auth.google-api-retries google=<n>` (default 2, must be > 0). Both are valid only with `--auth.google-group-fetch`.
- **Refresh tokens.** Without `--auth.sso.access-type=google=offline`, users are prompted again when the access token expires.

### OIDC login parameters

All optional and keyed by provider id. Each has a legacy `--sso-idp-*` twin with the same semantics.

| Flag                              | Default                               | Purpose |
|-----------------------------------|---------------------------------------|---|
| `--auth.sso.scopes`               | `openid profile email offline_access` | space-separated scope list. Must contain `openid` |
| `--auth.sso.client-secret-file`   | —                                     | read the client secret from a file. Cannot be combined with `--auth.sso.client-secret` |
| `--auth.sso.access-type`          | —                                     | `online` \| `offline`. Google needs `offline` for a refresh token |
| `--auth.sso.prompt`               | `login`                               | `none` \| `login` \| `consent` \| `select_account` |
| `--auth.sso.redirect-port`        | `8765`                                | loopback callback port (RFC 8252). Repeatable per provider. Register every port at the IdP as `http://127.0.0.1:<port>/callback` |
| `--auth.sso.user-id-claim`        | `sub`                                 | claim with the provider's stable subject, e.g. `oid` for Entra |
| `--auth.sso.resource`             | —                                     | RFC 8707 `resource=` audience, for IdPs issuing JWT access tokens bound to an API |
| `--auth.sso.subject-token-source` | `id_token`                            | `access_token` \| `id_token`, for cloud STS exchanges |
| `--auth.sso.jwt-algorithm`        | `RS256`, `ES256`, `ES384`             | allowed signing algorithm. Repeatable per provider |

`--auth.title=<id>=<text>` and `--auth.description=<id>=<text>` set the label and text clients show for a login method. `--auth.map.full-name` maps a claim to the full name.

### Role rules

All keyed by provider id and repeatable. Only `admin` and `user` are assignable. Rules only elevate a role, never lower it.

```
--auth.role.attr-regex=<id>=<role>=<attr>=<regex>   # a user attribute value fully matches a regexp
--auth.role.group=<id>=<role>=<group>               # the login belongs to this exact group
--auth.role.group-regex=<id>=<role>=<regex>         # any of the login's groups fully matches a regexp
--auth.admin-user=<id>=<regex>                      # the login fully matches a regexp
```

- Every regexp is a **full match**, including `--auth.admin-user`. `admin[0-9]+` matches `admin42`, not `platforma-admin42-eu`. Escape metacharacters in a literal login: `user\.name`, not `user.name`.
- Rules match the login the server resolved, not always what the user typed. For an `sso` provider the login is the opaque `sub` by default, so an email-shaped pattern silently does not match.
- Rules apply per provider: a login is checked only against the rules of the provider that authenticated it. The global `--admin-user=<regexp>` still works and applies to **every** provider.
- `--auth.role.group-regex` needs the full group set from a groups claim in the token (`--auth.map.groups`, plus the scope the IdP needs, e.g. `groups` for Okta). It is **rejected at boot together with `--auth.google-group-fetch`**: the Google lookup only answers "is the user in this named group". Use `--auth.role.group` for Google.

```
# Okta: groups arrive in the token, so both group forms work
--auth.sso.scopes=okta=openid profile email groups
--auth.map.groups=okta=groups
--auth.role.group-regex=okta=admin=admin[0-9]+
--auth.role.attr-regex=okta=admin=email=.*@example\.com
```

## htpasswd

Authenticates username/password against an Apache htpasswd file and provisions the user on first login. No external IdP. Create the file with bcrypt:

```bash
htpasswd -B -c /etc/platforma/htpasswd alice     # first user (-c creates the file)
htpasswd -B    /etc/platforma/htpasswd ops-bob    # add more
```

```
--auth.provider-id=local
--auth.provider-type=local=htpasswd
--auth.htpasswd.file=local=/etc/platforma/htpasswd
--auth.admin-user=local=admin                    # grant admin to the 'admin' local user
# or by rule, e.g. every ops-* login is admin:
--auth.role.attr-regex=local=admin=login=ops-.*

--master-secret=<base64url-32-bytes>
```

The login is the htpasswd username. There are no claims to map.

## LDAP

Authenticates by binding against the LDAP server. Search+bind can also read attributes and groups. Same two modes as the legacy `--auth-ldap-*` flags.

### Search+bind (recommended)

A service account searches for the user's DN, then the backend binds as the user to check the password. Only this mode can read attributes and groups.

```
--auth.provider-id=corp
--auth.provider-type=corp=ldap
--auth.ldap.url=corp=ldaps://ldap.example.com:636
--auth.ldap.bind-dn=corp=cn=svc-platforma,ou=services,dc=example,dc=com
--auth.ldap.bind-password=corp=<SECRET>            # inject via a Secret in k8s
--auth.ldap.base-dn=corp=ou=users,dc=example,dc=com
--auth.ldap.user-filter=corp=(uid=%u)              # '%u' is the login

# user model, read from the entry the search found
--auth.map.email=corp=mail
--auth.map.display-name=corp=displayName
--auth.create-users=corp=true

# group-based roles (optional)
--auth.ldap.group-base-dn=corp=ou=groups,dc=example,dc=com
--auth.role.group=corp=admin=platforma-admins
--auth.role.group-regex=corp=admin=cn=platforma-.*,ou=groups,dc=example,dc=com

--master-secret=<base64url-32-bytes>
```

`--auth.ldap.search-rule=corp=<filter>|<baseDN>` (repeatable) adds subtrees. They are tried after the `base-dn`/`user-filter` pair, in order.

### Direct bind

No service account. The login replaces `%u` in a DN template and the backend binds directly. It can read only the user's own entry, so `--auth.ldap.group-base-dn` is rejected in this mode. Cannot be combined with the search+bind flags.

```
--auth.provider-id=corp
--auth.provider-type=corp=ldap
--auth.ldap.url=corp=ldaps://ldap.example.com:636
--auth.ldap.user-dn=corp=cn=%u,ou=users,dc=example,dc=com
```

### TLS

```
--auth.ldap.start-tls=corp=true                    # secure a plain ldap:// connection
--auth.ldap.trusted-ca=corp=/etc/ssl/corp-ca.pem   # repeatable; replaces the system pool
--auth.ldap.client-cert=corp=/etc/ssl/cert.pem,/etc/ssl/key.pem
--auth.ldap.insecure-tls=corp=true                 # NEVER in production
```

### Notes

- **Attributes** come from the entry the search found. Only attributes named by `auth.map.*` are requested. A multi-valued attribute gives its first value. `--auth.look-up-attr=corp=email` works once `email` is mapped, so a directory user and an OIDC user with the same address resolve to one account.
- **Groups come from two sources, unioned:** the user's `memberOf` (Active Directory, OpenLDAP with the memberof overlay), and, when `--auth.ldap.group-base-dn` is set, a reverse `member=<userDN>` search under that base.
- **Each group matches by DN or by cn.** `cn=platforma-admins,ou=groups,dc=example,dc=com` also matches `platforma-admins`. Two groups with the same cn in different subtrees both match a cn rule. Use the full DN when that matters.
- **Groups are fetched only when a rule reads them** (an `auth.role.group*` rule or `auth.map.groups`).
- **Active Directory omits the primary group** (usually `Domain Users`) from `memberOf`. Do not build a rule on it.
- **`auth.map.login` is rejected for LDAP.** Every token refresh re-resolves the login through `auth.ldap.user-filter` to confirm the user still exists, so a remapped login would log the user out. To key users on email, match it in the filter (`--auth.ldap.user-filter=corp=(mail=%u)`), or map `email` and set `--auth.look-up-attr=corp=email`.

## Multiple providers (SSO + htpasswd)

Declare each id once, then key every flag by it. Common setup: OIDC for the workforce plus an htpasswd fallback for when the IdP is down.

```
# provider registry
--auth.provider-id=google
--auth.provider-id=local

# google: OIDC, provisions users on first login (see the Google OIDC section)
--auth.provider-type=google=sso
--auth.sso.issuer=google=https://accounts.google.com
--auth.sso.client-id=google=<CLIENT_ID>.apps.googleusercontent.com
--auth.sso.client-secret=google=<CLIENT_SECRET>
--auth.sso.scopes=google=openid email profile
--auth.map.login=google=email
--auth.map.email=google=email
--auth.create-users=google=true
--auth.role.group=google=admin=platforma-admins@example.com
--auth.google-group-fetch=google=true

# local: htpasswd example (see the htpasswd section)
--auth.provider-type=local=htpasswd
--auth.htpasswd.file=local=/etc/platforma/htpasswd
--auth.role.attr-regex=local=admin=login=ops-.*

--master-secret=<base64url-32-bytes>
```

## Multiple providers of the same type

Any type can appear several times. Two OIDC providers are two ids:

```
--auth.provider-id=google
--auth.provider-id=okta
--auth.provider-type=google=sso
--auth.provider-type=okta=sso
--auth.sso.issuer=google=https://accounts.google.com
--auth.sso.issuer=okta=https://example.okta.com
--auth.sso.client-id=google=<GOOGLE_CLIENT_ID>
--auth.sso.client-id=okta=<OKTA_CLIENT_ID>
```

All OIDC providers share one session store and session manager, which routes each session to the provider that issued it. Per-user storage access uses the same manager, so a user's storage credentials come from the provider they signed in with.

### Federated storage with several OIDC providers

A federated (per-user) data library exchanges the caller's OIDC token for cloud credentials. Sessions are indexed by `sub`, which is unique only per issuer. So each federated library names the provider its cloud trust is built on:

```
--data-library-gcs-federation-auth-provider=refs=logto
--data-library-s3-federation-auth-provider=archive=okta
```

- The provider must be a declared `sso` provider. The backend refuses to start if it does not exist, is not `sso`, or is missing while several `sso` providers exist. With exactly one `sso` provider the binding is optional.
- At runtime the lookup is scoped to that provider. A user signed in through another provider has no session for the storage. An unbound lookup that matches sessions from several providers fails closed with an explicit error.

Each federated library also names which token goes to the cloud STS endpoint (it accepts only a JWT with a `sub` claim). The setting is required for every federated library. A wrong choice shows up as a cloud provider error that names neither the library nor the flag.

```
--data-library-gcs-federation-auth-token=refs=access_token
--data-library-s3-federation-auth-token=archive=id_token
```

| IdP | Token |
|---|---|
| Issues JWT access tokens bound to a resource audience | `access_token` |
| Google (opaque access token) | `id_token` |

### Reading a library as the user without federation

A Google access token is already a Google credential, so it can go to Cloud Storage directly (no pool, provider or attribute mapping):

```
--data-library-gcs-service-account=demo=authenticated-user
--data-library-gcs-auth-provider=demo=google
--auth.sso.scopes=google=openid profile email https://www.googleapis.com/auth/devstorage.read_only
```

- Cloud Storage evaluates IAM for the plain `user:<email>` principal. Grant access to users, not to a federated principal set.
- `authenticated-user` is a reserved mode selector, not an identity. It is refused for the primary store and the backup destination (their writes have no signed-in user).
- Mutually exclusive with `--data-library-gcs-federation-audience` per library.
- Checked at boot: the provider is Google (issuer `https://accounts.google.com`), requests a Cloud Storage scope, and uses `--auth.sso.access-type=<id>=offline`.
- Scopes are granted at login. After adding a storage scope, every user must sign in again.

### Downloads for per-user libraries

A library read on behalf of the caller (federated or `authenticated-user`) cannot issue presigned download URLs: a presigned URL carries the signer's identity, and these storages hold no signing key by design. Browsing and importing work. `Download.GetDownloadURL` fails with an explanation.

## Custom user attributes

Declare extra user fields once, then map each provider's claim to them:

```
--auth.extension-field=department
--auth.map-field=google.department=dept
--auth.map-field=okta.department=departmentName
```

An extension field can be the match key (`--auth.look-up-attr=google=department`). A provider with `--auth.create-users=<id>=true` must map the attribute it matches on, or the backend refuses to boot. `login` is exempt: the driver always supplies it.

## Helm

The chart renders the `auth.*` flags from `auth.providers` (backend 4.3.0+). Full field reference and defaults: the commented `auth.providers` example in [values.yaml](../charts/platforma/values.yaml).

| Rule | Detail |
|---|---|
| `name` | The provider id. Required and unique. Lowercase RFC 1123 (`[a-z0-9]` and `-`, no dots, underscores or capitals), at most 40 characters. It lands in generated volume and Secret names. Dots would also break `auth.map-field`, whose keys split at the first dot. |
| Order | **The list order is the order users see.** Clients open the login form on the first provider. Put the main method first. |
| Legacy blocks | The render fails when `auth.providers` is combined with `auth.htpasswd` / `auth.ldap` / `auth.sso`, with `--auth-token` or with a raw `--auth.provider-id` in `app.extraArgs`. |
| Empty list (default) | The legacy blocks work as before. Existing releases are unaffected until they opt in. |
| Secrets | Mounted under `/etc/platforma/secrets/auth/<name>/`, so providers of the same type never collide. `htpasswd.credentials` makes the chart generate the Secret. `htpasswd.secretName` uses an existing one. |

```yaml
auth:
  providers:
    - name: entra
      type: sso
      sso:
        issuer: "https://login.microsoftonline.com/<tenant>/v2.0"
        clientId: "<client-id>"
        scopes: "openid profile email offline_access"
        userIdClaim: oid           # Entra's stable subject
        redirectPorts: [8765]
        clientSecret:              # confidential clients only
          secretName: entra-oauth
          secretKey: client-secret
      map:
        login: preferred_username
        email: email
        displayName: name
        groups: groups
      # Match on email so a login adopts an existing record with that address.
      # READ THE CAVEAT BELOW before setting this on an instance with users.
      lookUpAttr: email
      trustUnverifiedEmail: true   # Entra sends no email_verified claim
      createUsers: true
      roles:
        groups: ["admin=platforma-admins"]

    - name: local                  # break-glass, alongside the SSO provider
      type: htpasswd
      htpasswd:
        credentials:
          - { username: breakglass, password: <password> }
      adminUsers: ["breakglass"]
```

The chart cannot mount the LDAP bind password: `auth.ldap.bind-password` takes the secret as a flag value, not a file. Set `ldap.bindPassword` for a non-production directory, or inject the flag's environment variable from a Secret:

```yaml
app:
  env:
    secretVariables:
      - name: PL_AUTH_LDAP_BIND_PASSWORD
        secretName: platforma-ldap
        secretKey: bind-password     # value must be "<providerId>=<password>"
```

### Caveat: `lookUpAttr: email` keeps the adopted record's login

Matching on email lets a login claim an account it did not create: a user seeded by [CSV provisioning](#user-provisioning-csv), or one recorded under a provider that is no longer configured. Adoption **keeps the record's stored login** and does not write the provider's `map.login` over it (otherwise the next provisioning run would miss the row and create a duplicate).

This matters when you cut over from the legacy `--sso-idp-*` flags, which always stored the login as the OIDC `sub` regardless of `--sso-idp-user-id-claim`. The first login under the new provider inherits that `sub`, and it stays: a record is never renamed. With `lookUpAttr: email`, the token is issued under the stored login, so the Desktop App keeps showing the opaque string.

With `lookUpAttr` unset, the match key is `map.login`. When no record has that login, a verified email from the provider still reaches the old record, so its grants and projects are kept. The token is then issued under the mapped login, and the record gains it as another login, so the Desktop App shows the readable login. The record's stored login stays the `sub`. This needs an IdP that sends `email_verified: true`: `trustUnverifiedEmail` requires `lookUpAttr: email`, so with an IdP that sends no such claim (Entra ID) the email does not reach the old record. If you unset `lookUpAttr`, drop `trustUnverifiedEmail` in the same change: boot validation rejects it unless `lookUpAttr` is `email`.

## Cleaning up duplicate accounts

Several providers make duplicates possible: a misconfiguration or an unmatched identity gives one person two accounts. The spare shows up in the sharing user picker, and the projects in its root keep taking part in deduplication. Remove it with `pl-cli admin delete-user`. When the account owns projects, you must choose what happens to them:

```bash
# Re-home every project to the account being kept, then delete the duplicate.
npx @platforma-sdk/pl-cli@latest admin delete-user <DUPLICATE_LOGIN> \
  --address <SERVER> \
  --admin-user <ADMIN> --admin-password <PASS> \
  --move-projects-to <LOGIN_TO_KEEP>

# Or delete the account and its projects together.
npx @platforma-sdk/pl-cli@latest admin delete-user <DUPLICATE_LOGIN> \
  --address <SERVER> \
  --admin-user <ADMIN> --admin-password <PASS> \
  --delete-projects
```

- `--move-projects-to` re-attaches the same project resources, no copy. A name the target already uses gets a suffix.
- The command lists the affected projects and asks for confirmation. `--force` skips the prompt.
- Deletion is irreversible. It removes the account's grants, identity-index entries (login, email and any alternative of either) and root resource. It also **frees those values**: the next sign-in under any of them creates a clean account. This is what resolves a duplicate once the provider config is fixed.
- Needs admin or controller credentials. The credentials' own account cannot be the target.

## Reserved namespaces

`auth.saml.*` and `auth.scim.token` are registered so configuration written now will not need rewriting when the drivers land. They parse, but nothing reads them. A provider of either type is rejected at boot with what it waits on: SAML has no driver yet, and SCIM (inbound provisioning, not a login method) is deferred with the backend group store. Both are hidden from `--help`. Use `--show-hidden` to list them.

## User provisioning (CSV)

`--user-provisioning` seeds user records at boot, before the server serves, so an IdP identity can land on an account the operator prepared. Works with either auth scheme.

```
--user-provisioning=file:///etc/platforma/users.csv    # or s3://, https://, gcs://
--user-provisioning-match-attribute=login              # login (default) | email
```

The CSV needs a header row. Only `login` and `email` are read. Other columns are skipped with a warning.

```csv
login,email
jsmith,jsmith@example.com
```

| `--user-provisioning-match-attribute` | Row that matches an existing record | Row that matches none |
|---|---|---|
| `login` | email is written | a record is created |
| `email` | email is written | error: every row must match |

The run writes only the email. It never renames a login. With `login` matching, a row whose login matches no record but whose email belongs to one adds the row's login to that record as another login.

### How a provisioned record is claimed at login

- **Provider looks up by email** (`--auth.look-up-attr=<id>=email`): the first login with that email adopts the record. The seeded login is kept (so the next provisioning run still matches). Other mapped attributes are refreshed. Adoption also reaches an account recorded under a provider that is no longer configured (for example an LDAP account after an SSO cutover). Each lookup is a point lookup on the identity index.
- **Provider looks up by login** (default): the record is claimed when the mapped login equals the seeded login. When no record has that login, a verified email from the provider also reaches the record, and the seeded login is kept the same way.

**Emails are unique across records.** The identity index refuses a second record with the same email. A login that matches one record while its verified email belongs to another record is refused with `login identity is claimed by another user record`. At boot, provisioning fails with `duplicate email "<email>" in provisioning file` when two rows carry one email, and with `provisioning row ... resolves to two user records` when a row's login and email belong to two different records.

**The email must be verified.** An unverified address is user-asserted, and honouring it would let anyone who asserts it take over the account. A provider that looks users up by email refuses such a login. It does not adopt a record or create a new one, and the user sees `cannot sign you in: login method "<id>" identifies users by their email address, but your identity provider did not confirm that "<email>" belongs to you. Ask your administrator to check this login method's email_verified configuration`. A provider that looks users up by login signs the user in under that login and does not store the unverified email, unless its login is that same email address (for example `map.login: email`), which is refused too.

| `email_verified` in the token | Adopts? |
|---|---|
| `true` | yes |
| `false` | no, never |
| absent | no, unless `--auth.trust-unverified-email=<id>=true` |

Only `sso` providers are checked. An `ldap` or `saml` email comes from the directory or a signed assertion, so it identifies a record without the switch, and those providers reject it.

Absent counts as unverified because an IdP that lets users pick any email and sends no claim is the dangerous case. Enable the switch only when the IdP, not the user, controls the address. Entra ID sends no claim:

```
--auth.trust-unverified-email=entra=true    # requires auth.look-up-attr=entra=email
```

Google Workspace sends `email_verified=true` and needs nothing.
