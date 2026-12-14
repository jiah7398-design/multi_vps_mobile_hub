# Control Plane Production Container Image
# Context: repository root (d:\Antigavity saved -> ../.. from deploy/control-plane)
# Strict compliance: pure FastAPI/Uvicorn control plane, zero anti-bot/CAPTCHA bypass tooling.

FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    CP_DATA_DIR=/data/control-plane

WORKDIR /app

# Install Python dependencies first for better layer caching
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt

# Copy backend source package
COPY backend /app/backend

# Create non-root runtime user and persistent data directories
RUN groupadd -r -g 10001 hubcp \
    && useradd -r -u 10001 -g hubcp -d /app -s /usr/sbin/nologin hubcp \
    && mkdir -p /data/control-plane/staged /data/control-plane/db \
    && chown -R hubcp:hubcp /app /data/control-plane

USER hubcp

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request, sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/healthz', timeout=3).status == 200 else 1)"]

CMD ["uvicorn", "backend.control_plane.app:app", "--host", "0.0.0.0", "--port", "8080"]
