#!/usr/bin/env bash
set -euo pipefail

reports=$1

bandit_status=0
if jq -e '
  (.errors | type == "array" and length == 0)
  and (.results | type == "array")
  and all(.results[]; .issue_severity == "LOW" or .issue_severity == "MEDIUM" or .issue_severity == "HIGH")
' "$reports/bandit.json" >/dev/null; then
  jq -c '.results[] | {test_id, issue_severity, issue_confidence, filename, line_number, issue_text}' "$reports/bandit.json"
  jq -e 'all(.results[]; .issue_severity != "HIGH")' "$reports/bandit.json" >/dev/null ||
    { echo '::error::Bandit reported HIGH severity findings.'; bandit_status=1; }
else
  echo '::error::Bandit report is missing, malformed, or contains scan errors.'
  bandit_status=1
fi

if [[ "$IMAGE_REQUIRED" == false ]]; then
  python .github/scripts/vulnerability-policy.py --validate-record
  exit "$bandit_status"
fi
[[ "$IMAGE_REQUIRED" == true && "$IMAGE_ID" =~ ^sha256:[a-f0-9]{64}$ ]]

jq -e --arg image_id "$IMAGE_ID" --arg glibc "$(jq -er .version security/debian-glibc.json)" '
  .Metadata.ImageID == $image_id
  and (.Results | type == "array")
  and any(.Results[]; .Class == "os-pkgs")
  and any(.Results[]; .Class == "lang-pkgs" and .Type == "python-pkg")
  and any(.Results[] | select(.Class == "os-pkgs") | .Packages[]; .ID == ("libc6@" + $glibc))
  and any(.Results[] | select(.Class == "os-pkgs") | .Packages[]; .ID == ("libc-bin@" + $glibc))
  and all(.Results[]; .Vulnerabilities == null or (.Vulnerabilities | type == "array"))
' "$reports/trivy.json" >/dev/null
jq -e '
  .bomFormat == "CycloneDX" and (.components | type == "array" and length > 0)
' "$reports/sbom.cdx.json" >/dev/null

cp security/dispositions.json "$reports/dispositions.json"
python .github/scripts/vulnerability-policy.py "$reports"
exit "$bandit_status"
