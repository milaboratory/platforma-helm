# Migration: LDAP → SSO

Manual procedure to move an existing Platforma instance from LDAP to SSO (OIDC). The AWS CloudFormation and GCP Cloud Shell installers provision SSO on a fresh or reconfigured instance. They do not migrate LDAP users or their data.

Switching auth changes how every user is identified. User-owned data (projects, results) must end up under the new identity: either the new provider adopts the existing record ([preferred route](#preferred-route-keep-the-accounts-match-them-by-email)), or each project is re-homed by hand ([procedure](#procedure)).

> **Partly updated for the `auth.*` provider scheme.** With `auth.*` the backend runs any number of providers, `ldap` among them, so LDAP and SSO logins can coexist and the cutover can be incremental. The email-matching route is current. The per-project procedure still uses the legacy `--sso-idp-*` flags, which serve exactly one auth method (ranked SSO > LDAP > htpasswd > token). Provider flags: [multiprovider-auth.md](multiprovider-auth.md).

## Risks — read before starting

- **Identity remap.** Under SSO, a user's identity is the value of `--sso-idp-user-id-claim` (default `sub`). If it does not equal the identity each user should keep, their projects and data orphan. Decide the old-login → new-SSO-username mapping **before** you start.
- **Lockout.** SSO discovery is fetched at first login. Check that the issuer is reachable from the cluster before the cutover.
- **Session loss.** Changing the auth method invalidates every session. All users sign in again.

## Preferred route: keep the accounts, match them by email

When old and new identities share an email, an `auth.*` SSO provider adopts each existing account at its owner's first login. No project moves.

1. **Seed the emails.** Accounts created by the legacy `--auth-ldap-*` driver have no email: it reads no directory attributes, however complete the directory is. Export `login,email` from the directory and load it with `--user-provisioning` and `--user-provisioning-match-attribute=login` (see [User provisioning (CSV)](multiprovider-auth.md)). Check the result with `pl-db-cli user list` on a DB copy before the cutover.
2. **Configure the provider to look users up by email:** `--auth.look-up-attr=<id>=email` and `--auth.map.email=<id>=email`.
3. **Have each user sign in.** The first login with a seeded email adopts that account: same `user_id`, so every project, grant and root follows, and the original login is kept. Nothing is copied or deleted.

Requirements and limits:

- **Emails must be unique** across user records. If two records share one, adoption is refused (logged as an error) and the user signs in as a separate identity. Fix the duplicate and have them sign in again.
- **Seed the emails before anyone signs in through the new provider.** A user who signed in earlier already has a second account with the same email, which is the duplicate case above. Remove it with `pl-cli admin delete-user` ([Step 3b](#step-3b--optional-remove-a-duplicate-account)). It re-homes the projects and frees the login.
- If identities cannot be matched by email, use the [procedure](#procedure) below.

## Tools

| Tool | Ships in | Used for |
|---|---|---|
| `platforma --migrate-blobs-to-primary` | backend binary | copy library/static-storage blobs used by projects into primary storage before an access change |
| `pl-cli admin copy-project` | `@platforma-sdk/pl-cli` (`npx @platforma-sdk/pl-cli@latest`) | copy a project from the LDAP login to the SSO username |
| `pl-cli project delete` | `@platforma-sdk/pl-cli` | delete the old LDAP-owned copy after verification |
| `pl-cli admin delete-user` | `@platforma-sdk/pl-cli` | remove a whole account, re-homing or discarding its projects |

There is **no atomic move** for one project: run `admin copy-project`, check that the target user sees it, then `project delete` the original. To re-home a user's **whole** root in one step, use `admin delete-user --move-projects-to` ([Step 3b](#step-3b--optional-remove-a-duplicate-account)). Prefer the per-project route while you want both copies side by side.

## Procedure

The steps use the legacy `--sso-idp-*` flags. `auth.*` equivalents: `--auth.sso.issuer` / `--auth.sso.client-id`. The identity claim is `--auth.look-up-attr` (plus `--auth.map.login=<id>=<claim>`). Admin comes from `--auth.admin-user` or a `--auth.role.*` rule. The two schemes cannot be combined.

### Step 0 — Decide the identity mapping

List every active LDAP login and the SSO username it becomes. Choose the `--sso-idp-user-id-claim` (new scheme: `--auth.look-up-attr`) whose value equals that SSO username for each user. Otherwise the procedure re-homes data to the wrong owner.

### Step 1 — (Conditional) Migrate blobs to primary storage

Only when a data library uses **static-access** storage that becomes **SSO-federated** after the cutover. Federated access derives per-user credentials from the SSO token, so blobs written under static access stay readable only if they are in primary storage. Run this **while the source storage is still static:**

```bash
platforma --migrate-blobs-to-primary <SOURCE_STORAGE_ID>
```

It copies every raw data file used by existing projects into primary storage (not the whole library), then exits. Exit 0: all copied. Non-zero: some blobs failed. Inspect the logs and **do not cut over** until it exits clean.

### Step 2 — Configure SSO and admin access

Bring up the SSO-configured instance (fresh install or reconfiguration). Set at least `--sso-idp-issuer`, `--sso-idp-client-id` and the `--sso-idp-user-id-claim` from Step 0.

`admin copy-project` needs admin access. Add `--admin-user <ID>` at backend startup, where `<ID>` matches the value of the identity claim.

### Step 3 — Re-home each project

Per user and per project: copy from the LDAP login to the SSO username, verify, then delete the original. `admin copy-project` leaves the original with the LDAP user.

```bash
npx @platforma-sdk/pl-cli@latest admin copy-project \
  --address <SERVER> \
  --admin-user <CTRL_USER> --admin-password <CTRL_PASS> \
  --source-user <LDAP_LOGIN> \
  --source-project <PROJECT_ID_OR_LABEL> \
  --target-user <SSO_USERNAME>
```

Confirm the SSO user sees the project, then remove the original:

```bash
npx @platforma-sdk/pl-cli@latest project delete <PROJECT_ID> \
  --address <SERVER> \
  --admin-user <CTRL_USER> --admin-password <CTRL_PASS> \
  --target-user <LDAP_LOGIN> \
  --force
```

`project delete` permanently destroys the copy owned by `--target-user` (the LDAP owner, never the SSO user). Do delete it: otherwise Platforma keeps the old project forever, even after the SSO user deletes their copy.

### Step 3b — (Optional) Remove a duplicate account

The pre-cutover account still appears in the sharing user picker, and the projects in its root keep taking part in deduplication. `admin delete-user` removes it. If the account still owns projects, you must choose their fate:

```bash
# Re-home every project to the SSO account, then delete the LDAP account.
npx @platforma-sdk/pl-cli@latest admin delete-user <LDAP_LOGIN> \
  --address <SERVER> \
  --admin-user <CTRL_USER> --admin-password <CTRL_PASS> \
  --move-projects-to <SSO_USERNAME>
```

```bash
# Or discard the projects with the account, after Step 3 copied everything worth keeping.
npx @platforma-sdk/pl-cli@latest admin delete-user <LDAP_LOGIN> \
  --address <SERVER> \
  --admin-user <CTRL_USER> --admin-password <CTRL_PASS> \
  --delete-projects
```

- `--move-projects-to` re-attaches the same project resources, no copy and no re-verification. A name already used in the target account gets a suffix.
- Both forms list the affected projects and ask for confirmation. `--force` skips the prompt.
- Deletion is irreversible. It removes the account record, every identity-index entry that resolved to it (login, email and any alternative of either), its grants and its root resource. It also **frees those values**: if the person signs in again, they get a clean account.

### Step 4 — Confirm and lock down

Confirm that a real user can sign in via SSO and reach their re-homed projects.
