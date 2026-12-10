import { Router } from 'express';
import rateLimit from 'express-rate-limit';
import { z } from 'zod';
import { authenticate } from '../../middleware/authenticate';
import { getGeneralRateLimitKey } from '../../config/rate-limit';
import { validateBody } from '../../middleware/validateRequest';
import { AppError } from '../../errors/appError';

// ponytail: nombres de los tipos del espacio SOP (Jira en español); si los renombran en Jira, usar JIRA_TYPE_*.
const TYPES = {
  bug: process.env.JIRA_TYPE_BUG || 'Error',
  mejora: process.env.JIRA_TYPE_MEJORA || 'Historia',
  consulta: process.env.JIRA_TYPE_CONSULTA || 'Tarea',
};

const ticketSchema = z.object({
  type: z.enum(['bug', 'mejora', 'consulta']),
  summary: z.string().trim().min(5).max(200),
  description: z.string().trim().min(1).max(5000),
  pageUrl: z.string().max(500).optional(),
});

const router = Router();
router.use(authenticate);

// Cada ticket crea un issue real en Jira: 5 por hora por sesión evita que alguien llene el tablero.
const ticketLimiter = rateLimit({
  windowMs: 60 * 60 * 1000,
  max: 5,
  standardHeaders: true,
  legacyHeaders: false,
  keyGenerator: getGeneralRateLimitKey,
  message: { error: 'Demasiados tickets, intentá de nuevo más tarde', code: 'SUPPORT_RATE_LIMIT_EXCEEDED' },
});

router.post('/tickets', ticketLimiter, validateBody(ticketSchema), async (req, res, next) => {
  try {
    const { JIRA_BASE_URL, JIRA_EMAIL, JIRA_API_TOKEN, JIRA_PROJECT_KEY } = process.env;
    if (!JIRA_BASE_URL || !JIRA_EMAIL || !JIRA_API_TOKEN || !JIRA_PROJECT_KEY) {
      throw new AppError({ status: 503, code: 'SUPPORT_NOT_CONFIGURED', message: 'Soporte no configurado' });
    }
    const { type, summary, description, pageUrl } = req.body as z.infer<typeof ticketSchema>;
    const u = req.user!;
    const text = `${description}\n\n----\n*Reportado por:* ${u.fullName} (${u.carnet}) - ${u.email}\n*Rol:* ${u.role}\n*Página:* ${pageUrl ?? '-'}\n*Navegador:* ${req.get('user-agent') ?? '-'}`;
    const base = JIRA_BASE_URL.replace(/\/+$/, '');
    const r = await fetch(`${base}/rest/api/2/issue`, {
      method: 'POST',
      headers: {
        Authorization: `Basic ${Buffer.from(`${JIRA_EMAIL}:${JIRA_API_TOKEN}`).toString('base64')}`,
        'Content-Type': 'application/json',
        Accept: 'application/json',
      },
      body: JSON.stringify({
        fields: {
          project: { key: JIRA_PROJECT_KEY },
          issuetype: { name: TYPES[type] },
          summary: `[Soporte] ${summary}`,
          description: text,
          labels: ['soporte-web', type],
        },
      }),
      signal: AbortSignal.timeout(10_000),
    });
    if (!r.ok) {
      console.error('[support] Jira', r.status, await r.text());
      throw new AppError({ status: 502, code: 'SUPPORT_JIRA_FAILED', message: 'No se pudo crear el ticket' });
    }
    const { key } = (await r.json()) as { key: string };
    res.status(201).json({ key, url: `${base}/browse/${key}` });
  } catch (error) {
    next(error);
  }
});

export default router;
