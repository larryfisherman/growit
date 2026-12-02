"""API kill switch: switches the API Lambda off by setting its reserved concurrency to 0.

With 0 reserved concurrency Lambda runs no copy of the function at all: every request to
the Function URL gets 429 at once and is not billed. Code, database and data stay as they
are. Switching back on is a deliberate, manual step: infra/scripts/reopen-api.sh.

Invoked by:
- a CloudWatch alarm action (api-invocations-5m / -1h), event with "source": "aws.cloudwatch"
- SNS (the budget topic, Stage 6 step 3), event with "Records"[0]["EventSource"] == "aws:sns"
- by hand (aws lambda invoke) for a test: any other event also switches the API off

Idempotent: if the API is already off it only reports that. On an error it raises, so
Lambda retries the async invocation (2x) and then reports the failure to SNS (on_failure).
"""
import json
import os

import boto3

TARGET_FUNCTION = os.environ["TARGET_FUNCTION"]
ALERTS_TOPIC_ARN = os.environ["ALERTS_TOPIC_ARN"]

lambda_client = boto3.client("lambda")
sns = boto3.client("sns")


def describe_trigger(event):
    """Returns (source name, state, details) of whatever invoked us."""
    if event.get("source") == "aws.cloudwatch":
        alarm = event.get("alarmData", {})
        state = alarm.get("state", {})
        return f"alarm {alarm.get('alarmName', '?')}", state.get("value"), state.get("reason", "")

    records = event.get("Records") or []
    if records and records[0].get("EventSource") == "aws:sns":
        message = records[0].get("Sns", {})
        topic = message.get("TopicArn", "?").split(":")[-1]
        details = f"{message.get('Subject') or ''}\n{message.get('Message', '')}"
        return f"SNS {topic}", "ALARM", details[:2000]

    return "manual invocation", "ALARM", json.dumps(event)[:500]


def publish(subject, body):
    # SNS accepts only ASCII subjects shorter than 100 characters; the body may be UTF-8.
    sns.publish(TopicArn=ALERTS_TOPIC_ARN, Subject=subject[:99], Message=body)


def handler(event, context):
    source, state, details = describe_trigger(event)
    print(json.dumps({"source": source, "state": state}))

    # Alarm actions fire only on a change into ALARM, but be explicit: never act on OK.
    if state != "ALARM":
        print("Not an ALARM state, nothing to do.")
        return {"action": "none"}

    current = lambda_client.get_function_concurrency(FunctionName=TARGET_FUNCTION).get(
        "ReservedConcurrentExecutions")  # missing = no reservation (unlimited)

    if current == 0:
        publish(f"GrowIt: API already OFF ({source})",
                f"Wyzwalacz: {source}\nAPI ({TARGET_FUNCTION}) było już wyłączone, nic nie zmieniono.\n\n"
                f"Szczegóły:\n{details}")
        return {"action": "already_off"}

    lambda_client.put_function_concurrency(FunctionName=TARGET_FUNCTION, ReservedConcurrentExecutions=0)
    print(json.dumps({"action": "switched_off", "previous_reserved_concurrency": current}))

    publish(f"GrowIt: API switched OFF ({source})",
            f"Kill switch wyłączył API ({TARGET_FUNCTION}): reserved concurrency {current} -> 0.\n"
            "Każdy request dostaje teraz 429 (niebillowane). Dane i kod są nietknięte.\n\n"
            f"Wyzwalacz: {source}\nSzczegóły:\n{details}\n\n"
            "Co dalej:\n"
            "1. Sprawdź ruch: aws logs tail /aws/lambda/growit-api --since 1h --profile growit\n"
            "2. Gdy to nie atak albo minął: infra/scripts/reopen-api.sh")
    return {"action": "switched_off", "previous": current}
