import { Injectable, OnModuleDestroy, OnModuleInit } from '@nestjs/common';
import { FidelityService } from '../clients/fidelity.service.js';
import { log } from '../common/log.js';
import { DependencyError } from '../utils/http-client.js';
import { BonusCredit, OutboxStore } from './outbox.store.js';

const POLL_MS = Number(process.env.OUTBOX_POLL_MS ?? 5000);
const RETRY_MS = Number(process.env.OUTBOX_RETRY_MS ?? 5000);
const UNCERTAIN_GRACE_MS = RETRY_MS * 2;
const BATCH_SIZE = Number(process.env.OUTBOX_BATCH_SIZE ?? 25);

@Injectable()
export class OutboxService implements OnModuleInit, OnModuleDestroy {
  private timer?: ReturnType<typeof setInterval>;
  private readonly inFlight = new Set<string>();
  private flushing = false;

  constructor(
    private readonly store: OutboxStore,
    private readonly fidelity: FidelityService,
  ) {}

  onModuleInit(): void {
    this.timer = setInterval(() => {
      void this.flush().catch((err: unknown) =>
        log('outbox.worker.error', '-', 0, { detail: String(err) }),
      );
    }, POLL_MS);
    this.timer.unref();
    void this.flush().catch((err: unknown) =>
      log('outbox.worker.error', '-', 0, { detail: String(err) }),
    );
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  // A obrigação é durável antes do primeiro POST. true significa crédito confirmado.
  async enqueueAndTry(
    transactionId: string,
    originalCid: string,
    user: string,
    bonus: number,
    deadline: number,
  ): Promise<boolean> {
    const credit = this.store.enqueue(transactionId, originalCid, user, bonus);
    return this.process(credit, deadline);
  }

  async flush(): Promise<void> {
    if (this.flushing) return;
    this.flushing = true;
    try {
      for (const credit of this.store.due(Date.now(), BATCH_SIZE)) {
        await this.process(credit);
      }
    } finally {
      this.flushing = false;
    }
  }

  private async process(
    credit: BonusCredit,
    deadline?: number,
  ): Promise<boolean> {
    if (this.inFlight.has(credit.transactionId)) return false;
    this.inFlight.add(credit.transactionId);
    try {
      const current = this.store.get(credit.transactionId);
      if (!current)
        throw new Error(`crédito não encontrado: ${credit.transactionId}`);
      if (current.state === 'delivered') return true;

      if (current.state === 'uncertain') {
        try {
          const points = await this.fidelity.points(
            current.user,
            current.originalCid,
          );
          // O crédito leva o cid original da compra, que o cliente pode repetir.
          // Entradas com esse cid e valor, além das já atribuídas a outros
          // créditos confirmados, pertencem a este.
          const seen = points.entries.filter(
            (item) =>
              item.cid === current.originalCid && item.bonus === current.bonus,
          ).length;
          const known = this.store.countDelivered(
            current.user,
            current.originalCid,
            current.bonus,
            current.transactionId,
          );
          if (seen > known) {
            this.store.markDelivered(current.transactionId);
            log('bonus.reconciled', current.originalCid, 0, {
              transactionId: current.transactionId,
            });
            return true;
          }
          // A janela de crash pode terminar entre duas sondagens. Após uma
          // espera adicional, um GET bem-sucedido sem entrada libera o reenvio.
          if (
            current.downSeen ||
            Date.now() - current.createdAt >= UNCERTAIN_GRACE_MS
          ) {
            this.store.markPending(
              current.transactionId,
              Date.now(),
              'crédito ausente após recuperação do Fidelity',
            );
            log('bonus.retry_after_recovery', current.originalCid, 0, {
              transactionId: current.transactionId,
            });
            return false;
          }
          const detail = 'crédito ainda não encontrado';
          this.store.markUncertain(
            current.transactionId,
            Date.now() + RETRY_MS,
            detail,
          );
          log('bonus.uncertain', current.originalCid, 0, {
            transactionId: current.transactionId,
            detail,
          });
        } catch (err) {
          const nextAttemptAt = Date.now() + RETRY_MS;
          if (
            err instanceof DependencyError &&
            err.reason === 'unavailable' &&
            !err.sent
          ) {
            this.store.markDownSeen(
              current.transactionId,
              nextAttemptAt,
              String(err),
            );
          } else {
            this.store.markUncertain(
              current.transactionId,
              nextAttemptAt,
              String(err),
            );
          }
        }
        return false;
      }

      // Persistir o estado incerto antes de enviar evita duplicação se o processo
      // morrer entre o POST e a atualização do SQLite.
      this.store.markSending(current.transactionId);
      try {
        await this.fidelity.bonus(
          current.user,
          current.bonus,
          current.originalCid,
          deadline,
        );
        this.store.markDelivered(current.transactionId);
        log('bonus.delivered', current.originalCid, 0, {
          transactionId: current.transactionId,
        });
        return true;
      } catch (err) {
        const definitelyNotSent = err instanceof DependencyError && !err.sent;
        const nextAttemptAt = Date.now() + RETRY_MS;
        if (definitelyNotSent) {
          this.store.markPending(
            current.transactionId,
            nextAttemptAt,
            String(err),
          );
        } else {
          this.store.markUncertain(
            current.transactionId,
            nextAttemptAt,
            String(err),
          );
        }
        log('bonus.deferred', current.originalCid, 0, {
          transactionId: current.transactionId,
          state: definitelyNotSent ? 'pending' : 'uncertain',
          detail: String(err),
        });
        return false;
      }
    } finally {
      this.inFlight.delete(credit.transactionId);
    }
  }
}
