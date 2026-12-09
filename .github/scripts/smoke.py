"""Check the running image over loopback inside the smoke container."""

import json
import time
from urllib.error import URLError
from urllib.request import ProxyHandler, build_opener

from prometheus_client.parser import text_string_to_metric_families


opener = build_opener(ProxyHandler({}))


def fetch(path):
    with opener.open(f"http://127.0.0.1:8080{path}", timeout=3) as response:
        if response.status != 200 or response.geturl() != f"http://127.0.0.1:8080{path}":
            raise RuntimeError(f"Unexpected HTTP response for {path}: {response.status}")
        return response.headers.get_content_type(), response.read().decode()


def check_json(path, expected):
    content_type, body = fetch(path)
    if content_type != "application/json" or json.loads(body) != expected:
        raise RuntimeError(f"Unexpected response content for {path}: {body!r}")
    print(f"HTTP 200 and expected JSON at {path}")


deadline = time.monotonic() + 45
while True:
    try:
        fetch("/health")
        break
    except (URLError, TimeoutError):
        if time.monotonic() >= deadline:
            raise
        time.sleep(1)

check_json("/", {"message": "Hello World from DevOps Capstone!"})
check_json("/health", {"status": "healthy"})
check_json("/version", {"version": "1.0.0"})

content_type, metrics = fetch("/metrics")
samples = [sample for family in text_string_to_metric_families(metrics) for sample in family.samples]
for metric, labels in (
    ("http_requests_total", {"method": "GET", "route": "/", "status": "200"}),
    ("http_request_duration_seconds_count", {"method": "GET", "route": "/"}),
):
    if content_type != "text/plain" or not any(
        sample.name == metric and sample.labels == labels and sample.value >= 1 for sample in samples
    ):
        raise RuntimeError(f"Missing expected Prometheus sample: {metric}")
print("HTTP 200 and expected Prometheus samples at internal /metrics")
