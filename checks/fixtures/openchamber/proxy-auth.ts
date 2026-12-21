// fixture: trusted-peer helper
export const createUiAuth = ({
  password,
  cookieName = SESSION_COOKIE_NAME,
  sessionTtlMs = SESSION_TTL_MS,
  trustedSessionTtlMs = TRUSTED_DEVICE_SESSION_TTL_MS,
  readSettingsFromDiskMigrated,
  clientAuthController = null,
  requireClientAuth = false,
  accountLogin = null,
}: UiAuthOptions = {}) => {
  const normalizedPassword = normalizePassword(password);
  const urlAuthTokens = createUrlAuthTokens();
  const stopRevocations = clientAuthController?.subscribeRevoked?.(urlAuthTokens.revokeClient) ?? (() => undefined);
  const issueUrlAuthTokenForSession = urlAuthTokens.issue;
  const accountLoginStatus = () => ({ available: accountLogin?.target() != null });

// fixture: session minting
  const issueSession = async (req: Request, res: Response, { trustDevice = false, account = null }: { trustDevice?: boolean; account?: SessionAccount | null } = {}) => {
    const ttlMs = resolveSessionTtlMs(trustDevice);
    const { SignJWT } = await loadJose();
    const token = await new SignJWT(account ? sessionClaimsOf(account) : { type: 'ui-session' })
      .setProtectedHeader({ alg: 'HS256' })
      .setIssuedAt()
      .setExpirationTime(ttlMs / 1000 + 's')
      .sign(jwtSecret);
    setSessionCookie(req, res, token, ttlMs);
    return token;
  };

// fixture: auth guards
  const requireAuth = async (req: Request, res: Response, next: NextFunction) => {
    if (req.method === 'OPTIONS') {
      return next();
    }
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token, req)) {
      return next();
    }
    const clientAuth = await authenticateClientRequest(req);
    if (clientAuth) {
      return next();
    }
    clearSessionCookie(req, res);
    return void (answerPendingAccountAccess(req, res) || respondUnauthorized(req, res));
  };

  const requireSessionAuth = async (req: Request, res: Response, next: NextFunction) => {
    if (req.method === 'OPTIONS') {
      return next();
    }
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token, req)) {
      return next();
    }
    clearSessionCookie(req, res);
    return respondUnauthorized(req, res);
  };

// fixture: session status
    const clientAuth = await authenticateClientRequest(req);
    if (clientAuth) {
      return sendSessionStatus(res, 200, { authenticated: true, scope: 'client' });
    }
    clearSessionCookie(req, res, true);
    if (answerPendingAccountAccess(req, res)) return;
    sendSessionStatus(res, 401, { authenticated: false, locked: true, accountLogin: lockedAccountLogin(accountLoginStatus(), req) });
  };

// fixture: upgrade token resolution
  const resolveAuthenticatedSessionToken = async (req: AuthRequest, { allowUrlToken = true } = {}) => {
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token, req)) {
      return token;
    }
    const clientAuth = await authenticateClientRequest(req, { allowUrlToken });
    return clientAuth ? clientSessionToken(clientAuth) : null;
  };

// fixture: auth context resolution
  const resolveAuthContext = async (req: AuthRequest, _res: CookieResponse, { allowClientAuth = true, allowUrlToken = true } = {}): Promise<AuthContext | null> => {
    const token = getTokenFromRequest(req);
    if (await isSessionValid(token, req)) {
      return { type: 'session', token };
    }
    if (!allowClientAuth) return null;
    const clientAuth = await authenticateClientRequest(req, { allowUrlToken });
    return clientAuth ? clientAuthContext(clientAuth) : null;
  };
