import {
  Inject,
  MiddlewareConsumer,
  Module,
  NestModule,
  RequestMethod,
} from '@nestjs/common';
import type { NextFunction, Request, Response } from 'express';
import { PrismaModule } from '../prisma/prisma.module';
import { SystemHealthController } from './system-health.controller';
import { SystemHealthService } from './system-health.service';
import { DefaultSystemHealthSourceProvider } from './system-health-source.provider';
import { AppTelemetryCollector } from './collectors/app-telemetry.collector';
import { CompositeSystemHealthSourceProvider } from './collectors/composite-source.provider';
import { InMemorySystemHealthHistoryStore } from './system-health-history.store';
import { FileSystemHealthHistoryStore } from './system-health-file-history.store';
import {
  SYSTEM_HEALTH_CLOCK,
  SYSTEM_HEALTH_HISTORY_STORE,
  SYSTEM_HEALTH_SOURCE_PROVIDER,
  type SystemHealthHistoryStore,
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

export function isSystemHealthCollectorFlagActive(): boolean {
  return (
    process.env.SYSTEM_HEALTH_ENABLED === 'true' &&
    process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED === 'true'
  );
}

@Module({
  imports: [PrismaModule],
  controllers: [SystemHealthController],
  providers: [
    SystemHealthService,
    DefaultSystemHealthSourceProvider,
    {
      provide: AppTelemetryCollector,
      useFactory: () => new AppTelemetryCollector(),
    },
    InMemorySystemHealthHistoryStore,
    {
      provide: SYSTEM_HEALTH_HISTORY_STORE,
      useFactory: (inMemory: InMemorySystemHealthHistoryStore) => {
        const historyDir = process.env.SYSTEM_HEALTH_HISTORY_DIR?.trim();
        if (historyDir) {
          return new FileSystemHealthHistoryStore(historyDir);
        }
        return inMemory;
      },
      inject: [InMemorySystemHealthHistoryStore],
    },
    {
      provide: CompositeSystemHealthSourceProvider,
      useFactory: (
        telemetry: AppTelemetryCollector,
        historyStore: SystemHealthHistoryStore,
      ) =>
        new CompositeSystemHealthSourceProvider({
          enabled: isSystemHealthCollectorFlagActive(),
          telemetry,
          historyStore,
        }),
      inject: [AppTelemetryCollector, SYSTEM_HEALTH_HISTORY_STORE],
    },
    {
      provide: SYSTEM_HEALTH_SOURCE_PROVIDER,
      useFactory: (
        defaultProvider: DefaultSystemHealthSourceProvider,
        compositeProvider: CompositeSystemHealthSourceProvider,
      ) =>
        isSystemHealthCollectorFlagActive()
          ? compositeProvider
          : defaultProvider,
      inject: [
        DefaultSystemHealthSourceProvider,
        CompositeSystemHealthSourceProvider,
      ],
    },
    {
      provide: SYSTEM_HEALTH_CLOCK,
      useValue: () => Date.now(),
    },
  ],
  exports: [SystemHealthService, AppTelemetryCollector],
})
export class SystemHealthModule implements NestModule {
  constructor(
    @Inject(AppTelemetryCollector)
    private readonly telemetryCollector: AppTelemetryCollector,
  ) {}

  configure(consumer: MiddlewareConsumer): void {
    // Apply no-store headers to ALL verbs (including 404 on POST/PUT/PATCH/DELETE)
    consumer
      .apply(setNoStoreHeaders)
      .forRoutes(
        { path: 'admin/system-health', method: RequestMethod.ALL },
        { path: 'admin/system-health/{*splat}', method: RequestMethod.ALL },
      );

    // Wire lightweight PII-free telemetry middleware ONLY when BOTH monitoring & collector flags are active.
    if (isSystemHealthCollectorFlagActive()) {
      consumer
        .apply(this.telemetryCollector.createMiddleware())
        .forRoutes({ path: '{*splat}', method: RequestMethod.ALL });
    }
  }
}
