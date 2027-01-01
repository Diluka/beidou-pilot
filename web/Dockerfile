ARG NODE_IMAGE=node:24-alpine

# 默认走国内镜像；CI 等海外构建用 --build-arg 换回官方源。
ARG ALPINE_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/alpine
ARG NPM_REGISTRY=https://registry.npmmirror.com

FROM docker:29.1-cli AS docker-cli

FROM ${NODE_IMAGE} AS alpine-sources
ARG ALPINE_MIRROR
# 基础镜像随 Alpine 版本切换 apk 源前缀（dl-cdn.alpinelinux.org/alpine → cdn.alpinelinux.org）；
# 两种前缀都替换成目标镜像根，保留其后的 /vX.Y/... 路径。
RUN sed -i -e "s|https://dl-cdn.alpinelinux.org/alpine|${ALPINE_MIRROR}|g" \
        -e "s|https://cdn.alpinelinux.org|${ALPINE_MIRROR}|g" \
        /etc/apk/repositories \
    && grep -qF "$ALPINE_MIRROR" /etc/apk/repositories

FROM alpine-sources AS img-parser-build
WORKDIR /img
RUN --mount=type=cache,target=/var/cache/apk apk add g++ make
COPY --from=imgsrc Makefile ImgResources.cpp ImgResources.h ImgKeys.cpp ./
RUN make build/libbeidou-img.so

FROM alpine-sources AS dependencies
WORKDIR /app
ENV PNPM_HOME=/pnpm
ENV PATH=$PNPM_HOME:$PATH
ARG NPM_REGISTRY
RUN --mount=type=cache,target=/root/.cache/node/corepack \
    COREPACK_NPM_REGISTRY="$NPM_REGISTRY" corepack enable \
    && COREPACK_NPM_REGISTRY="$NPM_REGISTRY" corepack prepare pnpm@11.29.0 --activate
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN --mount=type=cache,target=/pnpm/store \
    pnpm install --frozen-lockfile --registry="$NPM_REGISTRY"

FROM dependencies AS build
ENV NEXT_TELEMETRY_DISABLED=1
COPY . .
RUN --mount=type=cache,target=/app/.next/cache pnpm build

FROM dependencies AS production-dependencies
RUN pnpm prune --prod

FROM alpine-sources AS runtime
RUN --mount=type=cache,target=/var/cache/apk \
    apk add bash ca-certificates coreutils git github-cli jq python3 py3-yaml tar util-linux
ENV BEIDOU_IMG_LIBRARY=/opt/beidou-pilot/lib/libbeidou-img.so
COPY --from=img-parser-build /img/build/libbeidou-img.so ${BEIDOU_IMG_LIBRARY}
RUN python3 -c 'import ctypes, os; ctypes.CDLL(os.environ["BEIDOU_IMG_LIBRARY"])'
COPY --from=notices LICENSE NOTICE /usr/share/licenses/beidou-pilot/
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins/docker-buildx /usr/local/libexec/docker/cli-plugins/docker-buildx
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose
WORKDIR /app
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
ENV HOSTNAME=0.0.0.0
ENV PORT=3000
ENV DOCKER_CONFIG=/tmp/docker-config
COPY --from=build /app/.next ./.next
COPY --from=production-dependencies /app/node_modules ./node_modules
COPY package.json next.config.ts server.mjs ./
# The custom server and its workers run outside the Next bundle.
COPY --chmod=u=rwX,go=rX lib/ ./lib/
EXPOSE 3000
USER node
CMD ["node", "server.mjs"]
