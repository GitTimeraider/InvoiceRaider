# ---------- Runtime binaries (Deno, Bun) ----------
# Kept as their own `FROM` stages (instead of an inline `COPY --from=image:tag`)
# so Dependabot's docker ecosystem can see and bump them. These use the target
# platform, so each architecture's image gets a matching binary.
FROM denoland/deno:bin-2.9.10 AS deno-bin
FROM oven/bun:1 AS bun-bin


# ---------- Frontend build (Bun) ----------
# Built on the build machine's own platform: the output is plain JavaScript,
# so it is identical for every target architecture and never needs emulation.
FROM --platform=$BUILDPLATFORM oven/bun:1 AS frontend-builder
WORKDIR /app/frontend

COPY frontend/package.json frontend/bun.lock ./
RUN bun install --frozen-lockfile

COPY frontend .
COPY NAME /app/NAME

RUN cp /app/NAME static/NAME 2>/dev/null || true
RUN bun run build


# ---------- Base runtime (Debian + deps + Deno + Bun) ----------
FROM debian:13-slim AS runtime

ENV DEBIAN_FRONTEND=noninteractive

# `apt-get upgrade` pulls Debian security fixes for packages that ship in the
# base image (libzstd1, passwd, login.defs, ...). Docker Hub only republishes
# debian:13-slim every few weeks, and Dependabot cannot bump OS packages, so
# without it the image keeps known-vulnerable packages until that rebuild.
RUN apt-get update && apt-get upgrade -y --no-install-recommends \
  && apt-get install -y --no-install-recommends \
    ca-certificates curl fontconfig python3 weasyprint \
    fonts-dejavu fonts-liberation fonts-noto \
    libpango-1.0-0 libpangoft2-1.0-0 libharfbuzz0b libharfbuzz-subset0 \
    libcairo2 libglib2.0-0 libexpat1 \
  && (command -v setpriv || apt-get install -y --no-install-recommends setpriv) \
  && command -v setpriv \
  && rm -rf /var/lib/apt/lists/*

# Install Deno
COPY --from=deno-bin /deno /usr/local/bin/deno

# Install Bun
COPY --from=bun-bin /usr/local/bin/bun /usr/local/bin/bun

# ---------- App setup ----------
WORKDIR /app

# Backend
COPY backend ./backend

# Frontend build output
COPY --from=frontend-builder /app/frontend/build ./frontend/build
# Entry point that restores runtime ORIGIN support (see frontend/server.js)
COPY frontend/server.js ./frontend/server.js
# Frontend runtime manifest for production dependency install
COPY frontend/package.json frontend/bun.lock ./frontend/
RUN cd /app/frontend && bun install --frozen-lockfile --production

# Shared files
COPY NAME ./NAME

# Pre-fetch backend dependencies at build time so the container never needs
# to download or write into its module cache at runtime.
# Lazily imported modules (pdf-lib, nodemailer, zip.js) use static
# `import("...")` specifiers, so `deno cache` still pre-fetches them.
ENV DENO_DIR=/app/.deno
RUN cd /app/backend && deno cache src/app.ts

# Unprivileged runtime user. Running as non-root means the app works with
# `--cap-drop=ALL` (root without CAP_DAC_OVERRIDE cannot open files it does not
# own, which is what breaks a root container under cap-drop).
ARG APP_UID=1000
ARG APP_GID=1000
RUN groupadd --gid ${APP_GID} invoiceraider \
  && useradd --uid ${APP_UID} --gid ${APP_GID} --create-home --shell /usr/sbin/nologin invoiceraider \
  && mkdir -p /app/data \
  && chown -R ${APP_UID}:${APP_GID} /app/data /app/.deno \
  && chmod -R a+rX /app/.deno
# Caches (fontconfig, etc.) go to /tmp so any UID passed via `--user` works.
ENV HOME=/home/invoiceraider \
    XDG_CACHE_HOME=/tmp/.cache \
    DATABASE_PATH=/app/data/invio.db
# Lower idle memory: fewer glibc malloc arenas (less fragmentation in the
# multi-threaded Deno/Bun runtimes) and no Deno upgrade check on startup.
ENV MALLOC_ARENA_MAX=2 \
    DENO_NO_UPDATE_CHECK=1
VOLUME ["/app/data"]


# ---------- Config ----------
COPY --chmod=755 start.sh /usr/local/bin/start.sh
COPY --chmod=755 docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh

EXPOSE 8000

USER ${APP_UID}:${APP_GID}

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["/usr/local/bin/start.sh"]
