# ─── Stage 1: builder ─────────────────────────────────────────────────────────
FROM python:3.12-slim AS builder

WORKDIR /build

# Install deps vào prefix riêng để copy sang stage cuối
COPY requirements.txt .
RUN pip install --no-cache-dir --prefix=/install -r requirements.txt


# ─── Stage 2: runtime ─────────────────────────────────────────────────────────
FROM python:3.12-slim

# Metadata
LABEL org.opencontainers.image.title="shop-analytics"
LABEL org.opencontainers.image.description="Flask dashboard – RDS MySQL + ElastiCache Valkey"

# Không tạo .pyc, log thẳng ra stdout (quan trọng với Docker)
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

# Copy installed packages từ builder
COPY --from=builder /install /usr/local

# Copy source code (không copy .env — truyền qua docker run -e hoặc --env-file)
COPY app.py        ./
COPY wsgi.py       ./
COPY templates/    ./templates/
COPY static/       ./static/

# Port mà Gunicorn lắng nghe
EXPOSE 5000

# Non-root user để tăng bảo mật
RUN useradd -m -u 1000 appuser && chown -R appuser /app
USER appuser

# Gunicorn: 2 worker/CPU, timeout 60s
CMD ["gunicorn", \
     "--workers", "2", \
     "--bind", "0.0.0.0:5000", \
     "--timeout", "60", \
     "--access-logfile", "-", \
     "--error-logfile", "-", \
     "wsgi:app"]
