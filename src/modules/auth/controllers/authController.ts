import { Request, Response, NextFunction } from 'express';
import { parseInput } from '../../../validation/parseInput';
import { microsoftAuthSchema } from '../schemas/authSchemas';
import { authenticateWithMicrosoft } from '../services/authService';
import { pool } from '../../../config/database';

export async function microsoftAuthHandler(
  req: Request,
  res: Response,
  next: NextFunction
): Promise<void> {
  try {
    const { idToken } = parseInput(microsoftAuthSchema, req.body, 'body', {
      code: 'AUTH_INVALID_REQUEST',
      message: 'Falta el idToken o es invalido en el cuerpo de la peticion.',
    });
    const authResponse = await authenticateWithMicrosoft(idToken);
    // Solo administradores: registrar la hora de ingreso de un votante ayudaria a cruzarlo con su voto.
    if (authResponse.user.role === 'admin') {
      await pool.query(
        `INSERT INTO audit_logs (actor_id, actor_carnet, action, resource_type, ip_address)
         VALUES ($1, $2, 'auth.login', 'auth', $3)`,
        [authResponse.user.studentId, authResponse.user.carnet, req.ip ?? null]
      );
    }
    res.json(authResponse);
  } catch (error) {
    next(error);
  }
}
