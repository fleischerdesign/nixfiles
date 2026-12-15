"""Let the ingress' Authentik forward-auth log in to the browser interface.

The browser behind `openchamber.vyrx.de` is authenticated by the ingress, but the
app only knows its own UI password and bearer client tokens. This patch adds a
second way to obtain a normal UI session: a request from a configured reverse
proxy peer that carries Authentik's identity header. The trusted peer is the raw
TCP peer address, never a forwarded header, and the ingress strips client-supplied
X-Authentik-* headers before forward-auth copies the trusted ones. Without
OPENCHAMBER_PROXY_AUTH_PEERS the patch changes nothing, so direct WireGuard
clients, desktops and mobile pairing keep using their password and tokens.

It is deliberately exact and fails loudly when upstream changes the auth shape,
so an OpenChamber update cannot silently drop the trust check or the WebSocket
path.
"""

from pathlib import Path
import sys


UI_AUTH = Path("packages/web/server/lib/ui-auth/ui-auth.ts")
MARKER = "// nixfiles proxy auth"

PEERS_NEEDLE = """export const createUiAuth = ({
  password,
  cookieName = SESSION_COOKIE_NAME,
  sessionTtlMs = SESSION_TTL_MS,
  trustedSessionTtlMs = TRUSTED_DEVICE_SESSION_TTL_MS,
  readSettingsFromDiskMigrated,
  clientAuthController = null,
  requireClientAuth = false,
}: UiAuthOptions = {}) => {
  const normalizedPassword = normalizePassword(password);
  const urlAuthTokens = new Map<string, UrlAuthEntry>();
"""

PEERS_PATCHED = """// nixfiles proxy auth: requests from a trusted reverse proxy that carry an Authentik identity
// are treated as a login. The proxy is matched by its raw TCP peer address, never by forwarded
// headers, and only after the ingress stripped and re-copied the identity header.
const PROXY_AUTH_PEERS_ENV = 'OPENCHAMBER_PROXY_AUTH_PEERS';

const normalizeProxyPeerAddress = (value: unknown) => {
  if (!isString(value)) return '';
  let normalized = value.trim().toLowerCase();
  if (normalized.startsWith('[') && normalized.endsWith(']')) {
    normalized = normalized.slice(1, -1);
  }
  if (normalized.startsWith('::ffff:')) {
    normalized = normalized.slice(7);
  }
  return normalized;
};

const requestPeerAddress = (req: unknown) => {
  const socket = (req as { socket?: { remoteAddress?: unknown } } | null | undefined)?.socket;
  return normalizeProxyPeerAddress(socket?.remoteAddress);
};

export const createUiAuth = ({
  password,
  cookieName = SESSION_COOKIE_NAME,
  sessionTtlMs = SESSION_TTL_MS,
  trustedSessionTtlMs = TRUSTED_DEVICE_SESSION_TTL_MS,
  readSettingsFromDiskMigrated,
  clientAuthController = null,
  requireClientAuth = false,
}: UiAuthOptions = {}) => {
  const normalizedPassword = normalizePassword(password);
  const urlAuthTokens = new Map<string, UrlAuthEntry>();
  const proxyAuthPeers = new Set(
    String(process.env[PROXY_AUTH_PEERS_ENV] ?? '')
      .split(',')
      .map((peer) => normalizeProxyPeerAddress(peer))
      .filter((peer) => peer.length > 0),
  );
  const isProxyAuthenticated = (req: AuthRequest): boolean => {
    if (proxyAuthPeers.size === 0) return false;
    const peer = requestPeerAddress(req);
    if (!peer || !proxyAuthPeers.has(peer)) return false;
    const rawUsername = req.headers?.['x-authentik-username'];
    const username = Array.isArray(rawUsername) ? rawUsername[0] : rawUsername;
    return isString(username) && username.trim().length > 0;
  };
"""

SESSION_NEEDLE = """  const issueSession = async (req: Request, res: Response, { trustDevice = false } = {}) => {
    const ttlMs = resolveSessionTtlMs(trustDevice);
    const { SignJWT } = await loadJose();
    const token = await new SignJWT({ type: 'ui-session' })
      .setProtectedHeader({ alg: 'HS256' })
      .setIssuedAt()
      .setExpirationTime(ttlMs / 1000 + 's')
      .sign(jwtSecret);
    setSessionCookie(req, res, token, ttlMs);
    return token;
  };
"""

SESSION_PATCHED = """  const createSessionToken = async ({ trustDevice = false } = {}) => {
    const ttlMs = resolveSessionTtlMs(trustDevice);
    const { SignJWT } = await loadJose();
    return new SignJWT({ type: 'ui-session' })
      .setProtectedHeader({ alg: 'HS256' })
      .setIssuedAt()
      .setExpirationTime(ttlMs / 1000 + 's')
      .sign(jwtSecret);
  };

  const issueSession = async (req: Request, res: Response, { trustDevice = false } = {}) => {
    const ttlMs = resolveSessionTtlMs(trustDevice);
    const token = await createSessionToken({ trustDevice });
    setSessionCookie(req, res, token, ttlMs);
    return token;
  };

  const proxySessionToken = async (req: AuthRequest, res: CookieResponse) => {
    if (!isProxyAuthenticated(req)) return null;
    const existing = getTokenFromRequest(req);
    if (await isSessionValid(existing)) return existing;
    const token = await createSessionToken();
    if (res !== null) {
      const ttlMs = resolveSessionTtlMs(false);
      const header = buildCookie({
        name: sessionCookieNameForRequest(req, cookieName),
        value: encodeURIComponent(token),
        maxAge: Math.floor(ttlMs / 1000),
        secure: isSecureRequest(req),
      });
      res.setHeader('Set-Cookie', header);
    }
    return token;
  };
"""

GUARDS_NEEDLE = """    const clientAuth = await authenticateClientRequest(req);
    if (clientAuth) {
      return next();
    }
    clearSessionCookie(req, res);
    return respondUnauthorized(req, res);
  };

  const requireSessionAuth = async (req: Request, res: Response, next: NextFunction) => {
    if (req.method === 'OPTIONS') {
      return next();
    }
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token)) {
      return next();
    }
    clearSessionCookie(req, res);
    return respondUnauthorized(req, res);
  };
"""

GUARDS_PATCHED = """    const clientAuth = await authenticateClientRequest(req);
    if (clientAuth) {
      return next();
    }
    if (await proxySessionToken(req, res)) {
      return next();
    }
    clearSessionCookie(req, res);
    return respondUnauthorized(req, res);
  };

  const requireSessionAuth = async (req: Request, res: Response, next: NextFunction) => {
    if (req.method === 'OPTIONS') {
      return next();
    }
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token)) {
      return next();
    }
    if (await proxySessionToken(req, res)) {
      return next();
    }
    clearSessionCookie(req, res);
    return respondUnauthorized(req, res);
  };
"""

STATUS_NEEDLE = """    const clientAuth = await authenticateClientRequest(req);
    if (clientAuth) {
      res.json({ authenticated: true, scope: 'client' });
      return;
    }
    clearSessionCookie(req, res);
    res.status(401).json({ authenticated: false, locked: true });
  };
"""

STATUS_PATCHED = """    const clientAuth = await authenticateClientRequest(req);
    if (clientAuth) {
      res.json({ authenticated: true, scope: 'client' });
      return;
    }
    if (await proxySessionToken(req, res)) {
      res.json({ authenticated: true });
      return;
    }
    clearSessionCookie(req, res);
    res.status(401).json({ authenticated: false, locked: true });
  };
"""

RESOLVE_TOKEN_NEEDLE = """  const resolveAuthenticatedSessionToken = async (req: AuthRequest, { allowUrlToken = true } = {}) => {
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token)) {
      return token;
    }
    const clientAuth = await authenticateClientRequest(req, { allowUrlToken });
    return clientAuth ? clientSessionToken(clientAuth) : null;
  };
"""

RESOLVE_TOKEN_PATCHED = """  const resolveAuthenticatedSessionToken = async (req: AuthRequest, { allowUrlToken = true } = {}) => {
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token)) {
      return token;
    }
    const clientAuth = await authenticateClientRequest(req, { allowUrlToken });
    if (clientAuth) {
      return clientSessionToken(clientAuth);
    }
    return proxySessionToken(req, null);
  };
"""

RESOLVE_CONTEXT_NEEDLE = """  const resolveAuthContext = async (req: AuthRequest, _res: CookieResponse, { allowClientAuth = true, allowUrlToken = true } = {}): Promise<AuthContext | null> => {
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token)) {
      return { type: 'session', token };
    }
    if (!allowClientAuth) return null;
    const clientAuth = await authenticateClientRequest(req, { allowUrlToken });
    return clientAuth ? clientAuthContext(clientAuth) : null;
  };
"""

RESOLVE_CONTEXT_PATCHED = """  const resolveAuthContext = async (req: AuthRequest, _res: CookieResponse, { allowClientAuth = true, allowUrlToken = true } = {}): Promise<AuthContext | null> => {
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token)) {
      return { type: 'session', token };
    }
    const proxyToken = await proxySessionToken(req, _res);
    if (proxyToken) {
      return { type: 'session', token: proxyToken };
    }
    if (!allowClientAuth) return null;
    const clientAuth = await authenticateClientRequest(req, { allowUrlToken });
    return clientAuth ? clientAuthContext(clientAuth) : null;
  };
"""

REPLACEMENTS = [
    ("trusted-peer helper", PEERS_NEEDLE, PEERS_PATCHED),
    ("session minting", SESSION_NEEDLE, SESSION_PATCHED),
    ("auth guards", GUARDS_NEEDLE, GUARDS_PATCHED),
    ("session status", STATUS_NEEDLE, STATUS_PATCHED),
    ("upgrade token resolution", RESOLVE_TOKEN_NEEDLE, RESOLVE_TOKEN_PATCHED),
    ("auth context resolution", RESOLVE_CONTEXT_NEEDLE, RESOLVE_CONTEXT_PATCHED),
]


def patch(path: Path) -> None:
    text = path.read_text()
    if MARKER in text:
        return
    added = "".join(replacement for _, _, replacement in REPLACEMENTS)
    # A fix must never bypass the app's own auth outside the configured ingress peers.
    if "req.ip" in added or "x-forwarded-for" in added.lower():
        raise SystemExit(f"{path}: proxy auth must match the raw TCP peer, not forwarded addresses")
    for label, needle, replacement in REPLACEMENTS:
        count = text.count(needle)
        if count != 1:
            raise SystemExit(
                f"{path}: expected exactly one {label} block, found {count}. "
                "OpenChamber's ui-auth shape changed; review the proxy-auth patch."
            )
        text = text.replace(needle, replacement, 1)
    path.write_text(text)


def main(root: Path) -> None:
    path = root / UI_AUTH
    patch(path)
    text = path.read_text()
    if MARKER not in text or "OPENCHAMBER_PROXY_AUTH_PEERS" not in text:
        raise SystemExit(f"{path}: proxy-auth patch is missing after patching")
    print("OpenChamber ui-auth accepts ingress forward-auth from configured peers")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: patch-proxy-auth.py <openchamber-source>")
    main(Path(sys.argv[1]))
