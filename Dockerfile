FROM gcr.io/distroless/python3-debian13:nonroot@sha256:a776eb5b6be753e3b29c1c45ddb7c4f1c1f813c35089f9598686d2b3b2e984ec AS distroless

FROM python:3.13-slim-trixie@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 AS builder

WORKDIR /build
COPY requirements.lock .
RUN python -m pip install --no-cache-dir --no-compile --ignore-installed --only-binary=:all: \
    --require-hashes --prefix /opt/build-deps -r requirements.lock

COPY security/debian-glibc.json security/assemble-glibc.py ./
RUN --mount=from=distroless,target=/base,ro \
    python assemble-glibc.py debian-glibc.json /base /glibc-root

FROM distroless
COPY --from=builder /glibc-root/ /

WORKDIR /app
ENV PYTHONPATH=/opt/python \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# Preserve wheel metadata for Trivy and omit builder-specific console scripts.
COPY --from=builder /opt/build-deps/lib/python3.13/site-packages/ /opt/python/
COPY app.py gunicorn_metrics.py start_gunicorn.py ./

USER 1000:1000
# Check the native wheel and application imports against the actual runtime ABI.
RUN ["/usr/bin/python3.13", "-c", "import importlib.util, os, sys; from markupsafe import _speedups; import app, gunicorn.app.wsgiapp; assert sys.version_info[:2] == (3, 13) and os.getuid() == os.getgid() == 1000; assert all(importlib.util.find_spec(name) is None for name in ('pip', 'setuptools', 'wheel'))"]

EXPOSE 8080
ENTRYPOINT ["/usr/bin/python3.13", "/app/start_gunicorn.py"]
CMD ["--config", "gunicorn_metrics.py", "--bind", "0.0.0.0:8080", "--workers", "2", "--access-logfile", "-", "--error-logfile", "-", "app:app"]
