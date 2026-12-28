# ==============================================================================
# GMS Enterprise Backend Multi-Stage Container Architecture
# ==============================================================================
# Stage 1: Builder (Full build toolchain)
# Stage 2: Migrator (Hardened local Prisma CLI, zero npm/npx/corepack attack surface)
# Stage 3: Prod-Deps (Pristine production-only dependencies without dev CVE footprint)
# Stage 4: Runtime (Ultra-minimal Alpine container with zero npm/npx attack surface)
# ==============================================================================

# ------------------------------------------------------------------------------
# Stage 1: Builder
# ------------------------------------------------------------------------------
FROM node:22-alpine3.22 AS builder

# Resilient Alpine repository configuration avoiding TLS handshake drops on restricted networks
# Install native compilation toolchain for argon2 / bcrypt
RUN sed -i 's/https/http/g' /etc/apk/repositories \
    && apk add --no-cache python3 make g++

WORKDIR /app

COPY package*.json ./
COPY prisma ./prisma/

RUN npm ci

COPY . .

RUN npx prisma generate
RUN npm run build

# ------------------------------------------------------------------------------
# Stage 2: Migrator (Hardened local Prisma CLI & Schema Deployment Operator Container)
# ------------------------------------------------------------------------------
FROM node:22-alpine3.22 AS migrator

RUN sed -i 's/https/http/g' /etc/apk/repositories \
    && apk upgrade --no-cache \
    && apk add --no-cache postgresql15-client dumb-init \
    && pg_dump --version | grep -q ' 15\.' \
    && pg_restore --version | grep -q ' 15\.' \
    && psql --version | grep -q ' 15\.' \
    && rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn*

WORKDIR /app

# High-speed native chown copy avoids slow recursive layer chmod
COPY --chown=node:node --from=builder /app/package*.json ./
COPY --chown=node:node --from=builder /app/node_modules ./node_modules
COPY --chown=node:node --from=builder /app/dist ./dist
COPY --chown=node:node --from=builder /app/prisma ./prisma
COPY --chown=node:node --from=builder /app/scripts ./scripts

RUN mkdir -p /app/uploads /app/backups/local /app/backups/nas /app/logs /home/node/.cache \
    && chown -R node:node /home/node /app/uploads /app/backups /app/logs

USER node

ARG GIT_SHA=unknown
ARG GIT_SOURCE=https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System
ARG BUILD_DATE=unknown
LABEL org.opencontainers.image.revision="${GIT_SHA}" \
      org.opencontainers.image.source="${GIT_SOURCE}" \
      com.gms.git-sha="${GIT_SHA}" \
      org.opencontainers.image.created="${BUILD_DATE}"

ENTRYPOINT ["dumb-init", "--"]
CMD ["sh", "-c", "node /app/node_modules/prisma/build/index.js migrate deploy && node scripts/verify-migration-invariants.js && node scripts/enforce-audit-immutability.js"]

# ------------------------------------------------------------------------------
# Stage 3: Pristine Production Dependencies (Zero devDependencies footprint)
# ------------------------------------------------------------------------------
FROM node:22-alpine3.22 AS prod_deps

RUN sed -i 's/https/http/g' /etc/apk/repositories \
    && apk add --no-cache python3 make g++

WORKDIR /app

COPY package*.json ./

# Install exclusively production dependencies (skipping dev postinstall hook)
RUN npm ci --omit=dev --ignore-scripts

# Copy generated Prisma engine & client artifacts directly from builder
COPY --from=builder /app/node_modules/.prisma ./node_modules/.prisma
COPY --from=builder /app/node_modules/@prisma/client ./node_modules/@prisma/client

# ------------------------------------------------------------------------------
# Stage 4: Production Runtime (Zero npm/npx Hardened Node 22 Alpine Container)
# ------------------------------------------------------------------------------
FROM node:22-alpine3.22 AS runtime

RUN sed -i 's/https/http/g' /etc/apk/repositories \
    && apk upgrade --no-cache \
    && apk add --no-cache \
    postgresql15-client \
    dumb-init \
    && pg_dump --version | grep -q ' 15\.' \
    && pg_restore --version | grep -q ' 15\.' \
    && psql --version | grep -q ' 15\.' \
    && rm -rf /usr/local/lib/node_modules/npm /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack

WORKDIR /app

# Copy production runtime bundle with native chown (strictly production node_modules from prod_deps stage)
COPY --chown=node:node --from=prod_deps /app/package*.json ./
COPY --chown=node:node --from=prod_deps /app/node_modules ./node_modules
COPY --chown=node:node --from=builder /app/dist ./dist
COPY --chown=node:node --from=builder /app/prisma ./prisma
COPY --chown=node:node --from=builder /app/scripts ./scripts

RUN mkdir -p /app/uploads /app/backups/local /app/backups/nas /app/logs /home/node/.cache \
    && chown -R node:node /home/node /app/uploads /app/backups /app/logs

EXPOSE 3001

USER node

ARG GIT_SHA=unknown
ARG GIT_SOURCE=https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System
ARG BUILD_DATE=unknown
LABEL org.opencontainers.image.revision="${GIT_SHA}" \
      org.opencontainers.image.source="${GIT_SOURCE}" \
      com.gms.git-sha="${GIT_SHA}" \
      org.opencontainers.image.created="${BUILD_DATE}"

ENTRYPOINT ["dumb-init", "--"]
CMD ["node", "dist/src/main"]
