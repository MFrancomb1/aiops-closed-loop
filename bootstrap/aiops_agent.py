"""Read-only tool-using AIOps investigator; all remediation requires human approval.

CloudWatch ALARM -> EventBridge -> this Lambda -> Bedrock Converse tool calls
-> validated recommendation and evidence trace in S3 -> optionally start a
human-gated CodePipeline execution. A fresh text-only model
call summarizes selected tool results; if needed, the tested fixed-evidence
investigation remains available as a fallback.
"""

import hashlib
import json
import os
import re
from datetime import datetime, timedelta, timezone
from uuid import uuid4

import boto3
from botocore.config import Config

REGION = os.environ.get("AWS_REGION", "us-east-1")
FUNCTION_NAME = os.environ["TARGET_FUNCTION"]
REPORT_BUCKET = os.environ["REPORT_BUCKET"]
MODEL_ID = os.environ["BEDROCK_MODEL_ID"]

cloudwatch = boto3.client("cloudwatch", region_name=REGION)
lam = boto3.client("lambda", region_name=REGION)
s3 = boto3.client("s3", region_name=REGION)
codepipeline = boto3.client("codepipeline", region_name=REGION)
bedrock = boto3.client(
    "bedrock-runtime",
    region_name=REGION,
    config=Config(read_timeout=120, retries={"mode": "standard", "max_attempts": 3}),
)

METRIC_STATISTICS = {
    "Throttles": "Sum",
    "Invocations": "Sum",
    "ConcurrentExecutions": "Maximum",
    "Errors": "Sum",
}

# The model can choose *which* of these read-only tools to call. It cannot
# pass arbitrary AWS function names, metric names, or API actions.
TOOL_CONFIG = {
    "tools": [
        {
            "toolSpec": {
                "name": "get_lambda_concurrency",
                "description": "Read the demo Lambda's reserved concurrency limit. Null means no function-specific reserved concurrency is set.",
                "inputSchema": {"json": {"type": "object", "properties": {}}},
            }
        },
        {
            "toolSpec": {
                "name": "get_lambda_configuration",
                "description": "Read the demo Lambda's state, last update status, memory, and timeout.",
                "inputSchema": {"json": {"type": "object", "properties": {}}},
            }
        },
        {
            "toolSpec": {
                "name": "get_lambda_metric",
                "description": "Read real CloudWatch datapoints for a named Lambda metric over the last 15 minutes.",
                "inputSchema": {
                    "json": {
                        "type": "object",
                        "properties": {
                            "metric_name": {
                                "type": "string",
                                "enum": list(METRIC_STATISTICS),
                                "description": "The metric to inspect: Throttles, Invocations, ConcurrentExecutions, or Errors.",
                            }
                        },
                        "required": ["metric_name"],
                    }
                },
            }
        },
    ]
}

SYSTEM_INSTRUCTIONS = (
    "You are a read-only AIOps investigation agent. Your job is to diagnose a real AWS Lambda "
    "throttling alarm, not to change infrastructure. Use the available AWS tools to investigate: "
    "inspect reserved concurrency, actual throttling and invocation metrics, and function status. "
    "Distinguish observed facts from hypotheses. CloudWatch data can arrive late. "
    "If evidence is insufficient, recommend null, not a speculative fix. "
    "Only propose an integer reserved_concurrent_executions between 1 and 100 when justified. "
    "Never recommend IAM changes, never say a remediation has been applied, "
    "and never attempt to change AWS resources. "
    "Finish with ONLY a JSON object containing: diagnosis (string), evidence (array of strings), "
    "recommended_reserved_concurrency (integer or null), rationale (string), "
    "verification_plan (string)."
)


def metric_evidence(name, start, end):
    if name not in METRIC_STATISTICS:
        raise ValueError("Metric not allowed")
    statistic = METRIC_STATISTICS[name]
    response = cloudwatch.get_metric_statistics(
        Namespace="AWS/Lambda",
        MetricName=name,
        Dimensions=[{"Name": "FunctionName", "Value": FUNCTION_NAME}],
        StartTime=start,
        EndTime=end,
        Period=60,
        Statistics=[statistic],
    )
    points = sorted(response.get("Datapoints", []), key=lambda p: p["Timestamp"])
    values = [p[statistic] for p in points]
    return {
        "metric": name,
        "statistic": statistic,
        "datapoints": [
            {"time": p["Timestamp"].isoformat(), "value": p[statistic]}
            for p in points
        ],
        "total_or_peak": (sum(values) if statistic == "Sum" else max(values, default=None)),
    }


def use_tool(name, args, start, end):
    """Explicit allowlist: every operation reads only the known demo Lambda."""
    if name == "get_lambda_concurrency":
        response = lam.get_function_concurrency(FunctionName=FUNCTION_NAME)
        return {"reserved_concurrency": response.get("ReservedConcurrentExecutions")}
    if name == "get_lambda_configuration":
        response = lam.get_function_configuration(FunctionName=FUNCTION_NAME)
        return {
            "state": response.get("State"),
            "last_update_status": response.get("LastUpdateStatus"),
            "memory_mb": response.get("MemorySize"),
            "timeout_seconds": response.get("Timeout"),
        }
    if name == "get_lambda_metric":
        if not isinstance(args, dict):
            raise ValueError("Tool arguments must be an object")
        return metric_evidence(args.get("metric_name"), start, end)
    raise ValueError(f"Unrecognized tool: {name}")


def extract_text(response):
    return "\n".join(
        block["text"]
        for block in response["output"]["message"]["content"]
        if "text" in block
    ).strip()


def parse_proposal(raw_text):
    text = re.sub(r"^```(?:json)?\s*", "", raw_text.strip(), flags=re.IGNORECASE)
    text = re.sub(r"\s*```$", "", text)
    try:
        proposal = json.loads(text)
    except (json.JSONDecodeError, TypeError):
        return None, "Model response is not valid JSON"
    if not isinstance(proposal, dict):
        return None, "Model response must be a JSON object"
    if not isinstance(proposal.get("diagnosis"), str):
        return None, "Missing diagnosis"
    if not isinstance(proposal.get("evidence"), list) or not all(
        isinstance(item, str) for item in proposal["evidence"]
    ):
        return None, "Evidence must be an array of strings"
    if not isinstance(proposal.get("rationale"), str) or not isinstance(
        proposal.get("verification_plan"), str
    ):
        return None, "Missing rationale or verification plan"
    value = proposal.get("recommended_reserved_concurrency")
    if value is not None and (type(value) is not int or not 1 <= value <= 100):
        return None, "Recommended concurrency must be an integer 1-100 or null"
    return proposal, None


def finalize_from_tool_evidence(event, tool_trace):
    """Use a fresh text-only Converse call to summarize the tools the AI selected.

    The new conversation has no toolUse/toolResult blocks, so it does not need
    toolConfig. This also avoids continuing the tool loop when we need JSON.
    """
    prompt = (
        "You are writing the final report for a read-only AWS Lambda AIOps agent. "
        "The agent already chose and executed the AWS investigation tools shown below. "
        "Base your conclusions ONLY on these actual tool outputs and alarm information. "
        "Distinguish observations from hypotheses; CloudWatch data may arrive late. "
        "If there is no evidence of actual throttling, set recommended_reserved_concurrency to null. "
        "Otherwise recommend an integer from 1 to 100 only if justified by evidence. "
        "Never propose IAM changes or claim any action was deployed. "
        "Respond with ONLY one valid JSON object: "
        "{\"diagnosis\": string, \"evidence\": array of strings, "
        "\"recommended_reserved_concurrency\": integer or null, "
        "\"rationale\": string, \"verification_plan\": string}. "
        "Do not use Markdown, code fences, or explanatory text outside the JSON.\n\n"
        "ALARM: " + json.dumps(event.get("detail", {}), default=str) + "\n\n"
        "AGENT TOOL RESULTS: " + json.dumps(tool_trace, default=str)
    )
    response = bedrock.converse(
        modelId=MODEL_ID,
        messages=[{"role": "user", "content": [{"text": prompt}]}],
        inferenceConfig={"maxTokens": 2700},
    )
    return extract_text(response)


def run_tool_agent(event, start, end):
    """Converse client-side tool loop; bounded to keep Lambda cost/latency predictable."""
    messages = [
        {
            "role": "user",
            "content": [{
                "text": (
                    f"Investigate the Lambda {FUNCTION_NAME} throttling alarm in {REGION}. "
                    f"Observation window: {start.isoformat()} to {end.isoformat()}. "
                    f"Alarm detail: {json.dumps(event.get('detail', {}))}. "
                    "Choose the relevant tools to check the actual AWS evidence before forming a conclusion. "
                    "Return only the requested JSON proposal."
                )
            }],
        }
    ]
    tool_trace = []
    # At most 4 model calls that may request tools, then 1 finalization call.
    for _ in range(4):
        response = bedrock.converse(
            modelId=MODEL_ID,
            system=[{"text": SYSTEM_INSTRUCTIONS}],
            messages=messages,
            toolConfig=TOOL_CONFIG,
            inferenceConfig={"maxTokens": 2700},
        )
        assistant_message = response["output"]["message"]
        tool_requests = [b["toolUse"] for b in assistant_message["content"] if "toolUse" in b]
        if not tool_requests:
            if not tool_trace:
                raise RuntimeError("Model did not request any investigation tools")
            # The AI chose investigation tools; summarize their actual results
            # using a fresh, text-only request for more reliable JSON output.
            return finalize_from_tool_evidence(event, tool_trace), tool_trace

        messages.append(assistant_message)
        tool_results = []
        for tool in tool_requests:
            if len(tool_trace) >= 10:
                raise RuntimeError("Agent exceeded 10 allowed tool calls")
            tool_name = tool["name"]
            tool_args = tool.get("input", {})
            try:
                result = use_tool(tool_name, tool_args, start, end)
                status = "success"
            except Exception as exc:
                result = {"error": f"{type(exc).__name__}: {str(exc)[:200]}"}
                status = "error"
            tool_trace.append({
                "tool": tool_name, "arguments": tool_args,
                "result": result, "status": status,
            })
            tool_results.append({
                "toolResult": {
                    "toolUseId": tool["toolUseId"],
                    "content": [{"json": result}],
                    "status": status,
                }
            })
        print(json.dumps({"agent_tool_calls": [t["tool"] for t in tool_trace]}))
        messages.append({"role": "user", "content": tool_results})

    # Bounded tool budget reached; summarize the evidence in a separate,
    # text-only request rather than inviting more tool calls.
    return finalize_from_tool_evidence(event, tool_trace), tool_trace


def collect_snapshot(start, end, reason):
    """Previous tested evidence collector, also retained for audit and fallback."""
    concurrency = lam.get_function_concurrency(FunctionName=FUNCTION_NAME)
    configuration = lam.get_function_configuration(FunctionName=FUNCTION_NAME)
    return {
        "function_name": FUNCTION_NAME,
        "region": REGION,
        "window_start_utc": start.isoformat(),
        "observed_at_utc": end.isoformat(),
        "alarm_reason": reason,
        "reserved_concurrency": concurrency.get("ReservedConcurrentExecutions"),
        "function_state": configuration.get("State"),
        "last_update_status": configuration.get("LastUpdateStatus"),
        "metrics": {name: metric_evidence(name, start, end) for name in METRIC_STATISTICS},
    }


def run_fallback(snapshot):
    """Known-working single Converse call if tool use isn't supported/finishes badly."""
    prompt = (
        SYSTEM_INSTRUCTIONS + " Analyze ONLY this collected AWS evidence; don't invent facts. "
        "Return JSON only.\n\n" + json.dumps(snapshot)
    )
    response = bedrock.converse(
        modelId=MODEL_ID,
        messages=[{"role": "user", "content": [{"text": prompt}]}],
        inferenceConfig={"maxTokens": 2700},
    )
    return extract_text(response)


def pipeline_start_rejection_reason(report):
    """Gate automatic review on the same evidence required by preparation.

    Returning a string means a report can still be saved for audit, but the
    remediation pipeline must not be started automatically.
    """
    if report.get("status") != "proposed_for_human_review":
        return "The agent did not produce a reviewable proposal"
    if report.get("investigation_mode") != "bedrock_tool_agent":
        return "Only successful Bedrock tool-agent investigations start the pipeline"
    if report.get("agent_error") is not None or report.get("parse_error") is not None:
        return "The investigation recorded an agent or proposal parsing error"
    if report.get("remediation_applied") is not False:
        return "The incident is not marked as awaiting remediation"

    evidence = report.get("aws_evidence") or {}
    if evidence.get("function_name") != FUNCTION_NAME or evidence.get("region") != REGION:
        return "The report does not match the configured Lambda and region"

    proposal = report.get("proposal") or {}
    recommended = proposal.get("recommended_reserved_concurrency")
    if type(recommended) is not int or not 1 <= recommended <= 100:
        return "No valid concurrency recommendation (integer from 1 through 100)"

    trace = report.get("agent_tool_trace") or []
    if not isinstance(trace, list):
        return "The tool evidence trace is missing or invalid"
    concurrency = next((
        entry.get("result") or {}
        for entry in trace
        if isinstance(entry, dict)
        and entry.get("status") == "success"
        and entry.get("tool") == "get_lambda_concurrency"
    ), None)
    throttles = next((
        entry.get("result") or {}
        for entry in trace
        if isinstance(entry, dict)
        and entry.get("status") == "success"
        and entry.get("tool") == "get_lambda_metric"
        and (entry.get("arguments") or {}).get("metric_name") == "Throttles"
    ), None)
    if concurrency is None or throttles is None:
        return "Missing successful concurrency or throttling tool evidence"

    previous = concurrency.get("reserved_concurrency")
    count = throttles.get("total_or_peak")
    if type(previous) is not int or previous < 0:
        return "The agent did not observe a numeric reserved concurrency"
    if type(count) not in (int, float) or count <= 0:
        return "The agent did not observe positive throttling"
    if recommended <= previous:
        return "The recommendation does not increase observed reserved concurrency"
    return None


def lambda_handler(event, context):
    detail = event.get("detail", {})
    if detail.get("alarmName") != "aiops-lambda-throttling" or detail.get("state", {}).get("value") != "ALARM":
        return {"status": "ignored", "reason": "Not the demo alarm entering ALARM"}

    now = datetime.now(timezone.utc)
    start = now - timedelta(minutes=15)
    mode = "bedrock_tool_agent"
    agent_error = None
    trace = []
    proposal = None
    parse_error = None
    raw_text = ""

    try:
        raw_text, trace = run_tool_agent(event, start, now)
        proposal, parse_error = parse_proposal(raw_text)
        if parse_error:
            print(json.dumps({"agent_invalid_json_excerpt": raw_text[:600]}))
            raise ValueError(parse_error)
    except Exception as exc:
        agent_error = f"{type(exc).__name__}: {str(exc)[:350]}"
        mode = "fallback_fixed_evidence"
        print(json.dumps({"agent_fallback_reason": agent_error}))

    # Capture complete evidence for audit regardless of which investigation path ran.
    snapshot = collect_snapshot(start, now, detail.get("state", {}).get("reason"))
    if mode == "fallback_fixed_evidence":
        try:
            raw_text = run_fallback(snapshot)
            proposal, parse_error = parse_proposal(raw_text)
        except Exception as exc:
            parse_error = f"Fallback error: {type(exc).__name__}: {str(exc)[:350]}"

    report = {
        "status": "proposed_for_human_review" if proposal else "needs_manual_review",
        "event_id": event.get("id"),
        "investigation_mode": mode,
        "agent_tool_trace": trace,
        "agent_error": agent_error,
        "aws_evidence": snapshot,
        "model_id": MODEL_ID,
        "raw_ai_response": raw_text,
        "proposal": proposal,
        "parse_error": parse_error,
        "remediation_applied": False,
    }
    key = f"aiops-reports/{now.strftime('%Y%m%dT%H%M%SZ')}-{uuid4().hex[:8]}.json"
    s3.put_object(
        Bucket=REPORT_BUCKET,
        Key=key,
        Body=json.dumps(report, indent=2).encode("utf-8"),
        ContentType="application/json",
        ServerSideEncryption="AES256",
    )
    summary = {
        "report": f"s3://{REPORT_BUCKET}/{key}",
        "status": report["status"],
        "investigation_mode": mode,
        "agent_tool_count": len(trace),
        "proposal": proposal,
    }

    # Start the separate remediation pipeline only *after* the report exists.
    # StartPipelineExecution cannot approve or deploy: CodePipeline still pauses
    # at ReviewRemediation/HumanApproval before TerraformApply.
    skip_reason = pipeline_start_rejection_reason(report)
    pipeline_name = os.environ.get("REMEDIATION_PIPELINE", "").strip()
    if skip_reason is None and not pipeline_name:
        skip_reason = "REMEDIATION_PIPELINE environment variable is missing"

    if skip_reason is not None:
        summary["pipeline_start"] = {"status": "skipped", "reason": skip_reason}
    else:
        try:
            response = codepipeline.start_pipeline_execution(
                name=pipeline_name,
                variables=[{"name": "ReportKey", "value": key}],
                # Reusing the same report key yields the same client token.
                # Full event-level deduplication can be added separately.
                clientRequestToken=hashlib.sha256(key.encode("utf-8")).hexdigest(),
            )
            summary["pipeline_start"] = {
                "status": "started",
                "pipeline": pipeline_name,
                "execution_id": response["pipelineExecutionId"],
            }
        except Exception as exc:
            # Preserve the S3 investigation report even if the pipeline fails
            # to start; the report can still be reviewed/started manually.
            summary["pipeline_start"] = {
                "status": "error",
                "pipeline": pipeline_name,
                "error": f"{type(exc).__name__}: {str(exc)[:350]}",
            }

    print(json.dumps(summary))
    return summary
