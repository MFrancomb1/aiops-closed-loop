#!/usr/bin/env python3
"""Prepare a human-reviewable Terraform artifact from a scoped AIOps report.

This program does not call AWS or apply Terraform. CodeBuild first downloads the
specified immutable S3 report; this program validates it and writes a .tfvars.
"""

import argparse
import hashlib
import json
import os
import re
from pathlib import Path

APP_NAME = "aiops-closed-loop-demo"
ALARM_NAME = "aiops-lambda-throttling"


def reject(message):
    raise SystemExit(f"REMEDIATION REJECTED: {message}")


def get_successful_tool(trace, name, metric_name=None):
    for entry in trace:
        if not isinstance(entry, dict):
            continue
        if entry.get("tool") != name or entry.get("status") != "success":
            continue
        if metric_name and (entry.get("arguments") or {}).get("metric_name") != metric_name:
            continue
        return entry.get("result") or {}
    return None


def prepare(report_path, report_key):
    if not re.fullmatch(r"aiops-reports/[A-Za-z0-9._-]+\.json", report_key):
        reject("ReportKey must name one JSON file under aiops-reports/")

    raw = report_path.read_bytes()
    try:
        report = json.loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        reject(f"Invalid JSON report: {exc}")
    if not isinstance(report, dict):
        reject("Report root must be an object")
    if report.get("status") != "proposed_for_human_review":
        reject("Report is not awaiting human review")
    if report.get("remediation_applied") is not False:
        reject("Report does not explicitly say remediation_applied=false")
    if report.get("investigation_mode") != "bedrock_tool_agent":
        reject("This pipeline requires a successful Bedrock tool-agent investigation")
    if report.get("agent_error") is not None or report.get("parse_error") is not None:
        reject("Agent investigation or proposal parsing recorded an error")

    for name in ("function_name", "lambda_function_name", "target_function"):
        if name in report and report[name] != APP_NAME:
            reject(f"Unexpected target in report field {name}")
    if "alarm_name" in report and report["alarm_name"] != ALARM_NAME:
        reject("Report describes the wrong CloudWatch alarm")

    proposal = report.get("proposal") or {}
    recommendation = proposal.get("recommended_reserved_concurrency")
    if type(recommendation) is not int or not 1 <= recommendation <= 100:
        reject("AI recommendation must be an integer from 1 to 100")
    for field in ("diagnosis", "rationale", "verification_plan"):
        if not isinstance(proposal.get(field), str) or not proposal[field].strip():
            reject(f"Missing {field} in agent recommendation")

    trace = report.get("agent_tool_trace") or []
    if not isinstance(trace, list):
        reject("Invalid tool trace")
    concurrency = get_successful_tool(trace, "get_lambda_concurrency")
    throttles = get_successful_tool(trace, "get_lambda_metric", "Throttles")
    if concurrency is None or throttles is None:
        reject("Missing successful concurrency and throttling tool evidence")
    old_value = concurrency.get("reserved_concurrency")
    if type(old_value) is not int or not old_value >= 0:
        reject("Missing numeric observed reserved concurrency")
    count = throttles.get("total_or_peak")
    if type(count) not in (int, float) or count <= 0:
        reject("Missing positive observed Lambda throttling")

    baseline_path = Path("app/main.tf")
    if not baseline_path.is_file():
        reject("Missing application Terraform baseline")
    baseline = baseline_path.read_text(encoding="utf-8")
    if not re.search(r"reserved_concurrent_executions\s*=\s*var\.lambda_reserved_concurrency", baseline):
        reject("Baseline Lambda is not configured to use the concurrency variable")
    # Fail closed on the two broad IAM policy patterns we deliberately used in develop.
    if re.search(r'\b(?:Action|Resource)\s*=\s*\[\s*"\*"\s*\]', baseline):
        reject("Unrestricted IAM wildcard found in the baseline")
    if not all(s in baseline for s in ("logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents", "aws_cloudwatch_log_group.lambda.arn")):
        reject("Expected least-privilege CloudWatch logging policy is missing")
    for filename in ("app/backend.tf", "app/lambda_function.py", "app/.terraform.lock.hcl"):
        if not Path(filename).is_file():
            reject(f"Required application source missing: {filename}")

    tfvars_path = Path("app/aiops.auto.tfvars")
    if tfvars_path.exists():
        existing = tfvars_path.read_text(encoding="utf-8")
        if not re.fullmatch(r"\s*lambda_reserved_concurrency\s*=\s*(?:-1|[1-9][0-9]*)\s*", existing):
            reject("Existing concurrency tfvars contains unexpected content")

    tfvars_path.write_text(f"lambda_reserved_concurrency = {recommendation}\n", encoding="utf-8")

    summary = {
        "report_s3_key": report_key,
        "report_sha256": hashlib.sha256(raw).hexdigest(),
        "source_revision": os.getenv("CODEBUILD_RESOLVED_SOURCE_VERSION", "local-validation"),
        "target_function": APP_NAME,
        "old_reserved_concurrency_observed_by_agent": old_value,
        "throttles_observed_by_agent": count,
        "recommended_reserved_concurrency": recommendation,
        "diagnosis": proposal["diagnosis"],
        "rationale": proposal["rationale"],
        "verification_plan": proposal["verification_plan"],
        "generated_file": str(tfvars_path),
        "approved_and_applied": False,
    }
    Path("remediation-review.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    Path("remediation-review.md").write_text(
        "# AIOps Remediation: Human Approval Required\n\n"
        f"- Lambda: `{APP_NAME}`\n"
        f"- Report key: `{report_key}`\n"
        f"- Source revision: `{summary['source_revision']}`\n"
        f"- Report SHA-256: `{summary['report_sha256']}`\n"
        f"- Observed reserved concurrency: **{old_value}**\n"
        f"- Observed throttled requests: **{count:g}**\n"
        f"- Proposed reserved concurrency: **{recommendation}**\n\n"
        "## Generated Terraform change\n\n"
        "```hcl\n"
        f"lambda_reserved_concurrency = {recommendation}\n"
        "```\n\n"
        "## AI diagnosis\n\n"
        f"{proposal['diagnosis']}\n\n"
        "## AI rationale\n\n"
        f"{proposal['rationale']}\n\n"
        "## Suggested verification\n\n"
        f"{proposal['verification_plan']}\n\n"
        "**No infrastructure has been changed by preparation.**\n",
        encoding="utf-8",
    )
    print(Path("remediation-review.md").read_text(encoding="utf-8"))
    print("REMEDIATION PREPARED: pending explicit human approval")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--report-key", required=True)
    args = parser.parse_args()
    prepare(args.report, args.report_key)
