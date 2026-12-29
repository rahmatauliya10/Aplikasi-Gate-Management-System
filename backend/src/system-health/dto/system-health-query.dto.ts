import { Type } from 'class-transformer';
import { IsIn, IsInt, IsOptional, Max, Min } from 'class-validator';

export const ALLOWED_TREND_RANGES = ['1h', '6h', '24h', '7d'] as const;
export type TrendRange = (typeof ALLOWED_TREND_RANGES)[number];

export const ALLOWED_EVENT_STATUS_FILTERS = [
  'OPEN',
  'RESOLVED',
  'ALL',
] as const;
export type EventStatusFilter = (typeof ALLOWED_EVENT_STATUS_FILTERS)[number];

export const ALLOWED_EVENT_PRIORITY_FILTERS = ['P1', 'P2', 'INFO'] as const;
export type EventPriorityFilter =
  (typeof ALLOWED_EVENT_PRIORITY_FILTERS)[number];

/**
 * Empty DTO used on GET /summary so the global ValidationPipe
 * (`whitelist: true, forbidNonWhitelisted: true`) rejects any unknown query parameter with HTTP 400.
 */
export class SystemHealthSummaryQueryDto {}

export class SystemHealthTrendsQueryDto {
  @IsOptional()
  @IsIn(ALLOWED_TREND_RANGES)
  range?: TrendRange = '24h';
}

export class SystemHealthEventsQueryDto {
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  @Min(1)
  page?: number = 1;

  @IsOptional()
  @Type(() => Number)
  @IsInt()
  @Min(1)
  @Max(100)
  limit?: number = 20;

  @IsOptional()
  @IsIn(ALLOWED_EVENT_STATUS_FILTERS)
  status?: EventStatusFilter = 'ALL';

  @IsOptional()
  @IsIn(ALLOWED_EVENT_PRIORITY_FILTERS)
  priority?: EventPriorityFilter;
}
