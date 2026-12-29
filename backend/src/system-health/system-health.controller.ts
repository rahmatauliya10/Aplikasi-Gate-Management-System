import { Controller, Get, Query, UseGuards } from '@nestjs/common';
import {
  ApiBearerAuth,
  ApiOperation,
  ApiResponse,
  ApiTags,
} from '@nestjs/swagger';
import { Throttle } from '@nestjs/throttler';
import { JwtAuthGuard } from '../common/guards/jwt-auth.guard';
import { RolesGuard } from '../common/guards/roles.guard';
import { Roles } from '../common/decorators/roles.decorator';
import { SystemHealthService } from './system-health.service';
import {
  SystemHealthEventsQueryDto,
  SystemHealthSummaryQueryDto,
  SystemHealthTrendsQueryDto,
} from './dto/system-health-query.dto';

/**
 * Strict read-only ADMIN monitoring endpoints.
 * - Only GET methods exist (no restart, exec, backup, restore, migrate, ack, or config actions).
 * - Server-side JWT + ADMIN enforcement via JwtAuthGuard & RolesGuard.
 * - Cache-Control: no-store, private applied via module middleware to every status code.
 */
@ApiTags('SystemHealth')
@ApiBearerAuth()
@Controller('admin/system-health')
@UseGuards(JwtAuthGuard, RolesGuard)
@Roles('ADMIN')
@Throttle({ default: { limit: 30, ttl: 60000 } })
export class SystemHealthController {
  constructor(private readonly systemHealthService: SystemHealthService) {}

  @Get('summary')
  @ApiOperation({
    summary: 'Get read-only system health summary (Admin only)',
  })
  @ApiResponse({ status: 200, description: 'System health summary retrieved' })
  @ApiResponse({ status: 400, description: 'Unexpected query parameter' })
  @ApiResponse({ status: 401, description: 'Unauthorized' })
  @ApiResponse({ status: 403, description: 'Forbidden - requires ADMIN role' })
  @ApiResponse({ status: 404, description: 'Feature flag disabled' })
  @ApiResponse({ status: 429, description: 'Too many requests' })
  getSummary(@Query() _query: SystemHealthSummaryQueryDto) {
    return this.systemHealthService.getSummary();
  }

  @Get('trends')
  @ApiOperation({
    summary: 'Get read-only system health trends (Admin only)',
  })
  @ApiResponse({ status: 200, description: 'System health trends retrieved' })
  @ApiResponse({ status: 400, description: 'Invalid query parameter' })
  @ApiResponse({ status: 401, description: 'Unauthorized' })
  @ApiResponse({ status: 403, description: 'Forbidden - requires ADMIN role' })
  @ApiResponse({ status: 404, description: 'Feature flag disabled' })
  @ApiResponse({ status: 429, description: 'Too many requests' })
  getTrends(@Query() query: SystemHealthTrendsQueryDto) {
    return this.systemHealthService.getTrends(query);
  }

  @Get('events')
  @ApiOperation({
    summary: 'Get read-only paginated system health events (Admin only)',
  })
  @ApiResponse({ status: 200, description: 'System health events retrieved' })
  @ApiResponse({ status: 400, description: 'Invalid query parameter' })
  @ApiResponse({ status: 401, description: 'Unauthorized' })
  @ApiResponse({ status: 403, description: 'Forbidden - requires ADMIN role' })
  @ApiResponse({ status: 404, description: 'Feature flag disabled' })
  @ApiResponse({ status: 429, description: 'Too many requests' })
  getEvents(@Query() query: SystemHealthEventsQueryDto) {
    return this.systemHealthService.getEvents(query);
  }
}
