"""Watchdog: checks totals on a schedule instead of waiting for an alarm.

Two tasks, each started by its own EventBridge Scheduler schedule:

{"task": "users"} every 10 minutes
    Counts accounts in the Cognito pool. Above the cap it asks the sign-up breaker to
    close self sign-up. Catches what the rate alarms cannot: a flood slow enough to stay
    under 10/min and 30/h, or an alarm watching the wrong metric. Acts only while sign-up
    is open, so a closed pool over the cap does not mail every 10 minutes.

{"task": "daily"} every morning
    Estimates Neon compute use. Neon Free gives 100 CU-h per month and then switches the
    database off until the 1st, and it sends no warning. Neon suspends after 5 minutes
    without queries, so every 5-minute window with API traffic is counted as 5 minutes
    of a 0.25 CU compute. Overestimates a little (/health does not touch the database),
    which is the safe direction. Mails a report every day: it is also proof of life.

Every run prints one JSON line starting with "report": the history to review later
(log group kept 90 days).

Manual test only: "cap_override": <n> replaces the account cap for that one run.
"""
import json
import os
from datetime import datetime, timedelta, timezone

import boto3

USER_POOL_ID = os.environ["USER_POOL_ID"]
USER_CAP = int(os.environ["USER_CAP"])
BREAKER_FUNCTION = os.environ["BREAKER_FUNCTION"]
API_FUNCTION = os.environ["API_FUNCTION"]
ALERTS_TOPIC_ARN = os.environ["ALERTS_TOPIC_ARN"]
NEON_CU = float(os.environ.get("NEON_CU", "0.25"))
NEON_MONTHLY_CU_H = float(os.environ.get("NEON_MONTHLY_CU_H", "100"))
NEON_WARN_CU_H = float(os.environ["NEON_WARN_CU_H"])

WINDOW_MINUTES = 5  # Neon's suspend timeout = one CloudWatch period

cognito = boto3.client("cognito-idp")
lambda_client = boto3.client("lambda")
cloudwatch = boto3.client("cloudwatch")
sns = boto3.client("sns")


def log_report(report):
    print(json.dumps({"report": report}, default=str))


def publish(subject, body):
    sns.publish(TopicArn=ALERTS_TOPIC_ARN, Subject=subject[:99], Message=body)  # ASCII subject


def pool_state():
    pool = cognito.describe_user_pool(UserPoolId=USER_POOL_ID)["UserPool"]
    signup_open = not pool.get("AdminCreateUserConfig", {}).get("AllowAdminCreateUserOnly", False)
    return pool.get("EstimatedNumberOfUsers", 0), signup_open


def check_users(cap):
    users, signup_open = pool_state()
    action = "none"
    if users > cap and signup_open:
        # Async: the breaker does the careful pool update and sends its own mail.
        lambda_client.invoke(
            FunctionName=BREAKER_FUNCTION, InvocationType="Event",
            Payload=json.dumps({"action": "close", "source": "watchdog",
                                "reason": f"{users} accounts in the pool, cap is {cap}. "
                                          "Raise var.signup_user_cap before reopening, or the "
                                          "watchdog closes sign-up again within 10 minutes."}))
        action = "breaker_invoked"
    log_report({"task": "users", "users": users, "cap": cap, "signup_open": signup_open, "action": action})
    return {"users": users, "cap": cap, "signup_open": signup_open, "action": action}


def active_windows(start, end):
    """Number of 5-minute windows between start and end with at least one API invocation."""
    windows, token = 0, None
    while True:
        kwargs = {"MetricDataQueries": [{
            "Id": "inv",
            "MetricStat": {"Metric": {"Namespace": "AWS/Lambda", "MetricName": "Invocations",
                                      "Dimensions": [{"Name": "FunctionName", "Value": API_FUNCTION}]},
                           "Period": WINDOW_MINUTES * 60, "Stat": "Sum"}}],
            "StartTime": start, "EndTime": end}
        if token:
            kwargs["NextToken"] = token
        page = cloudwatch.get_metric_data(**kwargs)
        windows += sum(1 for v in page["MetricDataResults"][0]["Values"] if v > 0)
        token = page.get("NextToken")
        if not token:
            return windows


def cu_hours(windows):
    return windows * WINDOW_MINUTES / 60 * NEON_CU


def daily_report():
    now = datetime.now(timezone.utc).replace(second=0, microsecond=0)
    month_start = now.replace(day=1, hour=0, minute=0)
    next_month = (month_start + timedelta(days=32)).replace(day=1)
    days_in_month = (next_month - month_start).days
    days_left = (next_month - now).total_seconds() / 86400

    windows_24h = active_windows(now - timedelta(days=1), now)
    windows_mtd = active_windows(month_start, now)
    cu_24h = cu_hours(windows_24h)
    cu_mtd = cu_hours(windows_mtd)
    forecast = cu_mtd + cu_24h * days_left  # month so far + last day's pace until the 1st
    users, signup_open = pool_state()

    report = {"task": "daily", "windows_24h": windows_24h, "cu_h_24h": round(cu_24h, 2),
              "windows_month": windows_mtd, "cu_h_month": round(cu_mtd, 2),
              "cu_h_forecast": round(forecast, 1), "users": users, "signup_open": signup_open}
    log_report(report)

    warn = forecast > NEON_WARN_CU_H
    subject = (f"GrowIt: {'WARNING ' if warn else ''}daily report - Neon ~{forecast:.0f} of "
               f"{NEON_MONTHLY_CU_H:.0f} CU-h this month")
    body = (f"Raport dzienny GrowIt ({now:%Y-%m-%d %H:%M} UTC)\n\n"
            f"Neon (szacunek):\n"
            f"  ostatnia doba: {windows_24h} z 288 okien 5-min z ruchem API = ~{cu_24h:.2f} CU-h\n"
            f"  od 1. dnia miesiąca: ~{cu_mtd:.1f} CU-h\n"
            f"  prognoza na koniec miesiąca ({days_in_month} dni): ~{forecast:.1f} z {NEON_MONTHLY_CU_H:.0f} CU-h"
            f" (próg ostrzeżenia {NEON_WARN_CU_H:.0f})\n\n"
            f"Konta w poolu: {users} / limit {USER_CAP}; rejestracja: {'OTWARTA' if signup_open else 'ZAMKNIĘTA'}\n")
    if warn:
        body += ("\nUWAGA: przy tym tempie darmowe CU-h mogą się skończyć przed końcem miesiąca, a wtedy Neon "
                 "wyłączy bazę do 1. dnia. Sprawdź Neon › Usage i logi API: czy ktoś odpytuje API stale "
                 "(np. co kilka minut), co nie pozwala bazie zasnąć.\n")
    body += "\nTo szacunek z ruchu API, nie pomiar Neona. W pierwszym miesiącu porównuj go z Neon › Usage."
    publish(subject, body)
    return report


def handler(event, context):
    task = event.get("task")
    if task == "users":
        cap = event.get("cap_override")
        return check_users(USER_CAP if cap is None else int(cap))
    if task == "daily":
        return daily_report()
    raise ValueError(f"Unknown task: {json.dumps(event)[:200]}")
