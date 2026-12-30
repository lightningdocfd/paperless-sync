# Running Paperless Sync against a Paperless-ngx behind SSO (Traefik + Authentik)

Paperless Sync talks to Paperless with `Authorization: Token …` and a handful of REST calls
(`/api/documents/post_document/`, `/api/tasks/`, `/api/tags/`, `/api/correspondents/`,
`/api/document_types/`, `/api/documents/`). An SSO proxy in front of Paperless answers those
with an HTTP 302 to the login page instead, because the app has no browser session cookie.
Paperless Sync detects that and reports "Server is behind an SSO proxy" rather than treating the
login page as a stored document — but it still cannot upload.

There are two supported ways through.

## Option A — a header-keyed bypass router

Traefik routes the `/api` prefix to Paperless **without** the forward-auth middleware when
the request carries a secret header. The router already exists on the Paperless container
labels:

```yaml
traefik.http.routers.paperless-api-token.rule: >-
  Host(`paperless.example.com`) && PathPrefix(`/api`) && Header(`X-Api-Token`, `<long random secret>`)
traefik.http.routers.paperless-api-token.priority: "2100"
traefik.http.routers.paperless-api-token.middlewares: chain-api-bypass@file
```

`chain-api-bypass` strips any client-supplied identity headers, injects a trusted
`X-Authentik-Email`, and applies the API rate limit. Paperless runs with
`PAPERLESS_ENABLE_HTTP_REMOTE_USER_API=true` and `PAPERLESS_HTTP_REMOTE_USER_HEADER_NAME=HTTP_X_AUTHENTIK_EMAIL`,
so a request that reaches it through this chain is authenticated **as the injected user**.

In Paperless Sync, Settings → Connection → Custom Headers, add:

| Header        | Value                                   |
|---------------|-----------------------------------------|
| `X-Api-Token` | the secret from the Traefik router rule |

Then press **Test Connection**. It should report `Connected · N documents on server`.

Behaviour to be aware of:

- Custom headers ride on **every** request the app makes — uploads, task polling, metadata
  lookups, the connection test, the reachability probe, and the username/password token
  exchange.
- Because the proxy authenticates the request, the Paperless **API token field may be left
  empty**. If you do fill it in, it is sent too, but Paperless honours the remote-user
  identity first: an invalid token does **not** produce a 401 while the header is present.
- The header value is stored in the same Keychain vault as the token and password, never in
  `UserDefaults`, and diagnostics exports show neither names nor values, only a salted hash of each name.
- Header names `authorization`, `cookie`, `host`, `content-type`, `content-length` and
  `transfer-encoding` are reserved and silently dropped if you add them.

### Server-side hardening (recommended, not done by the app)

If the injected identity is a superuser account, anyone holding the header value
can read and delete every document. Create a `bypass@example.com` account without superuser
rights and point `add-bypass-headers` at it (or at a dedicated `paperlesssync` user
with only the *add document*, *view tag/correspondent/document type*, and *view task*
permissions) so the secret only grants what the uploader needs. Uploads will then be owned
by that user — set the document owner/permissions defaults accordingly.

## Option B — Authentik "unauthenticated paths"

On the Authentik proxy provider, set **Unauthenticated Paths** to `^/api/.*`. Paperless's
own token check then guards those paths and Paperless Sync needs no custom header at all. This
also exposes `/api/token/` to password guessing from anywhere the proxy is reachable, so
keep the rate limit in front of it. Option A is the more common choice.

## Two things to watch for

**DNS must resolve the hostname to the LAN.** If your Mac lists the ISP's IPv6 resolver
(learned from router advertisements) ahead of `<router-ip>`,
`paperless.example.com` can intermittently resolve to Cloudflare's public addresses instead
of `<paperless-lan-ip>`. Requests then hit the Cloudflare tunnel, whose bot challenge answers
every API call with a `403` "Just a moment…" HTML page. Paperless Sync now treats such a page as
a transient proxy interception (normal backoff, no auth lockout, no permanent failure), but
nothing uploads until the name resolves locally again. Fix at the source: use a resolver that returns the LAN address (for example one on the Paperless
host: `dig @<paperless-lan-ip> paperless.example.com` → `<paperless-lan-ip>`). In System Settings → Network → DNS put
`<paperless-lan-ip>` first, with `<router-ip>` as fallback, or add a Cloudflare WAF skip rule for
`/api/*` requests carrying the header.

**Duplicates are stored, not rejected.** Paperless ≥ 3 only refuses a duplicate upload when
`PAPERLESS_CONSUMER_DELETE_DUPLICATES=true`; on a server that does not set it, a second upload
of identical bytes becomes a second document (two documents, one
checksum). Paperless Sync's own local and server-side dedup are therefore what prevents
duplicates; the "duplicate verdict → keep file, mark skipped" path only fires on servers with
that flag on.

## What does not work

- Authentik's *basic-auth / bearer* header interception is not usable: Paperless Sync reserves
  the `Authorization` header for Paperless's own token and does not send two of them.
- Plain `http://<host>:8000` addresses stop answering once Paperless publishes no host port and is
  only reachable through the proxy over HTTPS with a public certificate. Neither "allow self-signed
  certificates" nor pinning is needed in that case.
