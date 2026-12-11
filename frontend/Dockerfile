# Build Stage
FROM node:22-alpine AS build-stage
WORKDIR /app
COPY package*.json ./
RUN npm ci
COPY . .

# Set production API URL (nginx proxies /api to backend)
ENV VITE_API_BASE_URL=/api
ENV VITE_USE_MOCK_API=false

RUN npm run build

# Production Stage
FROM nginx:1.27.4-alpine-slim AS production-stage
RUN sed -i 's/https/http/g' /etc/apk/repositories \
    && apk upgrade --no-cache
COPY --from=build-stage /app/dist /usr/share/nginx/html
COPY nginx.conf /etc/nginx/conf.d/default.conf
EXPOSE 80

ARG GIT_SHA=unknown
ARG GIT_SOURCE=https://github.com/rahmatauliya10/Aplikasi-Gate-Management-System
ARG BUILD_DATE=unknown
LABEL org.opencontainers.image.revision="${GIT_SHA}" \
      org.opencontainers.image.source="${GIT_SOURCE}" \
      com.gms.git-sha="${GIT_SHA}" \
      org.opencontainers.image.created="${BUILD_DATE}"

CMD ["nginx", "-g", "daemon off;"]
