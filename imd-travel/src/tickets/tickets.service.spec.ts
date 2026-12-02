import { HttpException } from '@nestjs/common';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { TicketsService } from './tickets.service.js';
import { DependencyError } from '../utils/http-client.js';
import type { AirlinesHubService } from '../clients/airlineshub.service.js';
import type { ExchangeService } from '../clients/exchange.service.js';
import type { OutboxService } from '../outbox/outbox.service.js';
import type { SalesService } from '../sales/sales.service.js';
import { QuoteCacheService } from './quote-cache.service.js';

// O log escreve no stdout; nos testes, silencia.
vi.mock('../common/log.js', () => ({ log: vi.fn() }));

const FLIGHT = {
  flight: 'IMD100',
  day: '2026-12-01',
  priceUSD: 350.5,
  seatsAvailable: 20,
};
const RATE = { rate: 5.5, asOf: '2026-11-28T00:00:00Z' };
const SOLD = { transactionId: 'tx-1', seatsRemaining: 19 };

function setup() {
  const airlinesHub = {
    getFlight: vi.fn().mockResolvedValue(FLIGHT),
    sell: vi.fn().mockResolvedValue(SOLD),
  };
  const exchange = { convert: vi.fn().mockResolvedValue(RATE) };
  const outbox = { enqueueAndTry: vi.fn().mockResolvedValue(true) };
  const sales = { save: vi.fn() };
  const quoteCache = new QuoteCacheService();
  const service = new TicketsService(
    airlinesHub as unknown as AirlinesHubService,
    exchange as unknown as ExchangeService,
    quoteCache,
    outbox as unknown as OutboxService,
    sales as unknown as SalesService,
  );
  return { service, airlinesHub, exchange, outbox, sales };
}

const buy = (s: TicketsService) =>
  s.buy('IMD100', '2026-12-01', 'ana', 'cid-1');

describe('TicketsService', () => {
  let t: ReturnType<typeof setup>;
  beforeEach(() => {
    t = setup();
  });

  it('caminho feliz: confirmado, sem degradação, grava em /sales', async () => {
    const r = await buy(t.service);
    expect(r.confirmed).toBe(true);
    expect(r.body).toMatchObject({
      transactionId: 'tx-1',
      valueBRL: 1927.75,
      bonus: 350,
      degraded: false,
      degradations: [],
    });
    expect(t.sales.save).toHaveBeenCalledOnce();
    expect(t.outbox.enqueueAndTry).toHaveBeenCalledWith(
      'tx-1',
      'cid-1',
      'ana',
      350,
      expect.any(Number),
    );
  });

  describe('P6 — preço e taxa com idade controlada', () => {
    it('usa preço válido do mesmo voo e dia quando /flight excede o prazo', async () => {
      await buy(t.service);
      t.airlinesHub.getFlight.mockRejectedValue(
        new DependencyError('flight', 'timeout', 'flight lento'),
      );
      const result = await buy(t.service);
      expect(result.body).toMatchObject({
        valueUSD: 350.5,
        degraded: true,
        degradations: ['price-from-cache'],
      });
      expect(t.airlinesHub.sell).toHaveBeenCalledTimes(2);
    });

    it('usa a última taxa válida quando /convert devolve resposta inválida', async () => {
      await buy(t.service);
      t.exchange.convert.mockRejectedValue(
        new DependencyError('convert', 'invalid-response', 'rate=0'),
      );
      const result = await buy(t.service);
      expect(result.body).toMatchObject({
        rate: 5.5,
        rateAsOf: RATE.asOf,
        valueBRL: 1927.75,
        degraded: true,
        degradations: ['rate-from-cache'],
      });
      expect(t.airlinesHub.sell).toHaveBeenCalledTimes(2);
    });

    it('rejeita taxa vencida antes de /sell', async () => {
      await buy(t.service);
      const base = Date.now();
      const now = vi.spyOn(Date, 'now').mockReturnValue(base + 60_001);
      try {
        t.exchange.convert.mockRejectedValue(
          new DependencyError('convert', 'invalid-response', 'rate=0'),
        );
        await expect(buy(t.service)).rejects.toMatchObject({
          dependency: 'convert',
          reason: 'invalid-response',
        });
        expect(t.airlinesHub.sell).toHaveBeenCalledOnce();
      } finally {
        now.mockRestore();
      }
    });

    it('rejeita preço vencido antes de /sell', async () => {
      await buy(t.service);
      const base = Date.now();
      const now = vi.spyOn(Date, 'now').mockReturnValue(base + 3_600_001);
      try {
        t.airlinesHub.getFlight.mockRejectedValue(
          new DependencyError('flight', 'timeout', 'flight lento'),
        );
        await expect(buy(t.service)).rejects.toMatchObject({
          dependency: 'flight',
          reason: 'timeout',
        });
        expect(t.airlinesHub.sell).toHaveBeenCalledOnce();
      } finally {
        now.mockRestore();
      }
    });

    it('não usa preço em cache de outro voo', async () => {
      await buy(t.service);
      t.airlinesHub.getFlight.mockRejectedValue(
        new DependencyError('flight', 'timeout', 'flight lento'),
      );
      await expect(
        t.service.buy('IMD200', FLIGHT.day, 'ana', 'cid-2'),
      ).rejects.toMatchObject({
        dependency: 'flight',
      });
      expect(t.airlinesHub.sell).toHaveBeenCalledOnce();
    });

    it('não troca um 404 real de /flight pelo preço em cache', async () => {
      await buy(t.service);
      t.airlinesHub.getFlight.mockRejectedValue(
        new HttpException({ error: 'not-found' }, 404),
      );
      await expect(buy(t.service)).rejects.toMatchObject({ status: 404 });
      expect(t.airlinesHub.sell).toHaveBeenCalledOnce();
    });

    it('substitui a taxa em cache quando o Exchange volta a responder corretamente', async () => {
      await buy(t.service);
      t.exchange.convert.mockResolvedValue({
        rate: 5.7,
        asOf: '2026-12-01T00:00:00Z',
      });
      await buy(t.service);
      t.exchange.convert.mockRejectedValue(
        new DependencyError('convert', 'invalid-response', 'rate=0'),
      );
      const result = await buy(t.service);
      expect(result.body).toMatchObject({
        rate: 5.7,
        rateAsOf: '2026-12-01T00:00:00Z',
        degradations: ['rate-from-cache'],
      });
    });
  });

  describe('P2 — nenhum valor inválido', () => {
    it('taxa rejeitada pelo client: não vende, não grava', async () => {
      t.exchange.convert.mockRejectedValue(
        new DependencyError('convert', 'invalid-response', 'taxa inválida'),
      );
      await expect(buy(t.service)).rejects.toBeInstanceOf(DependencyError);
      expect(t.airlinesHub.sell).not.toHaveBeenCalled();
      expect(t.sales.save).not.toHaveBeenCalled();
    });

    it.each([0, -5.5, 5.5e6, 'abc', NaN])(
      'barreira do orquestrador barra rate=%s mesmo se o client deixar passar',
      async (rate) => {
        t.exchange.convert.mockResolvedValue({ rate, asOf: RATE.asOf });
        await expect(buy(t.service)).rejects.toMatchObject({
          reason: 'invalid-response',
        });
        expect(t.airlinesHub.sell).not.toHaveBeenCalled();
        expect(t.sales.save).not.toHaveBeenCalled();
      },
    );
  });

  describe('P3 + P4 — /sell', () => {
    it('sem resposta (sent=true): 200 incerto, sell 1 vez, bônus e /sales marcados', async () => {
      t.airlinesHub.sell.mockRejectedValue(
        new DependencyError('sell', 'timeout', 'sell excedeu 2000ms', true),
      );
      const r = await buy(t.service);
      expect(r.confirmed).toBe(false);
      expect(r.body).toMatchObject({
        transactionId: null,
        bonus: 350,
        degraded: true,
        degradations: ['sell-unconfirmed'],
      });
      expect(t.airlinesHub.sell).toHaveBeenCalledOnce();
      expect(t.outbox.enqueueAndTry).toHaveBeenCalledWith(
        expect.stringMatching(/^unconfirmed:[0-9a-f-]{36}$/),
        'cid-1',
        'ana',
        350,
        expect.any(Number),
      );
      expect(t.sales.save).toHaveBeenCalledWith(
        expect.objectContaining({
          transactionId: null,
          confirmed: false,
          correlationId: 'cid-1',
        }),
      );
    });

    it('duas vendas incertas com o mesmo CID geram obrigações distintas', async () => {
      t.airlinesHub.sell.mockRejectedValue(
        new DependencyError('sell', 'timeout', 'sem resposta', true),
      );
      await buy(t.service);
      await buy(t.service);
      expect(t.airlinesHub.sell).toHaveBeenCalledTimes(2);
      expect(t.outbox.enqueueAndTry).toHaveBeenCalledTimes(2);
      const firstId = t.outbox.enqueueAndTry.mock.calls[0][0] as string;
      const secondId = t.outbox.enqueueAndTry.mock.calls[1][0] as string;
      expect(firstId).not.toBe(secondId);
    });

    it('socket hang up (sent=true) também é incerto', async () => {
      t.airlinesHub.sell.mockRejectedValue(
        new DependencyError(
          'sell',
          'unavailable',
          'sell: socket hang up',
          true,
        ),
      );
      const r = await buy(t.service);
      expect(r.confirmed).toBe(false);
      expect(t.airlinesHub.sell).toHaveBeenCalledOnce();
    });

    it.each([
      [
        'circuito aberto',
        new DependencyError('sell', 'circuit-open', 'aberto', false),
      ],
      [
        'conexão recusada',
        new DependencyError('sell', 'unavailable', 'ECONNREFUSED', false),
      ],
      [
        'prazo esgotado',
        new DependencyError('sell', 'timeout', 'prazo', false),
      ],
      ['409 esgotado', new HttpException({ error: 'sold-out' }, 409)],
    ])('%s: não vendeu com certeza, relança, sell 1 vez', async (_, err) => {
      t.airlinesHub.sell.mockRejectedValue(err);
      await expect(buy(t.service)).rejects.toBe(err);
      expect(t.airlinesHub.sell).toHaveBeenCalledOnce();
      expect(t.outbox.enqueueAndTry).not.toHaveBeenCalled();
      expect(t.sales.save).not.toHaveBeenCalled();
    });
  });

  describe('P4 — bônus depois da venda confirmada', () => {
    it('Fidelity fora do ar: 201 com bonus-deferred, venda gravada', async () => {
      t.outbox.enqueueAndTry.mockResolvedValue(false);
      const r = await buy(t.service);
      expect(r.confirmed).toBe(true);
      expect(r.body).toMatchObject({
        transactionId: 'tx-1',
        degraded: true,
        degradations: ['bonus-deferred'],
      });
      expect(t.sales.save).toHaveBeenCalledOnce();
      expect(t.outbox.enqueueAndTry).toHaveBeenCalledOnce();
    });
  });
});
