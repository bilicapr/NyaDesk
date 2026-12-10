# syntax=docker/dockerfile:1

# wrangler dev 需要 Node >= 24（见 package.json engines）。
# bookworm-slim 用 glibc，workerd 的预编译二进制依赖它；不要换 alpine。
FROM node:24-bookworm-slim

# workerd starts an internal TLS-capable "internet" service and refuses to run
# without a system CA bundle; bookworm-slim does not ship ca-certificates.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Local Explorer / Observability 是免鉴权的本地管理接口（可直写 DO 的 SQLite），
# 只要端口对外就必须关掉。
ENV NODE_ENV=development \
    WRANGLER_SEND_METRICS=false \
    X_LOCAL_EXPLORER=false \
    X_LOCAL_OBSERVABILITY=false \
    CI=1

WORKDIR /app

# 先只拷依赖清单，利用构建缓存。
COPY package.json package-lock.json ./
RUN npm ci --include=dev --no-audit --no-fund

COPY . .

# 仓库里所有源码都是运行期由 wrangler/esbuild 处理的，无需额外构建步骤。
EXPOSE 12827
VOLUME ["/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:12827/v1/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

# 本地 workerd 模式：无需 Cloudflare 账号，Durable Object 的 SQLite
# 状态全部落在 /data（挂卷即可持久化）。
#
# 容器内仍监听 0.0.0.0（容器网络本身是隔离的）；宿主侧的默认绑定在
# docker-compose.yml 里改为 127.0.0.1，对外必须由 TLS 入口接管。
# TRUSTED_CLIENT_IP_HEADER 只在 TLS 入口确实会覆盖那个客户端地址头时才设置；
# 默认 none = 不信任任何地址头（直连客户端可以自己伪造它们）。
CMD ["sh", "-c", "exec node node_modules/wrangler/bin/wrangler.js dev --local --ip 0.0.0.0 --port 12827 --persist-to /data --show-interactive-dev-session=false --var \"TRUSTED_CLIENT_IP_HEADER:${TRUSTED_CLIENT_IP_HEADER:-none}\""]
