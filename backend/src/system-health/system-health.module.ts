import { MiddlewareConsumer, Module, NestModule } from '@nestjs/common';
import type { NextFunction, Request, Response } from 'express';
import { PrismaModule } from '../prisma/prisma.module';
import { SystemHealthController } from './system-health.controller';
import { SystemHealthService } from './system-health.service';
import { DefaultSystemHealthSourceProvider } from './system-health-source.provider';
import { InMemorySystemHealthHistoryStore } from './system-health-history.store';
import {
  SYSTEM_HEALTH_CLOCK,
  SYSTEM_HEALTH_HISTORY_STORE,
  SYSTEM_HEALTH_SOURCE_PROVIDER,
} from './system-health.types';

function setNoStoreHeaders(
  _req: Request,
  res: Response,
  next: NextFunction,
): void {
  res.setHeader('Cache-Control', 'no-store, private');
  res.setHeader('Pragma', 'no-cache');
  next();
}

@Module({
  imports: [PrismaModule],
  controllers: [SystemHealthController],
  providers: [
    SystemHealthService,
    DefaultSystemHealthSourceProvider,
    InMemorySystemHealthHistoryStore,
    {
      provide: SYSTEM_HEALTH_SOURCE_PROVIDER,
      useExisting: DefaultSystemHealthSourceProvider,
    },
    {
      provide: SYSTEM_HEALTH_HISTORY_STORE,
      useExisting: InMemorySystemHealthHistoryStore,
    },
    {
      provide: SYSTEM_HEALTH_CLOCK,
      useValue: () => Date.now(),
    },
  ],
  exports: [SystemHealthService],
})
export class SystemHealthModule implements NestModule {
  configure(consumer: MiddlewareConsumer): void {
    consumer.apply(setNoStoreHeaders).forRoutes(SystemHealthController);
  }
}
