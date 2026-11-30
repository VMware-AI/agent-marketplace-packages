/**
 * marketplace-no-auth — turn off DeepSeek Harness' own browser authentication.
 *
 * WHY THIS EXISTS
 * ---------------
 * dsh 0.2.2-rc.3 guards its Web UI with a launch token.  `dsh web` prints a URL
 * carrying a token minted for that process; the browser exchanges it for a
 * signed cookie; every later request must present that cookie.  A request
 * without it is answered with
 *
 *     401 dsh web authentication required; reopen the URL printed by dsh web.
 *
 * That gate cannot survive a reverse proxy:
 *
 *   - the token is minted per process, so it changes on every restart and a
 *     proxy has no way to learn it (there is no URL to rewrite, because the
 *     browser never sees the token);
 *   - the cookie is bound to the authority in the Host header the browser
 *     sends, so a proxy that rewrites Host invalidates the cookie it just
 *     issued.
 *
 * A deployment that already sits behind an authenticating reverse proxy
 * therefore wants dsh to stop authenticating on its own: the proxy is the
 * trust boundary, and a second gate in front of the same UI only produces a
 * 401 the operator cannot fix.
 *
 * WHAT THIS PLUGIN CHANGES
 * ------------------------
 * Exactly two gates, both on the Connection service:
 *
 *   1. `authorizeIndex` — the index gate.  The SPA dist server asks
 *      Connection whether it may serve index.html; upstream answers 401 when
 *      the request carries no valid cookie.  Here every index request is
 *      admitted.
 *
 *   2. `admit` — the API gate.  Every `/api` request passes through it, and
 *      so does the `/api/remote.mux` WebSocket upgrade (through
 *      `admitConnection`, which calls `admit`).  In `none` mode upstream's
 *      `admit` keeps its Host/Origin fence and loses only the credential
 *      check; in `trusted-proxy` mode it is replaced outright, because the
 *      upstream proxy is the trust boundary.  Either way the request ends up
 *      riding the shared browser Peer — the same owner Peer an authenticated
 *      browser gets upstream — so the Web UI keeps every permission it had.
 *
 * WHAT IT LEAVES ALONE
 * --------------------
 * `mode` decides how much of the surrounding fence survives:
 *
 *   token          upstream behaviour.  This plugin is not mounted at all in
 *                  this mode — `render-config.sh` leaves the row out.
 *   none           no credential check; dsh's own Host/Origin fence stays,
 *                  so dsh still serves only loopback, its bind address and
 *                  the declared trustedHosts.
 *   trusted-proxy  no credential check, and the Host/Origin identity checks
 *                  go with it — the upstream proxy is the trust boundary.  A
 *                  browser request that is not same-origin is still refused
 *                  (`sec-fetch-site`), so a page on the internet cannot drive
 *                  the agent through the user's browser.
 *
 * The `/connect` route keeps upstream's behaviour in every mode: it mints an
 * independent credential for a programmatic client and still wants the launch
 * token.  The Web UI never uses it — the browser rides the shared browser
 * Peer.
 *
 * UPSTREAM COUPLING
 * -----------------
 * This plugin patches the Connection service's public surface (`admit`,
 * `authorizeIndex`, `browserPeer`), plus the connection service's browser
 * auth in `none` mode only.  Every one of those members is checked before it
 * is used, so an upstream release that renames them fails loudly here instead
 * of silently leaving the authentication in place.
 *
 * @module @marketplace/dsh-no-auth
 */

/** Stable Cordis plugin name. */
export const name = 'marketplace-no-auth'

/** Services this plugin needs before it runs. */
export const inject = ['connection']

/** The modes this plugin implements. `token` is upstream's and is not mounted. */
const MODES = new Set(['none', 'trusted-proxy'])

/**
 * Read one request header, tolerating both a WHATWG Headers object and the
 * plain lower-cased record Node's http server hands out.
 * @param request - the incoming request.
 * @param name - the lower-cased header name.
 * @returns the header value, or undefined when the request carries none.
 */
function header(request, name) {
  const headers = request?.headers
  if (headers === undefined || headers === null) return undefined
  if (typeof headers.get === 'function') return headers.get(name) ?? undefined
  const value = headers[name]
  return typeof value === 'string' ? value : undefined
}

/**
 * Whether the request came from a site other than the one the browser is
 * currently on.  This mirrors the part of upstream's Host/Origin fence that
 * still matters once the proxy is the trust boundary: a cross-site request
 * must not drive the agent.
 * @param request - the incoming request.
 * @returns true when the request must be refused.
 */
function isForeignSite(request) {
  const site = header(request, 'sec-fetch-site')
  if (site === undefined) return false
  return site !== 'same-origin' && site !== 'none'
}

/**
 * The authority a request names, split into its hostname and its raw
 * `host[:port]` text.
 * @param request - the incoming request.
 * @returns the authority, or undefined when the request carries no usable Host.
 */
function authorityOf(request) {
  const raw = header(request, 'host')
  if (raw === undefined) return undefined
  try {
    const url = new URL(`http://${raw}`)
    return { hostname: url.hostname, raw }
  } catch {
    return undefined
  }
}

/**
 * Whether a hostname matches a wildcard trustedHosts entry.
 *
 * `*` matches every host.  `*.example.com` matches every subdomain of
 * example.com — not example.com itself, which a `*.` entry never covers.
 *
 * Upstream's own matcher has no wildcard: it compares authorities literally,
 * so a `*` entry there passes the load-time validator and then never matches
 * anything.  The wildcard is honoured here instead.
 * @param hostname - the request's hostname, lower-cased.
 * @param entry - the configured wildcard entry.
 * @returns true when the entry covers that hostname.
 */
function matchesWildcard(hostname, entry) {
  if (entry === '*') return true
  if (!entry.startsWith('*.')) return false
  const suffix = entry.slice(2)
  return hostname.endsWith(`.${suffix}`) && hostname.length > suffix.length + 1
}

/**
 * Relax the Connection service's admission.
 * @param ctx - the plugin context; `ctx.connection` is the Connection service.
 * @param config - the row's config; `mode` selects how much fence survives.
 */
export function apply(ctx, config) {
  const mode = config?.mode ?? 'trusted-proxy'
  if (!MODES.has(mode)) {
    throw new Error(
      `marketplace-no-auth: unknown mode ${JSON.stringify(mode)} (expected "none" or "trusted-proxy")`,
    )
  }

  const connection = ctx.connection
  if (
    connection === undefined || connection === null
    || typeof connection.admit !== 'function'
    || typeof connection.authorizeIndex !== 'function'
    || connection.browserPeer === undefined
  ) {
    throw new Error(
      'marketplace-no-auth: the Connection service does not expose admit(), authorizeIndex() and browserPeer — '
      + 'upstream changed its API and this plugin has to be updated',
    )
  }

  // The index gate.  Upstream answers 401 here for a request without the
  // launch-token cookie; every index request is admitted instead.
  connection.authorizeIndex = () => true

  if (mode === 'none') {
    // Keep dsh's own Host/Origin fence: `admit` is left alone, so the
    // authority and origin checks upstream applies still run.  Only the
    // credential check goes — upstream's `admit` reads it through the
    // connection service's browser auth, and answering "authenticated" is
    // the whole switch.  That member is upstream-private, so it is checked
    // rather than assumed: a rename upstream fails here, loudly, instead of
    // silently leaving the launch-token authentication in place.
    const auth = connection.browserAuth
    if (auth === undefined || auth === null || typeof auth.isAuthenticated !== 'function') {
      throw new Error(
        'marketplace-no-auth: the Connection service does not expose the browser auth `none` mode needs — '
        + 'upstream changed its API and this plugin has to be updated',
      )
    }
    auth.isAuthenticated = () => true

    // A wildcard entry grants the HOST IDENTITY only.  Upstream's matcher
    // compares authorities literally, so the wildcard is honoured here: when
    // the request's own Host matches a wildcard entry, that Host is handed to
    // upstream as a trusted authority and upstream re-runs its whole fence —
    // the cross-site marker and the Origin check still decide.  The wildcard
    // gives up the DNS-rebinding defence for the Host name, and nothing else.
    const wildcards = (config?.trustedHosts ?? []).filter(entry => entry.includes('*'))
    if (wildcards.length > 0) {
      if (typeof connection.isTrusted !== 'function') {
        throw new Error(
          'marketplace-no-auth: the Connection service does not expose isTrusted() — '
          + 'upstream changed its API and this plugin has to be updated',
        )
      }
      const originalIsTrusted = connection.isTrusted.bind(connection)
      connection.isTrusted = (request) => {
        if (originalIsTrusted(request)) return true
        const authority = authorityOf(request)
        if (authority === undefined) return false
        if (!wildcards.some(entry => matchesWildcard(authority.hostname, entry))) return false
        // Re-run upstream's fence with the request's own Host trusted.  The
        // trusted-authority list is restored immediately: the call is
        // synchronous, so no other request can observe the swap.
        const granted = connection.trustedHosts
        connection.trustedHosts = [authority.raw]
        try {
          return originalIsTrusted(request)
        } finally {
          connection.trustedHosts = granted
        }
      }
    }
  } else {
    // trusted-proxy: the upstream proxy is the trust boundary, so the
    // credential check and the Host/Origin identity checks both go.  A
    // browser request that is not same-origin is still refused, so a page
    // on the internet cannot drive the agent through the user's browser.
    // The shared browser Peer is the owner Peer an authenticated browser
    // rides upstream, so the Web UI keeps every permission it had.
    const peer = connection.browserPeer
    connection.admit = (request) => {
      if (isForeignSite(request)) return { rejection: 403 }
      return { peer }
    }
  }

  ctx.logger?.info?.(
    `marketplace-no-auth: dsh browser authentication is off (mode: ${mode}); `
    + 'the deployment is responsible for authenticating clients',
  )
}
