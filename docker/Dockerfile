# MTG-Catalogue — Backend-Image (Docker-Variante)
#
# Baut den Server-Code aus dem Quell-Repo (server/app) in ein Image.
# Der Build-Kontext ist das Repo-Root; der Server-Code wird vor dem Build
# von docker/compose.sh nach server/ gelegt (siehe .dockerignore).
#
# Layout im Image (identisch zum nativen Pfad, damit Migration und
# Health-Check in beiden Welten dasselbe tun):
#   /srv/src/app/...        Python-Paket
#   /srv/src/alembic/...    Migrationen
#   /srv/src/alembic.ini    Alembic-Konfiguration
FROM python:3.13-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONPATH=/srv/src \
    PIP_NO_CACHE_DIR=1

RUN apt-get update \
 && apt-get install -y --no-install-recommends build-essential libpq-dev curl \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /srv/src
COPY server/app/ /srv/src/
COPY server/pyproject.toml /srv/src/pyproject.toml
COPY server/README.md /srv/src/README.md

# Installiert das Paket "app" samt aller Abhängigkeiten aus pyproject.toml
# (alembic, fastapi, gunicorn, uvicorn, asyncpg, sqlalchemy, ...).
RUN python -m venv /srv/venv \
 && /srv/venv/bin/pip install --upgrade pip wheel \
 && /srv/venv/bin/pip install /srv/src

ENV PATH="/srv/venv/bin:$PATH"
WORKDIR /srv/src
EXPOSE 3002 3003
# uvicorn.workers.UvicornWorker: gunicorn braucht für eine ASGI-App einen
# ASGI-Worker. Er reicht gunicorn's forwarded_allow_ips an uvicorn durch
# (uvicorn/workers.py) — die Trusted-Proxy-Liste bleibt also wirksam.
CMD ["gunicorn", "app.main:app", "-k", "uvicorn.workers.UvicornWorker", "--workers", "2", "--bind", "0.0.0.0:3002"]
