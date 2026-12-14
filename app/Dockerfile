# syntax=docker/dockerfile:1
ARG PYTHON_IMAGE=python:3.14-slim

# ---- build: install runtime deps into an isolated virtualenv ---------------
FROM ${PYTHON_IMAGE} AS build
ENV PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
RUN python -m venv /opt/venv
ENV PATH=/opt/venv/bin:$PATH
COPY requirements.txt .
RUN pip install -r requirements.txt

# Same venv without pip, for the runtime image: nothing installs at runtime,
# and an unused pip is only extra CVE surface for the image scan.
FROM build AS venv-runtime
RUN pip uninstall -y pip

# ---- test: unit tests, run by CI with `docker build --target test` ---------
FROM build AS test
COPY requirements-dev.txt .
RUN pip install -r requirements-dev.txt
WORKDIR /src
COPY . .
RUN python -m pytest -q -p no:cacheprovider tests

# ---- runtime: slim image, no build tooling, non-root -----------------------
FROM ${PYTHON_IMAGE} AS runtime
ARG APP_VERSION=dev
ENV PATH=/opt/venv/bin:$PATH \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    APP_VERSION=${APP_VERSION} \
    PORT=8000

# Numeric UID/GID so Kubernetes runAsNonRoot can verify it without /etc/passwd.
# The base image's own pip is removed too: unused at runtime, and its vendored
# setuptools was the only fixable HIGH CVE Trivy found in this image.
RUN groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --no-create-home --shell /usr/sbin/nologin app \
 && python -m pip uninstall -y pip

COPY --from=venv-runtime /opt/venv /opt/venv
WORKDIR /app
COPY main.py gunicorn.conf.py ./

USER 10001:10001
EXPOSE 8000 8081
HEALTHCHECK NONE
CMD ["gunicorn", "--config", "gunicorn.conf.py", "main:app"]
