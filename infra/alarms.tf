# CloudWatch alarms on the API's traffic.
#
# Alarms react within minutes, unlike AWS Budgets (8-12 h behind). They run their actions
# only when they CHANGE into ALARM, which is why reopen-api.sh re-arms them (sets them to
# OK) after switching the API back on: an alarm still in ALARM would not fire again.
#
# Missing data (no traffic at all) counts as "not breaching", so a quiet API stays OK.
#
# Cost: $0. 10 standard alarms are free; Stage 6 uses 5.

locals {
  api_dimensions = { FunctionName = aws_lambda_function.api.function_name }
}

# Invocations count requests that actually ran the API. Requests refused with 429 (over
# the reserved concurrency, or after the kill switch) are Throttles, not Invocations, and
# are not billed.
resource "aws_cloudwatch_metric_alarm" "api_invocations_5m" {
  alarm_name        = "growit-api-invocations-5m"
  alarm_description = "Flood of API requests: switches the API off (kill switch) and e-mails. Reopen: infra/scripts/reopen-api.sh"

  namespace           = "AWS/Lambda"
  metric_name         = "Invocations"
  dimensions          = local.api_dimensions
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = var.api_kill_threshold_5m
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_lambda_function.kill_switch.arn, aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "api_invocations_1h" {
  alarm_name        = "growit-api-invocations-1h"
  alarm_description = "Sustained API traffic within one hour: switches the API off (kill switch) and e-mails. Reopen: infra/scripts/reopen-api.sh"

  namespace           = "AWS/Lambda"
  metric_name         = "Invocations"
  dimensions          = local.api_dimensions
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = var.api_kill_threshold_1h
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_lambda_function.kill_switch.arn, aws_sns_topic.alerts.arn]
}

# Information only: the API hit its concurrency cap (5 copies) and refused requests with
# 429. Also fires while the kill switch keeps the API off and requests still arrive.
resource "aws_cloudwatch_metric_alarm" "api_throttles" {
  alarm_name        = "growit-api-throttles"
  alarm_description = "API refused requests with 429 (concurrency cap reached, or API switched off). E-mail only."

  namespace           = "AWS/Lambda"
  metric_name         = "Throttles"
  dimensions          = local.api_dimensions
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}
