import { Module } from '@nestjs/common';
import { ConfigModule } from '@nestjs/config';
import { AppController } from './app.controller';
import { PrismaModule } from './prisma/prisma.module';
import { AuthModule } from './auth/auth.module';
import { UsersModule } from './users/users.module';
import { TransactionsModule } from './transactions/transactions.module';
import { GateModule } from './gate/gate.module';
import { WeighbridgeModule } from './weighbridge/weighbridge.module';
import { WarehouseModule } from './warehouse/warehouse.module';
import { QcModule } from './qc/qc.module';
import { DashboardModule } from './dashboard/dashboard.module';
import { ReportsModule } from './reports/reports.module';
import { SettingsModule } from './settings/settings.module';
import { ActivityLogsModule } from './activity-logs/activity-logs.module';
import { SystemIssuesModule } from './system-issues/system-issues.module';
import { AttachmentsModule } from './attachments/attachments.module';
import { ProductCatalogModule } from './product-catalog/product-catalog.module';
import { SystemHealthModule } from './system-health/system-health.module';
import { ThrottlerModule, ThrottlerGuard } from '@nestjs/throttler';
import { APP_GUARD } from '@nestjs/core';

@Module({
  imports: [
    ConfigModule.forRoot({
      isGlobal: true,
    }),
    ThrottlerModule.forRoot([
      {
        ttl: 60000,
        limit: 100, // 100 requests per minute
      },
    ]),
    PrismaModule,
    AuthModule,
    UsersModule,
    TransactionsModule,
    GateModule,
    WeighbridgeModule,
    WarehouseModule,
    QcModule,
    DashboardModule,
    ReportsModule,
    SettingsModule,
    ActivityLogsModule,
    SystemIssuesModule,
    AttachmentsModule,
    ProductCatalogModule,
    SystemHealthModule,
  ],
  controllers: [AppController],
  providers: [
    {
      provide: APP_GUARD,
      useClass: ThrottlerGuard,
    },
  ],
})
export class AppModule {}
