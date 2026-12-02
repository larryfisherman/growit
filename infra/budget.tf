# Monthly budget: the last line of defence, watching real money instead of request counts.
#
# AWS Budgets is slow (cost data arrives 8-12 h late) but sees everything, also what the
# alarms do not cover. It sends an alert only ONCE per threshold per month (Pitfall 15):
# after a budget kill and a reopen, only the alarms protect the rest of the month.
#
# Budget is per account: leftovers from the old setup (Stage 8 cleanup) count too.
#
# Two budgets, two escalation steps (decided 2026-12-02):
#   1. this one, at var.budget_limit_usd (4 USD): switches the API off. Mild, undone by
#      infra/scripts/reopen-api.sh.
#   2. growit-kill-switch-5usd at 5 USD, created by hand on 2026-11-09 and NOT managed
#      here: a budget action attaches a Deny-everything policy to the growit-dev user.
#      If cost keeps rising after the API is off, the source is not the API (e.g. leaked
#      access keys). Only the ROOT user can undo it; reopen-api.sh fails until then.
# growit-1usd (also by hand) stays as the earliest mail.
#
# Cost: $0 (budgets without budget actions are free).

# Machine-only topic: the budget publishes, the guardrail functions listen. People get
# their mail straight from the budget below, so no second subscription to confirm.
resource "aws_sns_topic" "budget" {
  name = "growit-budget"
  # No SSE: AWS Budgets cannot publish to a topic encrypted with aws/sns (Pitfall 15).
}

# Budgets is an AWS service, not an IAM user of this account, so it needs explicit
# permission in the topic's own policy. Limited to budgets of this account.
data "aws_iam_policy_document" "budget_topic" {
  statement {
    sid       = "AllowBudgetsOfThisAccount"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.budget.arn]

    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:budgets::${data.aws_caller_identity.current.account_id}:*"]
    }
  }
}

resource "aws_sns_topic_policy" "budget" {
  arn    = aws_sns_topic.budget.arn
  policy = data.aws_iam_policy_document.budget_topic.json
}

# --- Who acts on a budget alert ------------------------------------------------------------

# The kill switch switches the API off; the sign-up breaker (signup_breaker.tf) also
# subscribes here and closes self sign-up.
resource "aws_sns_topic_subscription" "budget_kill_switch" {
  topic_arn = aws_sns_topic.budget.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.kill_switch.arn
}

resource "aws_lambda_permission" "kill_switch_from_budget" {
  statement_id  = "AllowBudgetTopic"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.kill_switch.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.budget.arn
}

# --- The budget itself ---------------------------------------------------------------------

resource "aws_budgets_budget" "monthly" {
  name         = "growit-monthly"
  budget_type  = "COST"
  limit_amount = format("%.2f", var.budget_limit_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # Count what is really charged: credits and refunds would hide real spending.
  cost_types {
    include_credit = false
    include_refund = false
  }

  # 80% of the limit actually spent: early warning, mail only.
  notification {
    notification_type          = "ACTUAL"
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    subscriber_email_addresses = [var.alert_email]
  }

  # The limit actually reached: switch the API off (and in step 4 close sign-up), plus mail.
  notification {
    notification_type          = "ACTUAL"
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    subscriber_email_addresses = [var.alert_email]
    subscriber_sns_topic_arns  = [aws_sns_topic.budget.arn]
  }

  # Forecast over the limit: mail only. Works only after ~5 weeks of cost history.
  notification {
    notification_type          = "FORECASTED"
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    subscriber_email_addresses = [var.alert_email]
  }

  # The SNS notification is validated when the budget is saved: the policy must exist first.
  depends_on = [aws_sns_topic_policy.budget]
}
