# syntax=docker/dockerfile:1.7

FROM python:3.12-slim AS base

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    UV_LINK_MODE=copy \
    UV_COMPILE_BYTECODE=1

COPY --from=ghcr.io/astral-sh/uv:0.8.22 /uv /uvx /bin/

WORKDIR /app

FROM base AS builder

# Build context is the repository root (so the shared samples/ can be baked in for
# the one-shot seed job): docker build -f apps/api/Dockerfile .
COPY apps/api/pyproject.toml apps/api/uv.lock ./
RUN uv sync --frozen --no-dev --no-install-project

COPY apps/api/app ./app
COPY apps/api/scripts ./scripts
COPY samples ./samples
RUN uv sync --frozen --no-dev

FROM python:3.12-slim AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PATH="/app/.venv/bin:${PATH}"

WORKDIR /app

# Azure CLI is only needed to reuse a host `az login` in local docker-compose runs.
# Azure-hosted deployments authenticate with a managed identity, so it is off by default.
ARG INSTALL_AZURE_CLI=false
RUN if [ "$INSTALL_AZURE_CLI" = "true" ]; then \
      apt-get update \
      && apt-get install -y --no-install-recommends ca-certificates curl gnupg \
      && mkdir -p /etc/apt/keyrings \
      && curl -fsSL https://packages.microsoft.com/keys/microsoft.asc \
          | gpg --dearmor -o /etc/apt/keyrings/microsoft.gpg \
      && chmod go+r /etc/apt/keyrings/microsoft.gpg \
      && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/azure-cli/ bookworm main" \
          > /etc/apt/sources.list.d/azure-cli.list \
      && apt-get update \
      && apt-get install -y --no-install-recommends azure-cli \
      && rm -rf /var/lib/apt/lists/*; \
    fi

COPY --from=builder /app /app
RUN chmod +x /app/scripts/docker-entrypoint.sh

EXPOSE 8000

ENTRYPOINT ["./scripts/docker-entrypoint.sh"]
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
