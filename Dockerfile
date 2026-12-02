# syntax=docker/dockerfile:1

# Dependency layer. Application code is copied only in the final stage so a
# source change does not reinstall packages.
FROM python:3.12-slim AS deps
WORKDIR /build
COPY app/requirements.txt .
# pip does not create the prefix directory when the requirements file
# installs nothing. Keep the directory so the runtime stage can copy it.
RUN mkdir -p /install \
    && pip install --no-cache-dir --prefix=/install -r requirements.txt

FROM python:3.12-slim AS runtime
RUN groupadd --gid 10001 app \
    && useradd --uid 10001 --gid 10001 --create-home --shell /usr/sbin/nologin app
WORKDIR /app
COPY --from=deps /install /usr/local
COPY --chown=10001:10001 app/server.py /app/server.py
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION} \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8080
USER 10001:10001
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health')"]
CMD ["python", "-u", "server.py"]
