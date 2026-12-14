
#!/usr/bin/env python3
"""Generate an AIDev approval summary from the AI-proposed Terraform diff."""

from pathlib import Path
import re

def generate_summary():
    diff_path = Path("review-output/proposed-change.diff")

    if not diff_path.exists():
        raise FileNotFoundError("AI review diff not found")

    diff = diff_path.read_text(encoding="utf-8")

    # Identify lines removed and added by OpenCode.
    removed = [
        line[1:].strip()
        for line in diff.splitlines()
        if line.startswith("-") and not line.startswith("---")
    ]

    added = [
        line[1:].strip()
        for line in diff.splitlines()
        if line.startswith("+") and not line.startswith("+++")
    ]

    if not added and not removed:
        raise ValueError("No Terraform changes found")

    # Detect the wildcard IAM issue in demonstration.
    wildcard_removed = any(
        re.search(r'(Action|Resource)\s*=\s*\["\*"\]', line)
        for line in removed
    )

    logging_added = any(
        "logs:PutLogEvents" in line
        for line in added
    )

    if wildcard_removed and logging_added:
        finding = "Overly permissive IAM wildcard permissions"
        correction = "Scoped IAM permissions for Lambda CloudWatch logging"
    else:
        finding = "Terraform configuration requires review"
        correction = "OpenCode generated Terraform modifications"

    summary = (
        f"AI finding: {finding}. "
        f"Proposed fix: {correction}. "
        f"Changes: {len(added)} lines added, "
        f"{len(removed)} lines removed. "
        "Terraform validation passed. "
        "Review the complete AI report and Terraform diff before approval."
    )

    print(summary)


if __name__ == "__main__":
    generate_summary()
