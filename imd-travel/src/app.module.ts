import { MiddlewareConsumer, Module, NestModule } from '@nestjs/common';
import { CorrelationMiddleware } from './common/correlation.middleware.js';
import { HealthController } from './health/health.controller.js';
import { HealthService } from './health/health.service.js';
import { TicketsController } from './tickets/tickets.controller.js';
import { TicketsService } from './tickets/tickets.service.js';
import { QuoteCacheService } from './tickets/quote-cache.service.js';
import { SalesController } from './sales/sales.controller.js';
import { SalesService } from './sales/sales.service.js';
import { AirlinesHubService } from './clients/airlineshub.service.js';
import { ExchangeService } from './clients/exchange.service.js';
import { FidelityService } from './clients/fidelity.service.js';
import { OutboxService } from './outbox/outbox.service.js';
import { OutboxStore } from './outbox/outbox.store.js';

@Module({
  controllers: [HealthController, TicketsController, SalesController],
  providers: [
    HealthService,
    TicketsService,
    QuoteCacheService,
    SalesService,
    AirlinesHubService,
    ExchangeService,
    FidelityService,
    OutboxStore,
    OutboxService,
  ],
})
export class AppModule implements NestModule {
  configure(consumer: MiddlewareConsumer) {
    consumer.apply(CorrelationMiddleware).forRoutes('*');
  }
}
