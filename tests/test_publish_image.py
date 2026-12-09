"""Exercise the actual GitHub Actions publish block without contacting GHCR."""

import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from textwrap import dedent
import unittest


WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml"
PUBLISH = dedent(WORKFLOW.read_text().split(
    "      - name: Publish to GHCR and report the registry digest\n", 1
)[1].split("        run: |\n", 1)[1])
SHA = "a" * 40
IMAGE_ID = "sha256:" + "b" * 64
DIGEST = "sha256:" + "c" * 64
TAG = f"ghcr.io/owner/repo:{SHA}"


class TestPublishImage(unittest.TestCase):
    def publish(self, response="", inspect_status=1, login_status=0, push_status=0,
                push_output=None):
        mock_docker = r"""
docker() {
  printf '%s\n' "$*" >> "$RUNNER_TEMP/calls.log"
  case "$1 $2" in
    'login ghcr.io')
      cat >/dev/null
      return "$MOCK_LOGIN_STATUS"
      ;;
    'manifest inspect')
      printf '%s\n' "$MOCK_RESPONSE" >&2
      return "$MOCK_INSPECT_STATUS"
      ;;
    'image tag') return 0 ;;
    push*) printf '%s\n' "$MOCK_PUSH_OUTPUT"; return "$MOCK_PUSH_STATUS" ;;
    *) return 99 ;;
  esac
}
"""
        with TemporaryDirectory() as directory:
            root = Path(directory)
            summary = root / "summary"
            result = subprocess.run(
                ["bash", "-e", "-o", "pipefail"],
                input=mock_docker + PUBLISH,
                text=True, capture_output=True, timeout=15,
                env={**os.environ, "RUNNER_TEMP": directory, "GITHUB_STEP_SUMMARY": str(summary),
                     "GITHUB_REPOSITORY": "Owner/Repo", "GITHUB_SHA": SHA, "IMAGE_ID": IMAGE_ID,
                     "GHCR_TOKEN": "test-token", "GITHUB_ACTOR": "test-user",
                     "MOCK_RESPONSE": response, "MOCK_INSPECT_STATUS": str(inspect_status),
                     "MOCK_LOGIN_STATUS": str(login_status), "MOCK_PUSH_STATUS": str(push_status),
                     "MOCK_PUSH_OUTPUT": push_output if push_output is not None else
                     f"{SHA}: digest: {DIGEST} size: 123"},
            )
            calls = (root / "calls.log").read_text().splitlines()
            return result, calls, summary.read_text() if summary.exists() else ""

    def test_explicit_missing_tag_pushes_only_validated_image_and_reports_digest(self):
        for response in ("manifest unknown", f"no such manifest: {TAG}"):
            with self.subTest(response=response):
                result, calls, summary = self.publish(response)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls[1:], [f"manifest inspect {TAG}", f"image tag {IMAGE_ID} {TAG}", f"push {TAG}"])
                self.assertIn(f"ghcr.io/owner/repo@{DIGEST}", summary)

    def test_existing_tag_refuses_overwrite_even_if_output_contains_missing_text(self):
        result, calls, summary = self.publish("manifest unknown", inspect_status=0)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already exists", result.stdout)
        self.assertEqual(len(calls), 2)
        self.assertEqual(summary, "")

    def test_unexpected_registry_errors_fail_closed(self):
        for response in ("unauthorized: authentication required", "denied: permission denied",
                         "dial tcp: connection timed out", "429 Too Many Requests", "unexpected EOF",
                         "manifest unknown\n429 Too Many Requests", "name unknown", ""):
            with self.subTest(response=response):
                result, calls, summary = self.publish(response)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(len(calls), 2)
                self.assertEqual(summary, "")

    def test_login_failure_stops_before_manifest_inspection(self):
        result, calls, summary = self.publish("manifest unknown", login_status=1)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(calls), 1)
        self.assertEqual(summary, "")

    def test_failed_push_or_missing_digest_does_not_report_success(self):
        for options in ({"push_status": 1}, {"push_output": "missing digest"}):
            with self.subTest(options=options):
                result, calls, summary = self.publish("manifest unknown", **options)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"push {TAG}", calls)
                self.assertEqual(summary, "")


if __name__ == "__main__":
    unittest.main()
