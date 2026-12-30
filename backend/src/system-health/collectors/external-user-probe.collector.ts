import type {
  HealthStatus,
  SourceFreshnessInput,
} from '../system-health-indicators.util';

export const EXTERNAL_USER_PROBE_SOURCE_ID = 'external-user-probe';
export const DEFAULT_PROBE_TIMEOUT_MS = 3_000;
export const MAX_PROBE_TIMEOUT_MS = 5_000;
export const DEFAULT_PROBE_MAX_RESPONSE_BYTES = 16_384;
export const DEFAULT_PROBE_MAX_AGE_MS = 180_000;

export type ProbeObserverPerspective =
  'EXTERNAL_INDEPENDENT' | 'LOCAL_SAME_HOST' | 'UNCONFIGURED';

export interface ProbeReadableStream {
  getReader(): {
    read(): Promise<{ done: boolean; value?: Uint8Array }>;
    cancel(): Promise<void>;
  };
}

export interface ProbeFetchResponse {
  ok: boolean;
  status: number;
  body?: ProbeReadableStream | null;
  text(): Promise<string>;
  headers?: { get(name: string): string | null };
}

export type ProbeFetchFn = (
  url: string,
  init: { method: 'GET'; signal: AbortSignal; redirect: 'error' },
) => Promise<ProbeFetchResponse>;

export interface ExternalUserProbeConfig {
  targetUrl?: string | null;
  allowedTargets?: string[];
  observerPerspective?: ProbeObserverPerspective;
  timeoutMs?: number;
  maxResponseBytes?: number;
  maxAgeMs?: number;
  fetchFn?: ProbeFetchFn;
  clock?: () => number;
}

export interface ExternalUserProbeResult {
  source: SourceFreshnessInput;
  status: HealthStatus;
  httpStatus: number | null;
  latencyMs: number | null;
  observerPerspective: ProbeObserverPerspective;
  failureCode: string | null;
  reason: string;
}

export function isAllowedProbeUrl(
  rawUrl: string | null | undefined,
  allowedTargets: string[],
): string | null {
  if (typeof rawUrl !== 'string' || !rawUrl.trim()) return null;
  if (/[\0\r\n\t]/.test(rawUrl)) return null;
  let parsed: URL;
  try {
    parsed = new URL(rawUrl.trim());
  } catch {
    return null;
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return null;
  if (parsed.username || parsed.password) return null;
  const normalizedTarget = parsed.toString();
  const allowedSet = new Set(
    allowedTargets
      .map((u) => {
        try {
          return new URL(u.trim()).toString();
        } catch {
          return '';
        }
      })
      .filter(Boolean),
  );
  return allowedSet.has(normalizedTarget) ? normalizedTarget : null;
}

/**
 * Reads response bytes in a strictly bounded streaming loop.
 * Immediately cancels stream & aborts request once maxBytes is exceeded (never buffers unbounded body).
 */
async function readResponseBounded(
  response: ProbeFetchResponse,
  maxBytes: number,
  controller: AbortController,
): Promise<number> {
  const contentLenHeader = response.headers?.get('content-length');
  if (contentLenHeader) {
    const parsedLen = Number(contentLenHeader);
    if (Number.isFinite(parsedLen) && parsedLen > maxBytes) {
      controller.abort();
      if (response.body?.getReader) {
        try {
          await response.body.getReader().cancel();
        } catch {
          // ignore cancel errors
        }
      }
      throw new Error('PROBE_RESPONSE_TOO_LARGE');
    }
  }

  if (response.body && typeof response.body.getReader === 'function') {
    const reader = response.body.getReader();
    let totalBytes = 0;
    try {
      while (true) {
        const chunk = await reader.read();
        if (chunk.done) break;
        const size = chunk.value ? chunk.value.byteLength : 0;
        totalBytes += size;
        if (totalBytes > maxBytes) {
          controller.abort();
          try {
            await reader.cancel();
          } catch {
            // ignore cancel errors
          }
          throw new Error('PROBE_RESPONSE_TOO_LARGE');
        }
      }
      return totalBytes;
    } finally {
      // Nothing retained: never returns or logs raw response body.
    }
  }

  // Fallback for minimal mock responses without ReadableStream
  const text = await response.text();
  const byteLen = Buffer.byteLength(text, 'utf8');
  if (byteLen > maxBytes) {
    throw new Error('PROBE_RESPONSE_TOO_LARGE');
  }
  return byteLen;
}

/**
 * Read-only availability probe from the user perspective.
 *
 * Security & honesty invariants:
 * - Strict URL allowlist, no credentials, no redirects, bounded timeout & streaming byte cap.
 * - Never returns or logs raw response body.
 * - Local/same-host probes are NEVER reported as independent external availability evidence.
 */
export class ExternalUserProbeCollector {
  private readonly targetUrl: string | null;
  private readonly allowedTargets: string[];
  private readonly observerPerspective: ProbeObserverPerspective;
  private readonly timeoutMs: number;
  private readonly maxResponseBytes: number;
  private readonly maxAgeMs: number;
  private readonly fetchFn: ProbeFetchFn;
  private readonly clock: () => number;

  constructor(config: ExternalUserProbeConfig = {}) {
    this.allowedTargets = Array.isArray(config.allowedTargets)
      ? config.allowedTargets
      : [];
    this.targetUrl = isAllowedProbeUrl(config.targetUrl, this.allowedTargets);
    this.observerPerspective = config.observerPerspective ?? 'UNCONFIGURED';
    this.timeoutMs =
      typeof config.timeoutMs === 'number' && config.timeoutMs >= 100
        ? Math.min(MAX_PROBE_TIMEOUT_MS, Math.floor(config.timeoutMs))
        : DEFAULT_PROBE_TIMEOUT_MS;
    this.maxResponseBytes =
      typeof config.maxResponseBytes === 'number' &&
      config.maxResponseBytes >= 256
        ? Math.min(65_536, Math.floor(config.maxResponseBytes))
        : DEFAULT_PROBE_MAX_RESPONSE_BYTES;
    this.maxAgeMs =
      typeof config.maxAgeMs === 'number' && config.maxAgeMs >= 10_000
        ? Math.floor(config.maxAgeMs)
        : DEFAULT_PROBE_MAX_AGE_MS;
    this.fetchFn = config.fetchFn ?? ((url, init) => fetch(url, init));
    this.clock = config.clock ?? (() => Date.now());
  }

  async runProbe(
    externalSignal?: AbortSignal,
  ): Promise<ExternalUserProbeResult> {
    const nowMs = this.clock();
    const nowIso = new Date(nowMs).toISOString();

    if (this.observerPerspective !== 'EXTERNAL_INDEPENDENT') {
      return {
        source: {
          sourceId: EXTERNAL_USER_PROBE_SOURCE_ID,
          measuredAt: null,
          receivedAt: nowIso,
          validUntil: null,
          maxAgeMs: this.maxAgeMs,
        },
        status: 'UNKNOWN',
        httpStatus: null,
        latencyMs: null,
        observerPerspective: this.observerPerspective,
        failureCode: 'NOT_INDEPENDENT',
        reason:
          this.observerPerspective === 'LOCAL_SAME_HOST'
            ? 'Probe lokal tidak dianggap bukti akses eksternal pengguna independen.'
            : 'Titik pengamatan eksternal independen belum dikonfigurasi.',
      };
    }

    if (!this.targetUrl) {
      return {
        source: {
          sourceId: EXTERNAL_USER_PROBE_SOURCE_ID,
          measuredAt: null,
          receivedAt: nowIso,
          validUntil: null,
          maxAgeMs: this.maxAgeMs,
        },
        status: 'UNKNOWN',
        httpStatus: null,
        latencyMs: null,
        observerPerspective: this.observerPerspective,
        failureCode: 'TARGET_NOT_ALLOWED',
        reason: 'Target probe tidak tersedia atau tidak berada pada allowlist.',
      };
    }

    const controller = new AbortController();
    const onExternalAbort = () => controller.abort();
    if (externalSignal) {
      if (externalSignal.aborted) {
        controller.abort();
      } else {
        externalSignal.addEventListener('abort', onExternalAbort, {
          once: true,
        });
      }
    }
    const timer = setTimeout(() => controller.abort(), this.timeoutMs);
    const startMs = this.clock();

    try {
      const response = await this.fetchFn(this.targetUrl, {
        method: 'GET',
        signal: controller.signal,
        redirect: 'error',
      });
      const receivedHttpStatus = response.status;
      const isCriticalGatewayHttp =
        receivedHttpStatus === 502 ||
        receivedHttpStatus === 503 ||
        receivedHttpStatus === 504;

      try {
        await readResponseBounded(response, this.maxResponseBytes, controller);
      } catch (readErr) {
        const readMsg = readErr instanceof Error ? readErr.message : '';
        if (readMsg === 'PROBE_RESPONSE_TOO_LARGE') {
          const endMs = this.clock();
          const endIso = new Date(endMs).toISOString();
          const latencyMs = Math.max(0, endMs - startMs);
          const validUntilIso = new Date(endMs + this.maxAgeMs).toISOString();
          if (isCriticalGatewayHttp) {
            return {
              source: {
                sourceId: EXTERNAL_USER_PROBE_SOURCE_ID,
                measuredAt: endIso,
                receivedAt: endIso,
                validUntil: validUntilIso,
                maxAgeMs: this.maxAgeMs,
              },
              status: 'CRITICAL',
              httpStatus: receivedHttpStatus,
              latencyMs,
              observerPerspective: this.observerPerspective,
              failureCode: `HTTP_${receivedHttpStatus}_OVERSIZED`,
              reason: `Endpoint publik mengembalikan HTTP ${receivedHttpStatus} (pembacaan respons dihentikan karena melebihi batas ukuran).`,
            };
          }
          return {
            source: {
              sourceId: EXTERNAL_USER_PROBE_SOURCE_ID,
              measuredAt: endIso,
              receivedAt: endIso,
              validUntil: validUntilIso,
              maxAgeMs: this.maxAgeMs,
            },
            status: 'UNKNOWN',
            httpStatus: receivedHttpStatus,
            latencyMs,
            observerPerspective: this.observerPerspective,
            failureCode: 'RESPONSE_TOO_LARGE',
            reason: 'Respons probe melebihi batas ukuran aman.',
          };
        }
        throw readErr;
      }

      const endMs = this.clock();
      const endIso = new Date(endMs).toISOString();
      const latencyMs = Math.max(0, endMs - startMs);
      const validUntilIso = new Date(endMs + this.maxAgeMs).toISOString();

      if (response.ok && response.status >= 200 && response.status < 300) {
        return {
          source: {
            sourceId: EXTERNAL_USER_PROBE_SOURCE_ID,
            measuredAt: endIso,
            receivedAt: endIso,
            validUntil: validUntilIso,
            maxAgeMs: this.maxAgeMs,
          },
          status: 'HEALTHY',
          httpStatus: response.status,
          latencyMs,
          observerPerspective: this.observerPerspective,
          failureCode: null,
          reason: 'Endpoint publik merespons normal.',
        };
      }

      return {
        source: {
          sourceId: EXTERNAL_USER_PROBE_SOURCE_ID,
          measuredAt: endIso,
          receivedAt: endIso,
          validUntil: validUntilIso,
          maxAgeMs: this.maxAgeMs,
        },
        status: 'CRITICAL',
        httpStatus: response.status,
        latencyMs,
        observerPerspective: this.observerPerspective,
        failureCode: `HTTP_${response.status}`,
        reason: `Endpoint publik mengembalikan HTTP ${response.status}.`,
      };
    } catch (err) {
      const errMsg = err instanceof Error ? err.message : '';
      const isCancelled = externalSignal?.aborted === true;
      const isAbort =
        controller.signal.aborted ||
        (err instanceof Error && err.name === 'AbortError');
      const isTooLarge = errMsg === 'PROBE_RESPONSE_TOO_LARGE';
      const endMs = this.clock();
      const endIso = new Date(endMs).toISOString();

      return {
        source: {
          sourceId: EXTERNAL_USER_PROBE_SOURCE_ID,
          measuredAt: isCancelled ? null : endIso,
          receivedAt: endIso,
          validUntil: isCancelled
            ? null
            : new Date(endMs + this.maxAgeMs).toISOString(),
          maxAgeMs: this.maxAgeMs,
        },
        status: isTooLarge || isCancelled ? 'UNKNOWN' : 'CRITICAL',
        httpStatus: null,
        latencyMs: null,
        observerPerspective: this.observerPerspective,
        failureCode: isTooLarge
          ? 'RESPONSE_TOO_LARGE'
          : isCancelled
            ? 'ABORTED'
            : isAbort
              ? 'TIMEOUT'
              : 'NETWORK_ERROR',
        reason: isTooLarge
          ? 'Respons probe melebihi batas ukuran aman.'
          : isCancelled
            ? 'Probe dibatalkan saat penghentian collector.'
            : isAbort
              ? 'Probe eksternal melewati batas waktu.'
              : 'Probe eksternal gagal menjangkau target.',
      };
    } finally {
      clearTimeout(timer);
      if (externalSignal) {
        externalSignal.removeEventListener('abort', onExternalAbort);
      }
    }
  }
}
