"""
lambda_handler.py
AWS Lambda function — receives FindMy location records from the Mac poller
and stores them in DynamoDB with full metadata.

Deploy this as a Lambda function with:
  - Runtime: Python 3.12
  - Handler: lambda_handler.handler
  - Environment variable: DYNAMODB_TABLE (set by deploy.sh)
  - IAM role with DynamoDB write access
"""

import json
import logging
import os
import time
import uuid

import boto3
from boto3.dynamodb.conditions import Key
from decimal import Decimal

log = logging.getLogger()
log.setLevel(logging.INFO)

TABLE_NAME = os.environ["DYNAMODB_TABLE"]
dynamodb   = boto3.resource("dynamodb")
table      = dynamodb.Table(TABLE_NAME)


def float_to_decimal(obj):
    """DynamoDB doesn't accept float — convert to Decimal recursively."""
    if isinstance(obj, float):
        return Decimal(str(obj))
    if isinstance(obj, dict):
        return {k: float_to_decimal(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [float_to_decimal(i) for i in obj]
    return obj


def handler(event, context):
    """
    Expects POST body:
    {
      "records": [
        {
          "latitude":       float,
          "longitude":      float,
          "confidence":     int,
          "status":         int,
          "timestamp_unix": float,
          "timestamp_iso":  str,
          "timestamp_raw":  int,
          "status_code":    int,
          "payload_length": int,
          "device_name":    str,
          "adv_key_hex":    str,
          "poll_time":      str,
          "raw_payload_b64": str,
          ... any other fields ...
        }
      ]
    }
    """
    try:
        # Parse body (API Gateway wraps it)
        if isinstance(event.get("body"), str):
            body = json.loads(event["body"])
        else:
            body = event.get("body", event)

        records = body.get("records", [])
        if not records:
            return _resp(400, {"error": "No records provided"})

        stored      = 0
        skipped     = 0
        stored_ids  = []

        for record in records:
            try:
                # Primary key: device_name + timestamp_unix (deduplicates replayed reports)
                device_name   = record.get("device_name", "unknown")
                timestamp_unix = record.get("timestamp_unix", time.time())

                # Sort key for easy time-range queries
                sort_key = f"{timestamp_unix:.3f}"

                # Unique record ID
                record_id = str(uuid.uuid4())

                item = {
                    # Keys
                    "device_name":    device_name,
                    "sort_key":       sort_key,          # "timestamp_unix" as string for range queries
                    "record_id":      record_id,
                    "ingested_at":    Decimal(str(time.time())),

                    # Location
                    "latitude":       Decimal(str(record.get("latitude", 0))),
                    "longitude":      Decimal(str(record.get("longitude", 0))),
                    "confidence":     int(record.get("confidence", 0)),
                    "status":         record.get("status"),

                    # Timing
                    "timestamp_unix": Decimal(str(timestamp_unix)),
                    "timestamp_iso":  record.get("timestamp_iso", ""),
                    "timestamp_raw":  record.get("timestamp_raw"),
                    "poll_time":      record.get("poll_time", ""),

                    # Device identity
                    "adv_key_hex":    record.get("adv_key_hex", ""),

                    # Apple metadata
                    "status_code":    record.get("status_code"),
                    "payload_length": record.get("payload_length"),
                    "decrypted_length": record.get("decrypted_length"),
                    "description":    record.get("description", ""),

                    # Raw payload stored for future re-decryption / analysis
                    "raw_payload_b64": record.get("raw_payload_b64", ""),

                    # Source network — "apple_findmy" or "google_fmdn"
                    "source": record.get("source", "apple_findmy"),

                    # TTL: keep records for 1 year (optional — remove if you want forever)
                    "ttl": int(time.time()) + (365 * 24 * 3600),
                }

                # Use condition expression to avoid overwriting identical reports
                table.put_item(
                    Item=item,
                    ConditionExpression="attribute_not_exists(device_name) AND attribute_not_exists(sort_key)",
                )
                stored += 1
                stored_ids.append(record_id)
                log.info(
                    f"Stored: {device_name} @ {record.get('timestamp_iso')} "
                    f"lat={record.get('latitude')} lon={record.get('longitude')} "
                    f"conf={record.get('confidence')}"
                )

            except dynamodb.meta.client.exceptions.ConditionalCheckFailedException:
                # Duplicate — already stored this exact report
                skipped += 1
                log.debug(f"Skipped duplicate report for {record.get('device_name')} @ {record.get('timestamp_iso')}")

            except Exception as e:
                log.error(f"Error storing record: {e} — record: {record}")
                skipped += 1

        return _resp(200, {
            "stored":  stored,
            "skipped": skipped,
            "ids":     stored_ids,
        })

    except Exception as e:
        log.error(f"Handler error: {e}")
        return _resp(500, {"error": str(e)})


def _resp(status: int, body: dict) -> dict:
    return {
        "statusCode": status,
        "headers": {
            "Content-Type":                "application/json",
            "Access-Control-Allow-Origin": "*",
        },
        "body": json.dumps(body),
    }