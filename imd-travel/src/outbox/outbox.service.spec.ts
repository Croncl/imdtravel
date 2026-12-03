import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { FidelityService } from '../clients/fidelity.service.js';
import { DependencyError } from '../utils/http-client.js';
import { OutboxService } from './outbox.service.js';
import { OutboxStore } from './outbox.store.js';

vi.mock('../common/log.js', () => ({ log: vi.fn() }));

const stores: OutboxStore[] = [];
const dirs: string[] = [];

afterEach(() => {
  for (const store of stores.splice(0)) store.onModuleDestroy();
  for (const dir of dirs.splice(0))
    rmSync(dir, { recursive: true, force: true });
});

function setup(path = ':memory:') {
  const store = new OutboxStore(path);
  stores.push(store);
  const fidelity = {
    bonus: vi.fn().mockResolvedValue({ user: 'ana', totalPoints: 350 }),
    points: vi
      .fn()
      .mockResolvedValue({ user: 'ana', totalPoints: 0, entries: [] }),
  };
  const service = new OutboxService(
    store,
    fidelity as unknown as FidelityService,
  );
  return { store, fidelity, service };
}

describe('OutboxService', () => {
  it('persiste antes do POST, entrega e propaga o cid original da compra', async () => {
    const { store, fidelity, service } = setup();
    fidelity.bonus.mockImplementation(() => {
      expect(store.get('tx-1')?.state).toBe('uncertain');
      return Promise.resolve({ user: 'ana', totalPoints: 350 });
    });
    expect(
      await service.enqueueAndTry(
        'tx-1',
        'cid-externo',
        'ana',
        350,
        Date.now() + 1000,
      ),
    ).toBe(true);
    expect(store.get('tx-1')?.state).toBe('delivered');
    expect(fidelity.bonus).toHaveBeenCalledWith(
      'ana',
      350,
      'cid-externo',
      expect.any(Number),
    );
  });

  it('reenvia após conexão recusada e recuperação do Fidelity', async () => {
    const { store, fidelity, service } = setup();
    fidelity.bonus.mockRejectedValueOnce(
      new DependencyError('bonus', 'unavailable', 'recusada', false),
    );
    expect(
      await service.enqueueAndTry(
        'tx-2',
        'cid-2',
        'ana',
        350,
        Date.now() + 1000,
      ),
    ).toBe(false);
    expect(store.get('tx-2')?.state).toBe('pending');
    store.markPending('tx-2', Date.now() - 1, 'retry');
    await service.flush();
    expect(fidelity.bonus).toHaveBeenCalledTimes(2);
    expect(store.get('tx-2')?.state).toBe('delivered');
  });

  it('consulta /points após POST incerto e não duplica o crédito', async () => {
    const { store, fidelity, service } = setup();
    fidelity.bonus.mockRejectedValueOnce(
      new DependencyError('bonus', 'timeout', 'sem resposta', true),
    );
    expect(
      await service.enqueueAndTry(
        'tx-3',
        'cid-3',
        'ana',
        350,
        Date.now() + 1000,
      ),
    ).toBe(false);
    expect(store.get('tx-3')?.state).toBe('uncertain');
    store.markUncertain('tx-3', Date.now() - 1, 'retry');
    fidelity.points.mockRejectedValueOnce(
      new DependencyError('points', 'unavailable', 'crash', false),
    );
    await service.flush();
    expect(store.get('tx-3')?.state).toBe('uncertain');
    expect(store.get('tx-3')?.downSeen).toBe(1);
    expect(fidelity.bonus).toHaveBeenCalledTimes(1);
    store.markUncertain('tx-3', Date.now() - 1, 'retry');
    fidelity.points.mockResolvedValueOnce({
      user: 'ana',
      totalPoints: 350,
      entries: [{ bonus: 350, cid: 'cid-3', ts: new Date().toISOString() }],
    });
    await service.flush();
    expect(store.get('tx-3')?.state).toBe('delivered');
    expect(fidelity.bonus).toHaveBeenCalledTimes(1);
  });

  it('mantém resultado incerto quando /points responde sem a entrada', async () => {
    const { store, fidelity, service } = setup();
    fidelity.bonus.mockRejectedValueOnce(
      new DependencyError('bonus', 'timeout', 'sem resposta', true),
    );
    await service.enqueueAndTry('tx-5', 'cid-5', 'ana', 350, Date.now() + 1000);
    store.markUncertain('tx-5', Date.now() - 1, 'retry');
    await service.flush();
    expect(fidelity.points).toHaveBeenCalledOnce();
    expect(fidelity.bonus).toHaveBeenCalledOnce();
    expect(store.get('tx-5')?.state).toBe('uncertain');
    expect(store.get('tx-5')?.downSeen).toBe(0);
  });

  it('reenvia após observar queda, recuperação e ausência do crédito', async () => {
    const { store, fidelity, service } = setup();
    fidelity.bonus.mockRejectedValueOnce(
      new DependencyError('bonus', 'unavailable', 'socket hang up', true),
    );
    await service.enqueueAndTry('tx-8', 'cid-8', 'ana', 350, Date.now() + 1000);
    store.markUncertain('tx-8', Date.now() - 1, 'retry');
    fidelity.points.mockRejectedValueOnce(
      new DependencyError('points', 'unavailable', 'ECONNREFUSED', false),
    );
    await service.flush();
    expect(store.get('tx-8')?.downSeen).toBe(1);

    store.markUncertain('tx-8', Date.now() - 1, 'retry');
    await service.flush();
    expect(store.get('tx-8')?.state).toBe('pending');
    expect(fidelity.bonus).toHaveBeenCalledOnce();

    await service.flush();
    expect(store.get('tx-8')?.state).toBe('delivered');
    expect(fidelity.bonus).toHaveBeenCalledTimes(2);
  });

  it('reenvia quando a queda ocorreu entre sondagens e o crédito continua ausente', async () => {
    const { store, fidelity, service } = setup();
    fidelity.bonus.mockRejectedValueOnce(
      new DependencyError('bonus', 'timeout', 'sem resposta', true),
    );
    await service.enqueueAndTry('tx-9', 'cid-9', 'ana', 350, Date.now() + 1000);
    const createdAt = store.get('tx-9')?.createdAt;
    expect(createdAt).toBeDefined();

    const now = vi.spyOn(Date, 'now').mockReturnValue(createdAt! + 10_001);
    try {
      store.markUncertain('tx-9', Date.now() - 1, 'retry');
      await service.flush();
      expect(store.get('tx-9')?.state).toBe('pending');
      expect(store.get('tx-9')?.downSeen).toBe(0);
      expect(fidelity.bonus).toHaveBeenCalledOnce();

      await service.flush();
      expect(store.get('tx-9')?.state).toBe('delivered');
      expect(fidelity.bonus).toHaveBeenCalledTimes(2);
    } finally {
      now.mockRestore();
    }
  });

  it('mantém dois créditos distintos com o mesmo CID de entrada', async () => {
    const { store, fidelity, service } = setup();
    await service.enqueueAndTry(
      'tx-6',
      'cid-repetido',
      'ana',
      350,
      Date.now() + 1000,
    );
    await service.enqueueAndTry(
      'tx-7',
      'cid-repetido',
      'ana',
      350,
      Date.now() + 1000,
    );
    expect(store.get('tx-6')?.state).toBe('delivered');
    expect(store.get('tx-7')?.state).toBe('delivered');
    expect(fidelity.bonus.mock.calls.map((args) => args[2])).toEqual([
      'cid-repetido',
      'cid-repetido',
    ]);
  });

  it('concilia por contagem quando o CID se repete', async () => {
    const { store, fidelity, service } = setup();
    // tx-10 entregue; tx-11 incerto com o mesmo cid e valor.
    await service.enqueueAndTry(
      'tx-10',
      'cid-r',
      'ana',
      350,
      Date.now() + 1000,
    );
    fidelity.bonus.mockRejectedValueOnce(
      new DependencyError('bonus', 'timeout', 'sem resposta', true),
    );
    await service.enqueueAndTry(
      'tx-11',
      'cid-r',
      'ana',
      350,
      Date.now() + 1000,
    );
    expect(store.get('tx-11')?.state).toBe('uncertain');

    // /points só tem a entrada de tx-10: tx-11 não chegou.
    const entry = { bonus: 350, cid: 'cid-r', ts: new Date().toISOString() };
    const now = vi
      .spyOn(Date, 'now')
      .mockReturnValue(store.get('tx-11')!.createdAt + 10_001);
    try {
      fidelity.points.mockResolvedValueOnce({
        user: 'ana',
        totalPoints: 350,
        entries: [entry],
      });
      store.markUncertain('tx-11', Date.now() - 1, 'retry');
      await service.flush();
      expect(store.get('tx-11')?.state).toBe('pending');
    } finally {
      now.mockRestore();
    }

    // Com duas entradas, a segunda é de tx-11.
    const fresh = setup();
    await fresh.service.enqueueAndTry(
      'tx-12',
      'cid-s',
      'ana',
      350,
      Date.now() + 1000,
    );
    fresh.fidelity.bonus.mockRejectedValueOnce(
      new DependencyError('bonus', 'timeout', 'sem resposta', true),
    );
    await fresh.service.enqueueAndTry(
      'tx-13',
      'cid-s',
      'ana',
      350,
      Date.now() + 1000,
    );
    fresh.fidelity.points.mockResolvedValueOnce({
      user: 'ana',
      totalPoints: 700,
      entries: [
        { ...entry, cid: 'cid-s' },
        { ...entry, cid: 'cid-s' },
      ],
    });
    fresh.store.markUncertain('tx-13', Date.now() - 1, 'retry');
    await fresh.service.flush();
    expect(fresh.store.get('tx-13')?.state).toBe('delivered');
    expect(fresh.fidelity.bonus).toHaveBeenCalledTimes(2);
  });

  it('retoma uma pendência do mesmo arquivo SQLite após reinício', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'imd-outbox-'));
    dirs.push(dir);
    const path = join(dir, 'outbox.sqlite');
    const first = setup(path);
    first.fidelity.bonus.mockRejectedValueOnce(
      new DependencyError('bonus', 'unavailable', 'recusada', false),
    );
    await first.service.enqueueAndTry(
      'tx-4',
      'cid-4',
      'ana',
      350,
      Date.now() + 1000,
    );
    first.store.onModuleDestroy();
    stores.splice(stores.indexOf(first.store), 1);

    const second = setup(path);
    second.store.markPending('tx-4', Date.now() - 1, 'retry');
    await second.service.flush();
    expect(second.store.get('tx-4')?.state).toBe('delivered');
    expect(second.fidelity.bonus).toHaveBeenCalledOnce();
  });

  it('migra créditos incertos gravados antes da nova política', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'imd-outbox-'));
    dirs.push(dir);
    const path = join(dir, 'outbox.sqlite');
    const oldDb = new DatabaseSync(path);
    oldDb.exec(`CREATE TABLE bonus_outbox (
      transaction_id TEXT PRIMARY KEY, original_cid TEXT NOT NULL,
      bonus_cid TEXT NOT NULL UNIQUE, user TEXT NOT NULL, bonus INTEGER NOT NULL,
      state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
      next_attempt_at INTEGER NOT NULL, created_at INTEGER NOT NULL,
      delivered_at INTEGER, last_error TEXT
    );`);
    oldDb
      .prepare(
        `INSERT INTO bonus_outbox
      (transaction_id, original_cid, bonus_cid, user, bonus, state, attempts,
       next_attempt_at, created_at)
      VALUES (?, ?, ?, ?, ?, 'uncertain', 1, ?, ?)`,
      )
      .run(
        'tx-old',
        'cid-old',
        'bonus:tx-old',
        'ana',
        350,
        Date.now() - 1,
        Date.now(),
      );
    oldDb.close();

    const { store, service } = setup(path);
    expect(store.get('tx-old')?.downSeen).toBe(1);
    await service.flush();
    expect(store.get('tx-old')?.state).toBe('pending');
  });
});
