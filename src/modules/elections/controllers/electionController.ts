import { Request, Response, NextFunction } from 'express';
import * as electionService from '../services/electionService';

type IdParam = { id: string };
type IdOptionParam = { id: string; optionId: string };

export async function getElections(_req: Request, res: Response, next: NextFunction) {
  try {
    const elections = await electionService.getAllElections();
    res.json(elections);
  } catch (error) {
    next(error);
  }
}

export async function getElectionById(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const election = await electionService.getElectionById(req.params.id);
    res.json(election);
  } catch (error) {
    next(error);
  }
}

export async function getSuboptionPresets(req: Request, res: Response, next: NextFunction) {
  try {
    const presets = await electionService.getSuboptionPresets(req.user?.studentId);
    res.json(presets);
  } catch (error) {
    next(error);
  }
}

export async function createSuboptionPreset(req: Request, res: Response, next: NextFunction) {
  try {
    const preset = await electionService.createSuboptionPreset(req.body, {
      id: req.user?.studentId,
      carnet: req.user?.carnet,
      ip: req.ip || req.headers['x-forwarded-for'] as string || req.socket.remoteAddress,
    });
    res.status(201).json(preset);
  } catch (error) {
    next(error);
  }
}

export async function createElection(req: Request, res: Response, next: NextFunction) {
  try {
    const election = await electionService.createElection(req.body, {
      id: req.user?.studentId,
      carnet: req.user?.carnet,
      ip: req.ip || req.headers['x-forwarded-for'] as string || req.socket.remoteAddress,
    });
    res.status(201).json(election);
  } catch (error) {
    next(error);
  }
}

export async function updateElection(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const election = await electionService.updateElection(req.params.id, req.body, {
      id: req.user?.studentId,
      carnet: req.user?.carnet,
      ip: req.ip || req.headers['x-forwarded-for'] as string || req.socket.remoteAddress,
    });
    res.json(election);
  } catch (error) {
    next(error);
  }
}

export async function deleteElection(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const result = await electionService.deleteElection(req.params.id, {
      id: req.user?.studentId,
      carnet: req.user?.carnet,
      ip: req.ip || req.headers['x-forwarded-for'] as string || req.socket.remoteAddress,
    });
    res.json(result);
  } catch (error) {
    next(error);
  }
}

export async function changeStatus(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const election = await electionService.changeStatus(req.params.id, req.body.status, {
      id: req.user?.studentId,
      carnet: req.user?.carnet,
      ip: req.ip || req.headers['x-forwarded-for'] as string || req.socket.remoteAddress,
    });
    res.json(election);
  } catch (error) {
    next(error);
  }
}

function auditActor(req: Request<IdParam> | Request<IdOptionParam>) {
  return { id: req.user?.studentId, carnet: req.user?.carnet, ip: req.ip || req.socket?.remoteAddress };
}

// Opciones de votación
export async function addOption(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const option = await electionService.addOption(req.params.id, req.body, auditActor(req));
    res.status(201).json(option);
  } catch (error) {
    next(error);
  }
}

export async function updateOption(req: Request<IdOptionParam>, res: Response, next: NextFunction) {
  try {
    const option = await electionService.updateOption(req.params.id, req.params.optionId, req.body, {
      id: req.user?.studentId,
      carnet: req.user?.carnet,
      ip: req.ip || req.headers['x-forwarded-for'] as string || req.socket.remoteAddress,
    });
    res.json(option);
  } catch (error) {
    next(error);
  }
}

export async function deleteOption(req: Request<IdOptionParam>, res: Response, next: NextFunction) {
  try {
    const result = await electionService.deleteOption(req.params.id, req.params.optionId, auditActor(req));
    res.json(result);
  } catch (error) {
    next(error);
  }
}

// Votantes 
export async function populateVoters(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const result = await electionService.populateVoters(req.params.id, req.body, auditActor(req));
    res.json(result);
  } catch (error) {
    next(error);
  }
}

export async function clearVoters(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const result = await electionService.clearVoters(req.params.id, auditActor(req));
    res.json(result);
  } catch (error) {
    next(error);
  }
}

// Resultados
export async function getResults(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const results = await electionService.getResults(req.params.id);
    res.json(results);
  } catch (error) {
    next(error);
  }
}

// Monitoreo
export async function getMonitoringData(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const data = await electionService.getMonitoringData(req.params.id);
    res.json(data);
  } catch (error) {
    next(error);
  }
}

export async function getVotersBySede(req: Request<IdParam>, res: Response, next: NextFunction) {
  try {
    const data = await electionService.getVotersBySede(req.params.id);
    res.json(data);
  } catch (error) {
    next(error);
  }
}