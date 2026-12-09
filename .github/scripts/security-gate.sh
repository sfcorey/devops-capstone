#!/usr/bin/env bash
set -euo pipefail

reports=$1

jq -e '
  (.errors | type == "array" and length == 0)
  and (.results | type == "array")
  and all(.results[]; .issue_severity == "LOW" or .issue_severity == "MEDIUM" or .issue_severity == "HIGH")
' "$reports/bandit.json" >/dev/null
jq -c '.results[] | {test_id, issue_severity, issue_confidence, filename, line_number, issue_text}' "$reports/bandit.json"
jq -e 'all(.results[]; .issue_severity != "HIGH")' "$reports/bandit.json" >/dev/null ||
  { echo '::error::Bandit reported HIGH severity findings.'; exit 1; }

if [[ "$IMAGE_REQUIRED" == false ]]; then
  exit 0
fi
[[ "$IMAGE_REQUIRED" == true && "$IMAGE_ID" =~ ^sha256:[a-f0-9]{64}$ ]]

jq -e --arg image_id "$IMAGE_ID" '
  .Metadata.ImageID == $image_id
  and (.Results | type == "array")
  and any(.Results[]; .Class == "os-pkgs")
  and any(.Results[]; .Class == "lang-pkgs" and .Type == "python-pkg")
  and all(.Results[]; .Vulnerabilities == null or (.Vulnerabilities | type == "array"))
' "$reports/trivy.json" >/dev/null
jq -e '
  .bomFormat == "CycloneDX" and (.components | type == "array" and length > 0)
' "$reports/sbom.cdx.json" >/dev/null

jq -c '
  .Results[].Vulnerabilities[]?
  | select(.Severity == "HIGH" or .Severity == "CRITICAL")
  | {VulnerabilityID, Severity, PkgName, InstalledVersion, FixedVersion}
' "$reports/trivy.json"
jq -e '
  all(.Results[].Vulnerabilities[]?;
    .Severity == "UNKNOWN" or .Severity == "LOW" or .Severity == "MEDIUM")
' "$reports/trivy.json" >/dev/null ||
  { echo '::error::Trivy reported HIGH, CRITICAL, or unrecognized severity findings.'; exit 1; }
