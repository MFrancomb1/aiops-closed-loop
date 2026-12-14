import json
import logging
import time

logger = logging.getLogger()
logger.setLevel(logging.INFO)

def lambda_handler(event, context):
    delay = float((event or {}).get("delay_seconds", 0))
    delay = max(0, min(delay, 5))

    time.sleep(delay)

    logger.info("Lambda request processed successfully")

    return {
        "statusCode": 200,
        "body": json.dumps({
            "message": "Lambda is healthy",
            "delay_seconds": delay
        })
    }