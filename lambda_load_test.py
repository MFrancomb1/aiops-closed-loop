"""Controlled load test for the AIOps demonstration Lambda.

Sends ten concurrent synchronous requests, each requesting a five-second delay.
Run: python lambda_load_test.py
"""

import json
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError

FUNCTION_NAME = "aiops-closed-loop-demo"
REGION = "us-east-1"
REQUEST_COUNT = 10
DELAY_SECONDS = 5

client = boto3.client(
    "lambda",
    region_name=REGION,
    config=Config(retries={"total_max_attempts": 1}, read_timeout=30),
)


def invoke_once(_):
    try:
        response = client.invoke(
            FunctionName=FUNCTION_NAME,
            InvocationType="RequestResponse",
            Payload=json.dumps({"delay_seconds": DELAY_SECONDS}).encode("utf-8"),
        )
        if response.get("FunctionError"):
            return "function_error"
        return "success" if response.get("StatusCode") == 200 else "other_error"
    except ClientError as error:
        if error.response.get("Error", {}).get("Code") == "TooManyRequestsException":
            return "throttled"
        print("AWS error:", error.response.get("Error", {}).get("Message", str(error)))
        return "other_error"
    except BotoCoreError as error:
        print("AWS client error:", str(error))
        return "other_error"


if __name__ == "__main__":
    print(f"Invoking {FUNCTION_NAME} {REQUEST_COUNT} times concurrently...")
    with ThreadPoolExecutor(max_workers=REQUEST_COUNT) as executor:
        counts = Counter(executor.map(invoke_once, range(REQUEST_COUNT)))
    print(dict(counts))
