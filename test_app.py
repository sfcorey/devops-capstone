import os
import subprocess
import sys
import unittest
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

from flask import Flask
from prometheus_client import CONTENT_TYPE_LATEST
from prometheus_client.parser import text_string_to_metric_families

from app import app, record_request_metrics, start_request_timer
from gunicorn_metrics import child_exit
from start_gunicorn import main as start_gunicorn


def metric_samples(text):
    return {
        (sample.name, frozenset(sample.labels.items())): sample.value
        for family in text_string_to_metric_families(text)
        for sample in family.samples
    }


def sample_key(name, **labels):
    return name, frozenset(labels.items())


class TestApplication(unittest.TestCase):

    def setUp(self):
        self.client = app.test_client()

    def test_launcher_sets_metrics_directory_before_exec(self):
        def check_exec(executable, arguments):
            self.assertEqual(os.environ["PROMETHEUS_MULTIPROC_DIR"], "/tmp/prometheus-fresh")
            self.assertEqual(executable, sys.executable)
            self.assertEqual(arguments, [sys.executable, "-m", "gunicorn", "--workers", "2", "app:app"])

        with (
            patch.dict(os.environ, {"PROMETHEUS_MULTIPROC_DIR": "/tmp/old"}),
            patch.object(sys, "argv", ["start_gunicorn.py", "--workers", "2", "app:app"]),
            patch("start_gunicorn.tempfile.mkdtemp", return_value="/tmp/prometheus-fresh") as make_dir,
            patch("start_gunicorn.os.execv", side_effect=check_exec) as replace_process,
        ):
            start_gunicorn()

        make_dir.assert_called_once_with(prefix="prometheus-")
        replace_process.assert_called_once()

    def test_home(self):
        response = self.client.get("/")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.get_json()["message"],
            "Hello World from DevOps Capstone!"
        )

    def test_health(self):
        response = self.client.get("/health")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.get_json()["status"], "healthy")

    def test_version(self):
        response = self.client.get("/version")
        self.assertEqual(response.status_code, 200)
        self.assertIn("version", response.get_json())

    def scrape(self):
        response = self.client.get("/metrics")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.content_type, CONTENT_TYPE_LATEST)
        return metric_samples(response.get_data(as_text=True))

    def test_metrics_include_request_counters_and_duration(self):
        before = self.scrape()
        self.client.get("/version?detail=1")
        self.client.head("/version")
        after = self.scrape()

        for method in ("GET", "HEAD"):
            labels = {"method": method, "route": "/version"}
            counter = sample_key("http_requests_total", status="200", **labels)
            count = sample_key("http_request_duration_seconds_count", **labels)
            bucket = sample_key("http_request_duration_seconds_bucket", le="+Inf", **labels)
            for key in (counter, count, bucket):
                self.assertEqual(after[key] - before.get(key, 0), 1)

    def test_unmatched_requests_share_a_single_route_label(self):
        before = self.scrape()
        self.assertEqual(self.client.get("/missing/123").status_code, 404)
        self.assertEqual(self.client.get("/missing/456").status_code, 404)
        self.assertEqual(self.client.open("/missing/789", method="CUSTOM").status_code, 404)
        after = self.scrape()

        for method, expected in (("GET", 2), ("OTHER", 1)):
            counter = sample_key(
                "http_requests_total", method=method, route="unmatched", status="404"
            )
            self.assertEqual(after[counter] - before.get(counter, 0), expected)

        self.assertFalse(
            any(dict(labels).get("route", "").startswith("/missing") for _, labels in after)
        )

    def test_parameterized_routes_use_the_flask_rule(self):
        routed_app = Flask(__name__)
        routed_app.before_request(start_request_timer)
        routed_app.after_request(record_request_metrics)

        @routed_app.get("/items/<int:item_id>")
        def item(item_id):
            return str(item_id)

        before = self.scrape()
        client = routed_app.test_client()
        for item_id in (123, 456):
            self.assertEqual(client.get(f"/items/{item_id}").status_code, 200)
        after = self.scrape()
        key = sample_key(
            "http_requests_total", method="GET", route="/items/<int:item_id>", status="200"
        )
        self.assertEqual(after[key] - before.get(key, 0), 2)

    def test_health_and_metrics_are_not_instrumented(self):
        before = self.scrape()
        self.client.get("/health")
        self.client.get("/metrics")
        self.client.post("/health")
        self.client.post("/metrics")
        self.assertEqual(self.scrape(), before)

    def test_multiprocess_scrape_aggregates_two_processes(self):
        request_command = "from app import app; app.test_client().get('/')"
        scrape_command = (
            "from app import app; "
            "print(app.test_client().get('/metrics').get_data(as_text=True))"
        )
        with TemporaryDirectory() as directory:
            env = {**os.environ, "PROMETHEUS_MULTIPROC_DIR": directory}
            for _ in range(2):
                subprocess.run(
                    [sys.executable, "-c", request_command], env=env, check=True, timeout=15
                )
            scrape = subprocess.run(
                [sys.executable, "-c", scrape_command],
                env=env,
                check=True,
                capture_output=True,
                text=True,
                timeout=15,
            )
        samples = metric_samples(scrape.stdout)
        labels = {"method": "GET", "route": "/"}
        self.assertEqual(samples[sample_key("http_requests_total", status="200", **labels)], 2)
        self.assertEqual(samples[sample_key("http_request_duration_seconds_count", **labels)], 2)

    def test_gunicorn_marks_exited_worker_dead(self):
        with patch("gunicorn_metrics.multiprocess.mark_process_dead") as mark_process_dead:
            child_exit(None, SimpleNamespace(pid=1234))
        mark_process_dead.assert_called_once_with(1234)


if __name__ == "__main__":
    unittest.main()
