FROM python:3.13-slim

WORKDIR /app

COPY requirements.txt .

RUN pip install --no-cache-dir -r requirements.txt

COPY app.py gunicorn_metrics.py ./

RUN useradd --create-home appuser
USER appuser

EXPOSE 8080

# Create a fresh, appuser-owned directory before starting the Gunicorn master.
CMD ["sh", "-c", "PROMETHEUS_MULTIPROC_DIR=$(mktemp -d) || exit 1; export PROMETHEUS_MULTIPROC_DIR; exec \"$@\"", "--", "gunicorn", "--config", "gunicorn_metrics.py", "--bind", "0.0.0.0:8080", "--workers", "2", "--access-logfile", "-", "--error-logfile", "-", "app:app"]
