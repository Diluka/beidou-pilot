FROM docker:29.1-cli AS docker-cli

FROM node:24-alpine AS dependencies
WORKDIR /app
ENV PNPM_HOME=/pnpm
ENV PATH=$PNPM_HOME:$PATH
RUN corepack enable && corepack prepare pnpm@11.29.0 --activate
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN pnpm install --frozen-lockfile

FROM dependencies AS build
ENV NEXT_TELEMETRY_DISABLED=1
COPY . .
RUN pnpm build

FROM dependencies AS production-dependencies
RUN pnpm prune --prod

FROM node:24-alpine AS runtime
RUN apk add --no-cache bash ca-certificates coreutils git github-cli jq python3 tar util-linux
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose
WORKDIR /app
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
ENV HOSTNAME=0.0.0.0
ENV PORT=3000
COPY --from=build /app/.next ./.next
COPY --from=production-dependencies /app/node_modules ./node_modules
COPY package.json next.config.ts server.mjs ./
COPY lib/remote-path.mjs lib/rfb-input.mjs ./lib/
EXPOSE 3000
USER node
CMD ["node", "server.mjs"]
