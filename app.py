import os
from time import perf_counter

from flask import Flask, Response, g, jsonify, request
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    CollectorRegistry,
    Counter,
    Histogram,
    generate_latest,
    multiprocess,
)

app = Flask(__name__)
registry = CollectorRegistry()
http_requests = Counter(
    "http_requests_total",
    "Completed HTTP requests.",
    ("method", "route", "status"),
    registry=registry,
)
http_request_duration = Histogram(
    "http_request_duration_seconds",
    "Time spent handling HTTP requests in seconds.",
    ("method", "route"),
    registry=registry,
)
standard_methods = frozenset(
    {"GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH"}
)


@app.before_request
def start_request_timer():
    if request.path not in {"/metrics", "/health"}:
        g.request_started_at = perf_counter()


@app.after_request
def record_request_metrics(response):
    started_at = g.pop("request_started_at", None)
    if started_at is not None:
        duration = perf_counter() - started_at
        route = request.url_rule.rule if request.url_rule else "unmatched"
        method = request.method if request.method in standard_methods else "OTHER"
        http_requests.labels(method, route, str(response.status_code)).inc()
        http_request_duration.labels(method, route).observe(duration)
    return response


@app.route("/metrics")
def metrics():
    scrape_registry = registry
    if "PROMETHEUS_MULTIPROC_DIR" in os.environ:
        scrape_registry = CollectorRegistry()
        multiprocess.MultiProcessCollector(scrape_registry)
    return Response(generate_latest(scrape_registry), content_type=CONTENT_TYPE_LATEST)


@app.route("/")
def home():
    return jsonify(message="Hello World from DevOps Capstone!")


@app.route("/health")
def health():
    return jsonify(status="healthy")


@app.route("/version")
def version():
    return jsonify(version=os.getenv("APP_VERSION", "1.0.0"))


if __name__ == "__main__":
    app.run(host="127.0.0.1", port=8080)
