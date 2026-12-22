import dotenv from 'dotenv';

dotenv.config();

const defaultDatabaseUrl = 'postgresql://tee_admin:tee_local_password@localhost:5432/tee_voting';
const runningOnVercel = Boolean(process.env.VERCEL);
const rawDatabaseUrl = process.env.DATABASE_URL || (runningOnVercel ? '' : defaultDatabaseUrl);

if (!rawDatabaseUrl) {
  throw new Error('DATABASE_URL is required for Vercel deployments.');
}

function parseBoolean(value: string | undefined): boolean | undefined {
  if (value === undefined) {
    return undefined;
  }

  const normalizedValue = value.trim().toLowerCase();

  if (['1', 'true', 'yes', 'on'].includes(normalizedValue)) {
    return true;
  }

  if (['0', 'false', 'no', 'off'].includes(normalizedValue)) {
    return false;
  }

  return undefined;
}

function parsePositiveInteger(value: string | undefined, fallback: number): number {
  if (value === undefined) {
    return fallback;
  }

  const parsed = parseInt(value, 10);
  return Number.isNaN(parsed) || parsed < 0 ? fallback : parsed;
}

function normalizeDatabaseUrl(databaseUrl: string): string {
  const [baseUrl, queryString] = databaseUrl.split('?', 2);

  if (!queryString) {
    return databaseUrl;
  }

  const params = new URLSearchParams(queryString);
  params.delete('sslmode');

  const normalizedQueryString = params.toString();
  return normalizedQueryString ? `${baseUrl}?${normalizedQueryString}` : baseUrl;
}

function normalizeOrigin(origin: string): string {
  return origin.trim().replace(/\/+$/, '');
}

function normalizeCorsOrigins(rawOrigins: string): string[] {
  const origins = rawOrigins
    .split(',')
    .map((origin) => normalizeOrigin(origin))
    .filter(Boolean);

  return origins.length > 0 ? origins : ['http://localhost:3000'];
}

const isSupabaseConnection = /supabase\.co|pooler\.supabase\.com/i.test(rawDatabaseUrl);
const databaseSsl = parseBoolean(process.env.DATABASE_SSL) ?? isSupabaseConnection;
const databaseSslRejectUnauthorized =
  parseBoolean(process.env.DATABASE_SSL_REJECT_UNAUTHORIZED) ?? Boolean(process.env.DATABASE_SSL_CA);
const defaultPoolMax = runningOnVercel ? '1' : '10';
const parsedDatabasePoolMax = parseInt(process.env.DATABASE_POOL_MAX || defaultPoolMax, 10);

export const env = {
  port: parseInt(process.env.PORT || '3001', 10),
  nodeEnv: process.env.NODE_ENV || 'development',
  azure: {
    clientId: process.env.AZURE_CLIENT_ID || '',
    tenantId: process.env.AZURE_TENANT_ID || '',
  },
  jwtSecret: process.env.JWT_SECRET || '',
  voteTokenSecret: process.env.VOTE_TOKEN_SECRET || process.env.JWT_SECRET,
  databaseUrl: normalizeDatabaseUrl(rawDatabaseUrl),
  databaseSsl,
  databaseSslRejectUnauthorized,
  // PEM de la CA de Supabase. Vercel admite saltos de linea reales o escapados como \n.
  databaseSslCa: process.env.DATABASE_SSL_CA?.replace(/\\n/g, '\n'),
  databasePoolMax: Number.isNaN(parsedDatabasePoolMax) ? 10 : parsedDatabasePoolMax,
  corsOrigin: normalizeCorsOrigins(process.env.CORS_ORIGIN || 'http://localhost:3000'),
  // Nº de saltos de proxy de confianza. En Vercel debe ser >=1 para que req.ip use
  // X-Forwarded-For correctamente (evita ERR_ERL_UNEXPECTED_X_FORWARDED_FOR).
  trustProxyHops: parsePositiveInteger(process.env.TRUST_PROXY_HOPS, runningOnVercel ? 1 : 0),
  rateLimit: {
    enabled: parseBoolean(process.env.RATE_LIMIT_ENABLED) ?? true,
    windowMs: parsePositiveInteger(process.env.RATE_LIMIT_WINDOW_MS, 15 * 60 * 1000),
    generalMax: parsePositiveInteger(process.env.RATE_LIMIT_GENERAL_MAX, 300),
    // Solo cuenta intentos de login FALLIDOS (ver skipSuccessfulRequests en index.ts). Aun asi
    // la cubeta es por IP y un campus entero comparte una por NAT, asi que el tope debe
    // absorber los fallos legitimos de un pico (sobre todo idTokens expirados).
    authMax: parsePositiveInteger(process.env.RATE_LIMIT_AUTH_MAX, 100),
  },
};
