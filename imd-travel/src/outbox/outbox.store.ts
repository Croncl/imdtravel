import { Inject, Injectable, OnModuleDestroy, Optional } from '@nestjs/common';
import { mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { SALES_DIR } from '../sales/sales.service.js';

export type OutboxState = 'pending' | 'uncertain' | 'delivered';

export interface BonusCredit {
  transactionId: string;
  originalCid: string;
  bonusCid: string;
  user: string;
  bonus: number;
  state: OutboxState;
  downSeen: number;
  attempts: number;
  nextAttemptAt: number;
  createdAt: number;
}

@Injectable()
export class OutboxStore implements OnModuleDestroy {
  private readonly db: DatabaseSync;

  constructor(@Optional() @Inject('OUTBOX_DB_PATH') path?: string) {
    path ??= process.env.OUTBOX_DB_PATH ?? join(SALES_DIR, 'outbox.sqlite');
    if (path !== ':memory:') mkdirSync(dirname(path), { recursive: true });
    this.db = new DatabaseSync(path);
    this.db.exec(`
      PRAGMA journal_mode = WAL;
      CREATE TABLE IF NOT EXISTS bonus_outbox (
        transaction_id TEXT PRIMARY KEY,
        original_cid TEXT NOT NULL,
        bonus_cid TEXT NOT NULL UNIQUE,
        user TEXT NOT NULL,
        bonus INTEGER NOT NULL CHECK (bonus >= 0),
        state TEXT NOT NULL CHECK (state IN ('pending', 'uncertain', 'delivered')),
        down_seen INTEGER NOT NULL DEFAULT 0,
        attempts INTEGER NOT NULL DEFAULT 0,
        next_attempt_at INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        delivered_at INTEGER,
        last_error TEXT
      );
      CREATE INDEX IF NOT EXISTS bonus_outbox_due
        ON bonus_outbox(state, next_attempt_at);
    `);
    // Bancos criados antes da conciliação após crash continuam utilizáveis.
    const columns = this.db
      .prepare('PRAGMA table_info(bonus_outbox)')
      .all() as {
      name: string;
    }[];
    if (!columns.some((column) => column.name === 'down_seen')) {
      this.db.exec(
        'ALTER TABLE bonus_outbox ADD COLUMN down_seen INTEGER NOT NULL DEFAULT 0',
      );
      // A versão anterior deixava esses créditos incertos para sempre. Na
      // migração, assumimos o risco de tentar novamente após um GET sem entrada.
      this.db.exec(
        "UPDATE bonus_outbox SET down_seen = 1 WHERE state = 'uncertain'",
      );
    }
  }

  enqueue(
    transactionId: string,
    originalCid: string,
    user: string,
    bonus: number,
  ): BonusCredit {
    const now = Date.now();
    // Chave interna e única do crédito. Não vai na rede: o POST /bonus leva o
    // X-Correlation-Id original da compra (correlação da Parte 1).
    const bonusCid = `bonus:${transactionId}`;
    this.db
      .prepare(
        `INSERT INTO bonus_outbox
        (transaction_id, original_cid, bonus_cid, user, bonus, state, next_attempt_at, created_at)
        VALUES (?, ?, ?, ?, ?, 'pending', ?, ?)
        ON CONFLICT(transaction_id) DO NOTHING`,
      )
      .run(transactionId, originalCid, bonusCid, user, bonus, now, now);
    const credit = this.get(transactionId);
    if (
      !credit ||
      credit.user !== user ||
      credit.bonus !== bonus ||
      credit.originalCid !== originalCid
    ) {
      throw new Error(`crédito conflitante para a transação ${transactionId}`);
    }
    return credit;
  }

  get(transactionId: string): BonusCredit | undefined {
    const row = this.db
      .prepare(
        `SELECT transaction_id AS transactionId, original_cid AS originalCid,
        bonus_cid AS bonusCid, user, bonus, state, down_seen AS downSeen, attempts,
        next_attempt_at AS nextAttemptAt, created_at AS createdAt
        FROM bonus_outbox WHERE transaction_id = ?`,
      )
      .get(transactionId);
    return row as unknown as BonusCredit | undefined;
  }

  due(now: number, limit: number): BonusCredit[] {
    return this.db
      .prepare(
        `SELECT transaction_id AS transactionId, original_cid AS originalCid,
        bonus_cid AS bonusCid, user, bonus, state, down_seen AS downSeen, attempts,
        next_attempt_at AS nextAttemptAt, created_at AS createdAt
        FROM bonus_outbox
        WHERE state != 'delivered' AND next_attempt_at <= ?
        ORDER BY next_attempt_at, created_at LIMIT ?`,
      )
      .all(now, limit) as unknown as BonusCredit[];
  }

  // Créditos já confirmados com o mesmo (usuário, cid, valor), exceto o informado.
  // O cid pode ser fornecido pelo cliente e repetir entre compras: a conciliação
  // compara quantas entradas o Fidelity tem com quantas já foram atribuídas.
  countDelivered(
    user: string,
    originalCid: string,
    bonus: number,
    exceptTransactionId: string,
  ): number {
    const row = this.db
      .prepare(
        `SELECT COUNT(*) AS n FROM bonus_outbox
        WHERE state = 'delivered' AND user = ? AND original_cid = ? AND bonus = ?
          AND transaction_id != ?`,
      )
      .get(user, originalCid, bonus, exceptTransactionId) as { n: number };
    return Number(row.n);
  }

  markSending(transactionId: string): void {
    this.db
      .prepare(
        `UPDATE bonus_outbox SET state = 'uncertain', down_seen = 0, attempts = attempts + 1
        WHERE transaction_id = ? AND state = 'pending'`,
      )
      .run(transactionId);
  }

  markPending(
    transactionId: string,
    nextAttemptAt: number,
    error: string,
  ): void {
    this.db
      .prepare(
        `UPDATE bonus_outbox SET state = 'pending', down_seen = 0, next_attempt_at = ?, last_error = ?
        WHERE transaction_id = ? AND state != 'delivered'`,
      )
      .run(nextAttemptAt, error, transactionId);
  }

  markUncertain(
    transactionId: string,
    nextAttemptAt: number,
    error: string,
  ): void {
    this.db
      .prepare(
        `UPDATE bonus_outbox SET state = 'uncertain', next_attempt_at = ?, last_error = ?
        WHERE transaction_id = ? AND state != 'delivered'`,
      )
      .run(nextAttemptAt, error, transactionId);
  }

  markDownSeen(
    transactionId: string,
    nextAttemptAt: number,
    error: string,
  ): void {
    this.db
      .prepare(
        `UPDATE bonus_outbox SET down_seen = 1, next_attempt_at = ?, last_error = ?
        WHERE transaction_id = ? AND state = 'uncertain'`,
      )
      .run(nextAttemptAt, error, transactionId);
  }

  markDelivered(transactionId: string): void {
    this.db
      .prepare(
        `UPDATE bonus_outbox SET state = 'delivered', delivered_at = ?, last_error = NULL
        WHERE transaction_id = ?`,
      )
      .run(Date.now(), transactionId);
  }

  onModuleDestroy(): void {
    this.db.close();
  }
}
