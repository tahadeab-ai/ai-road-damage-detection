# syntax=docker/dockerfile:1.7
ARG PYTHON_VERSION=3.11
ARG GPU_BASE_IMAGE=pytorch/pytorch:2.4.1-cuda12.1-cudnn9-runtime

# ------------------------------------------------------------------------------
# Stage 1: CPU dependency builder
# ------------------------------------------------------------------------------
FROM python:${PYTHON_VERSION}-slim-bookworm AS builder-cpu

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PYTHONDONTWRITEBYTECODE=1

WORKDIR /build

RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"

COPY requirements-cpu.txt pyproject.toml README.md ./
COPY src/ ./src/

RUN pip install --upgrade pip \
    && pip install -r requirements-cpu.txt \
    && pip install --no-deps .

# ------------------------------------------------------------------------------
# Stage 2: Optional GPU runtime target (`docker build --target runtime-gpu`)
# ------------------------------------------------------------------------------
FROM ${GPU_BASE_IMAGE} AS runtime-gpu

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    MODEL_WEIGHTS=/models/yolo11n.pt \
    CONF_THRESHOLD=0.25 \
    IOU_THRESHOLD=0.45 \
    DEVICE=cuda:0

WORKDIR /app

COPY pyproject.toml README.md requirements.txt ./
COPY src/ ./src/
COPY configs/ ./configs/

RUN pip install --no-deps . \
    && pip install "ultralytics>=8.3.0,<9" "opencv-python-headless>=4.8.0,<6" "pyyaml>=6.0,<7" "requests>=2.28.0,<3" "tqdm>=4.65.0,<5" "onnxruntime>=1.18.0,<2" \
    && groupadd --gid 10001 appuser \
    && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin appuser \
    && mkdir -p /models \
    && chown -R appuser:appuser /app /models

USER appuser

HEALTHCHECK --interval=30s --timeout=10s --start-period=10s --retries=3 \
    CMD ["road-damage-infer", "--healthcheck"]

CMD ["road-damage-infer", "--healthcheck"]

# ------------------------------------------------------------------------------
# Stage 3 (default): Minimal hardened CPU runtime (`docker build .`)
# ------------------------------------------------------------------------------
FROM python:${PYTHON_VERSION}-slim-bookworm AS runtime-cpu

ENV PATH="/opt/venv/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    MODEL_WEIGHTS=/models/yolo11n.pt \
    CONF_THRESHOLD=0.25 \
    IOU_THRESHOLD=0.45 \
    DEVICE=cpu

RUN apt-get update \
    && apt-get install --yes --no-install-recommends libglib2.0-0 libgomp1 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 appuser \
    && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin appuser

WORKDIR /app

COPY --from=builder-cpu /opt/venv /opt/venv
COPY configs/ ./configs/
COPY scripts/ ./scripts/

RUN mkdir -p /models && chown -R appuser:appuser /app /models

USER appuser

HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD ["road-damage-infer", "--healthcheck"]

CMD ["road-damage-infer", "--healthcheck"]
