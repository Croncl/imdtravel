import { Injectable } from '@nestjs/common';
import { call, DependencyError } from '../utils/http-client.js';
import { withBreaker } from '../utils/circuit-breaker.js';

const URL = process.env.FIDELITY_URL ?? 'http://localhost:8083';
const BONUS_TIMEOUT_MS = Number(process.env.BONUS_TIMEOUT_MS ?? 1000);
const POINTS_TIMEOUT_MS = Number(process.env.POINTS_TIMEOUT_MS ?? 1000);

export interface Points {
  user: string;
  totalPoints: number;
  entries: { bonus: number; cid: string; ts: string }[];
}

const bonusCall = withBreaker(
  'bonus',
  (user: string, bonus: number, cid: string, deadline?: number) =>
    call<Points>('bonus', `${URL}/bonus`, cid, {
      method: 'POST',
      body: { user, bonus },
      timeoutMs: BONUS_TIMEOUT_MS,
      deadline,
    }),
);

const pointsCall = withBreaker('points', async (user: string, cid: string) => {
  const query = new URLSearchParams({ user });
  const data = await call<Points>('points', `${URL}/points?${query}`, cid, {
    timeoutMs: POINTS_TIMEOUT_MS,
  });
  if (!data || data.user !== user || !Array.isArray(data.entries)) {
    throw new DependencyError(
      'points',
      'invalid-response',
      'points: resposta inválida',
    );
  }
  return data;
});

@Injectable()
export class FidelityService {
  bonus(user: string, bonus: number, cid: string, deadline?: number) {
    return bonusCall(user, bonus, cid, deadline);
  }

  points(user: string, cid: string) {
    return pointsCall(user, cid);
  }
}
