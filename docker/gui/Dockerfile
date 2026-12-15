ARG WINE_BASE=scottyhardy/docker-wine:stable-11.0-20261025

# 基础镜像默认内联构建（`base` 阶段）；预构建后可用 GUI_BASE_IMAGE 指向本地标签，
# 应用镜像只重建 COPY 层。缺省不传时 compose 仍能从零自行构建，不依赖预构建步骤。
ARG GUI_BASE_IMAGE=base

# 默认走国内镜像；CI 等海外构建用 --build-arg 换回官方源。
ARG UBUNTU_ARCHIVE_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/ubuntu/
ARG UBUNTU_SECURITY_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/ubuntu/
ARG WINE_APT_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/wine-builds/ubuntu/

# 替换源只做一次，基础镜像和应用镜像共用这一层；包和下载一律挂在构建缓存里，不进镜像。
FROM ${WINE_BASE} AS apt-sources
USER root
ARG UBUNTU_ARCHIVE_MIRROR
ARG UBUNTU_SECURITY_MIRROR
ARG WINE_APT_MIRROR
RUN sed -i "s|http://archive.ubuntu.com/ubuntu/|${UBUNTU_ARCHIVE_MIRROR}|" /etc/apt/sources.list.d/ubuntu.sources \
    && sed -i "s|http://security.ubuntu.com/ubuntu/|${UBUNTU_SECURITY_MIRROR}|" /etc/apt/sources.list.d/ubuntu.sources \
    && sed -i "s|https://dl.winehq.org/wine-builds/ubuntu/|${WINE_APT_MIRROR}|" /etc/apt/sources.list \
    && grep -qF "$UBUNTU_ARCHIVE_MIRROR" /etc/apt/sources.list.d/ubuntu.sources \
    && grep -qF "$UBUNTU_SECURITY_MIRROR" /etc/apt/sources.list.d/ubuntu.sources \
    && grep -qF "$WINE_APT_MIRROR" /etc/apt/sources.list

# 基础镜像：Wine 运行库、VirtualGL 与账号环境。基础库很少变化，用
# `docker build --target base --tag ...` 单独构建成镜像后，应用提交不再重建这段。
FROM apt-sources AS base
USER root

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl iptables iproute2 xdotool x11-utils x11-apps x11vnc xvfb xfwm4 \
    imagemagick fonts-wqy-microhei locales python3 util-linux \
    libgl1 libgl1:i386 libegl1 libegl1:i386 libgl1-mesa-dri libgl1-mesa-dri:i386 mesa-utils \
    libxtst6 libxtst6:i386 libxv1 libxv1:i386 libglu1-mesa libglu1-mesa:i386 libstdc++6

RUN --mount=type=cache,target=/var/cache/beidou/debs \
    set -eu \
    && cd /var/cache/beidou/debs \
    && for deb in virtualgl_3.1.5_amd64.deb virtualgl32_3.1.5_amd64.deb; do \
        if [ ! -s "$deb" ]; then \
            curl --fail --location --retry 3 \
                "https://github.com/VirtualGL/virtualgl/releases/download/3.1.5/$deb" \
                --output "$deb.part"; \
            mv -- "$deb.part" "$deb"; \
        fi; \
    done \
    && dpkg -i virtualgl_3.1.5_amd64.deb virtualgl32_3.1.5_amd64.deb

RUN localedef -i zh_CN -f UTF-8 zh_CN.UTF-8 \
    && useradd --uid 1000 --create-home --shell /bin/bash v17client \
    && install -d -o 1000 -g 1000 /work \
    && install -d -m 1777 /tmp/.X11-unix

# 与运行镜像使用同一 Python，只把通信依赖复制到 bot-link 私有目录。
FROM ${GUI_BASE_IMAGE} AS bot-link-build
USER root
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3-pip
RUN --mount=type=cache,target=/root/.cache/pip \
    python3 -m pip install --target /opt/bot-link --only-binary=:all: \
        'python-socketio[asyncio_client]==5.16.0' python-engineio==4.15.3 aiohttp==3.14.5

# 应用镜像：IMG 解析器从基础镜像起编，运行层只装载 CLI、Lua 与桥工件。
FROM ${GUI_BASE_IMAGE} AS img-parser-build
USER root
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends g++
WORKDIR /source
COPY shared/img/ shared/img/
RUN g++ -std=c++17 -O2 -fPIC -shared shared/img/ImgResources.cpp \
    shared/img/ImgKeys.cpp -o /libbeidou-img.so

FROM ${GUI_BASE_IMAGE} AS runtime
USER root

COPY --from=bot-link-build /opt/bot-link/ /opt/bot-link/
COPY docker/gui/network/ /opt/beidou/network/
COPY --chmod=755 docker/gui/entrypoint.sh docker/gui/bootstrap.sh docker/gui/prepare-client.sh \
    docker/gui/vnc-tunnel.py /opt/beidou/
COPY docker/gui/chinese-fontlink.reg /opt/beidou/
COPY LICENSE NOTICE /usr/share/licenses/beidou-pilot/
COPY third_party/detours/LICENSE.md /usr/share/licenses/beidou-pilot/detours.LICENSE.md
COPY third_party/lua/lua.h /usr/share/licenses/beidou-pilot/lua.LICENSE.h
COPY cli/beidou-pilot cli/runtime-ui.py /opt/beidou-pilot/cli/
COPY cli/beidou_pilot/ /opt/beidou-pilot/cli/beidou_pilot/
COPY tools/shop_index.py tools/shop_selection.py /opt/beidou-pilot/tools/
COPY bot/*.lua /opt/beidou-pilot/bot/
COPY bot/lib/ /opt/beidou-pilot/bot/lib/
COPY bot/observation/ /opt/beidou-pilot/bot/observation/
COPY bot/quest/ /opt/beidou-pilot/bot/quest/
COPY bot/lib/terrain.lua bot/lib/move.lua /opt/beidou-pilot/ship-guard/lib/
COPY --from=img-parser-build /libbeidou-img.so /opt/beidou-pilot/lib/libbeidou-img.so
COPY shared/scripts/ /opt/beidou-pilot/shared/scripts/
COPY docker/runtime/entrypoint.py /opt/beidou-pilot/entrypoint.py
COPY build-input/ijl15.dll build-input/manifest.json /opt/beidou-pilot/native/
ARG SOURCE_REVISION=unversioned
RUN printf '%s\n' "$SOURCE_REVISION" > /opt/beidou-pilot/REVISION \
    && ln -s /opt/beidou-pilot/cli/beidou-pilot /usr/local/bin/beidou-pilot \
    && chmod -R a+rX /opt/beidou-pilot /usr/share/licenses/beidou-pilot

LABEL org.opencontainers.image.title="beidou-pilot-gui" \
      org.opencontainers.image.description="Persistent GUI game client and its control CLI" \
      org.opencontainers.image.licenses="AGPL-3.0-only" \
      org.opencontainers.image.revision=$SOURCE_REVISION \
      beidou.backend=beidou
ENV LANG=zh_CN.UTF-8 DISPLAY=:97 WINEPREFIX=/work/runtime/prefix WINEARCH=win32 \
    CLIENT_ROOT=/work MAPLE_BACKEND=beidou MAPLE_RESOURCES_CONFIG=/work/config/resources.json \
    BEIDOU_QUEST_ROOT=/work/bot/quest BEIDOU_SUPPLY_ROOT=/work/bot/supply LD_LIBRARY_PATH=/opt/beidou-pilot/lib \
    PYTHONPATH=/opt/beidou-pilot/cli:/opt/beidou-pilot PYTHONDONTWRITEBYTECODE=1
WORKDIR /work
STOPSIGNAL SIGTERM
ENTRYPOINT ["python3", "/opt/beidou-pilot/entrypoint.py"]
