"""Sign-up circuit breaker: opens or closes self sign-up in the Cognito user pool.

Closed = AdminCreateUserOnly: SignUp answers NotAuthorizedException, while existing users
keep signing in and refreshing tokens. Nothing else about the pool may change.

Invoked by:
- CloudWatch alarm actions (signup-attempts-1m / -1h)  -> close
- SNS growit-budget (4 USD budget reached)              -> close
- the watchdog, {"action": "close", "reason": "..."}    -> close
- infra/scripts/signup-close.sh / signup-open.sh, {"action": "close" | "open"}
Any other event closes (fail closed). Only an explicit {"action": "open"} opens.

Why so careful (Pitfall 13): UpdateUserPool is not a patch. Every setting left out of
the request goes back to its default (password policy, tier, deletion protection,
e-mail verification...). So the handler copies the full current configuration through
an allow-list, changes one flag, then reads the pool again and compares. Any difference
other than the flag is reported as a WARNING.
"""
import copy
import json
import os

import boto3

USER_POOL_ID = os.environ["USER_POOL_ID"]
ALERTS_TOPIC_ARN = os.environ["ALERTS_TOPIC_ARN"]

cognito = boto3.client("cognito-idp")
sns = boto3.client("sns")

# Top-level fields of DescribeUserPool that UpdateUserPool accepts under the same name.
# Deliberately NOT copied: EmailVerificationMessage / EmailVerificationSubject /
# SmsVerificationMessage (deprecated duplicates of VerificationMessageTemplate) and
# read-only fields (Id, Arn, dates, EstimatedNumberOfUsers, SchemaAttributes, Domain...).
UPDATABLE_FIELDS = [
    "Policies",
    "DeletionProtection",
    "LambdaConfig",
    "AutoVerifiedAttributes",
    "VerificationMessageTemplate",
    "SmsAuthenticationMessage",
    "UserAttributeUpdateSettings",
    "MfaConfiguration",
    "DeviceConfiguration",
    "EmailConfiguration",
    "SmsConfiguration",
    "UserPoolTags",
    "AdminCreateUserConfig",
    "UserPoolAddOns",
    "AccountRecoverySetting",
    "UserPoolTier",
]

# Fields whose change after the update is expected or meaningless for the comparison.
IGNORED_IN_DIFF = {"LastModifiedDate", "EstimatedNumberOfUsers"}


def describe_pool():
    return cognito.describe_user_pool(UserPoolId=USER_POOL_ID)["UserPool"]


def build_update_request(pool, admin_only):
    """Full UpdateUserPool request reproducing `pool`, with only the sign-up flag changed."""
    request = {"UserPoolId": USER_POOL_ID, "PoolName": pool["Name"]}
    for field in UPDATABLE_FIELDS:
        if field in pool:
            request[field] = copy.deepcopy(pool[field])

    admin_config = request.setdefault("AdminCreateUserConfig", {})
    # Deprecated: returned by Describe, but rejected by Update next to
    # PasswordPolicy.TemporaryPasswordValidityDays (which replaces it).
    admin_config.pop("UnusedAccountValidityDays", None)
    admin_config["AllowAdminCreateUserOnly"] = admin_only

    template = request.get("VerificationMessageTemplate", {})
    if template.get("DefaultEmailOption") != "CONFIRM_WITH_LINK":
        template.pop("EmailMessageByLink", None)
        template.pop("EmailSubjectByLink", None)

    # Lite tier refuses add-ons; with security mode OFF there is nothing to keep anyway.
    if request.get("UserPoolAddOns", {}).get("AdvancedSecurityMode", "OFF") == "OFF":
        request.pop("UserPoolAddOns", None)

    if not request.get("LambdaConfig"):
        request.pop("LambdaConfig", None)
    return request


def unexpected_changes(before, after):
    """Differences between two Describe results other than the sign-up flag."""
    a, b = copy.deepcopy(before), copy.deepcopy(after)
    for pool in (a, b):
        for field in IGNORED_IN_DIFF:
            pool.pop(field, None)
        pool.get("AdminCreateUserConfig", {}).pop("AllowAdminCreateUserOnly", None)
    keys = sorted(set(a) | set(b))
    return {k: {"before": a.get(k), "after": b.get(k)} for k in keys if a.get(k) != b.get(k)}


def set_signup(open_signup, force_update=False):
    """Sets self sign-up open/closed. Returns a result dict; raises on AWS errors.

    force_update rewrites the pool even when the flag already has the wanted value; used
    only to rehearse the update path without changing anything.
    """
    admin_only = not open_signup
    before = describe_pool()
    current_admin_only = before.get("AdminCreateUserConfig", {}).get("AllowAdminCreateUserOnly", False)

    if current_admin_only == admin_only and not force_update:
        return {"changed": False, "signup_open": open_signup, "unexpected": {}}

    cognito.update_user_pool(**build_update_request(before, admin_only))
    after = describe_pool()
    now_admin_only = after.get("AdminCreateUserConfig", {}).get("AllowAdminCreateUserOnly", False)
    if now_admin_only != admin_only:
        raise RuntimeError(f"UpdateUserPool returned, but AllowAdminCreateUserOnly is still {now_admin_only}")

    return {"changed": current_admin_only != admin_only, "signup_open": open_signup,
            "unexpected": unexpected_changes(before, after)}


def describe_trigger(event):
    """Returns (wanted action 'open' | 'close', source name, details)."""
    if event.get("source") == "aws.cloudwatch":
        alarm = event.get("alarmData", {})
        state = alarm.get("state", {})
        action = "close" if state.get("value") == "ALARM" else "none"
        return action, f"alarm {alarm.get('alarmName', '?')}", state.get("reason", "")

    records = event.get("Records") or []
    if records and records[0].get("EventSource") == "aws:sns":
        message = records[0].get("Sns", {})
        topic = message.get("TopicArn", "?").split(":")[-1]
        return "close", f"SNS {topic}", f"{message.get('Subject') or ''}\n{message.get('Message', '')}"[:2000]

    if event.get("action") in ("open", "close"):
        return event["action"], event.get("source", "manual"), event.get("reason", "")

    return "close", "unknown event", json.dumps(event)[:500]


def publish(subject, body):
    # SNS subjects: ASCII only, under 100 characters.
    sns.publish(TopicArn=ALERTS_TOPIC_ARN, Subject=subject[:99], Message=body)


def handler(event, context):
    action, source, details = describe_trigger(event)
    print(json.dumps({"source": source, "action": action}))
    if action == "none":
        return {"action": "none"}

    # Manual rehearsal only: {"action": "close", "force_update": true} rewrites the pool
    # without changing the flag, to test permissions and the copy on the real pool.
    result = set_signup(open_signup=(action == "open"), force_update=event.get("force_update") is True)
    print(json.dumps({"result": result}, default=str))

    state = "OPEN" if result["signup_open"] else "CLOSED"
    if result["unexpected"]:
        subject = f"GrowIt: WARNING sign-up {state}, pool settings changed ({source})"
    elif result["changed"]:
        subject = f"GrowIt: sign-up {state} ({source})"
    else:
        subject = f"GrowIt: sign-up already {state} ({source})"

    body = [f"Rejestracja w poolu {USER_POOL_ID}: {'OTWARTA' if result['signup_open'] else 'ZAMKNIĘTA'}"
            f" ({'zmieniono' if result['changed'] else 'bez zmian, już tak było'}).",
            f"Wyzwalacz: {source}", f"Szczegóły:\n{details}" if details else ""]
    if result["unexpected"]:
        body.append("UWAGA: poza flagą rejestracji zmieniły się inne ustawienia poola. Sprawdź je i uruchom "
                    "`terraform plan` w infra/:\n" + json.dumps(result["unexpected"], indent=1, default=str))
    if not result["signup_open"]:
        body.append("Istniejący użytkownicy logują się normalnie. Ponowne otwarcie: infra/scripts/signup-open.sh")
    publish(subject, "\n".join(line for line in body if line))
    return result
