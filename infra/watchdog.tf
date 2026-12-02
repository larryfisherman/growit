# Watchdog: a scheduled check of totals (accounts, Neon compute) instead of rates.
# Code: lambdas/watchdog/handler.py.
#   every 10 min: accounts > var.signup_user_cap while sign-up is open -> breaker closes it
#   every day 07:00 Warsaw time: Neon CU-hour estimate mailed (also proof the watchdog lives)
#
# Cost: ~$0. EventBridge Scheduler ~4,400 runs/month (14M free), Lambda in the free tier,
# GetMetricData ~2 metric reads/day (~$0.001/month), logs a few hundred lines a month.

locals {
  watchdog_name = "growit-watchdog"
}

data "archive_file" "watchdog" {
  type        = "zip"
  source_file = "${path.module}/../lambdas/watchdog/handler.py"
  output_path = "${path.module}/build/watchdog.zip"
}

# 90 days instead of 14: every run logs one {"report": ...} JSON line, the history of
# account counts and Neon estimates we review later (aws logs filter-log-events).
resource "aws_cloudwatch_log_group" "watchdog" {
  name              = "/aws/lambda/${local.watchdog_name}"
  retention_in_days = 90
}

resource "aws_iam_role" "watchdog" {
  name               = "${local.watchdog_name}-lambda"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

data "aws_iam_policy_document" "watchdog" {
  statement {
    sid       = "CountAccounts"
    actions   = ["cognito-idp:DescribeUserPool"]
    resources = [aws_cognito_user_pool.main.arn]
  }

  statement {
    sid       = "AskBreakerToClose"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.signup_breaker.arn]
  }

  statement {
    sid       = "ReadApiTraffic"
    actions   = ["cloudwatch:GetMetricData"]
    resources = ["*"] # GetMetricData does not support resource-level permissions
  }

  statement {
    sid       = "Report"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }

  statement {
    sid       = "WriteOwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.watchdog.arn}:*"]
  }
}

resource "aws_iam_role_policy" "watchdog" {
  name   = "watch-totals"
  role   = aws_iam_role.watchdog.id
  policy = data.aws_iam_policy_document.watchdog.json
}

resource "aws_lambda_function" "watchdog" {
  function_name = local.watchdog_name
  role          = aws_iam_role.watchdog.arn

  runtime       = "python3.13"
  handler       = "handler.handler"
  architectures = ["arm64"]
  memory_size   = 128
  timeout       = 60 # month-to-date GetMetricData may take a few pages

  filename         = data.archive_file.watchdog.output_path
  source_code_hash = data.archive_file.watchdog.output_base64sha256

  environment {
    variables = {
      USER_POOL_ID     = aws_cognito_user_pool.main.id
      USER_CAP         = tostring(var.signup_user_cap)
      BREAKER_FUNCTION = aws_lambda_function.signup_breaker.function_name
      API_FUNCTION     = aws_lambda_function.api.function_name
      ALERTS_TOPIC_ARN = aws_sns_topic.alerts.arn
      NEON_WARN_CU_H   = tostring(var.neon_warn_cu_hours)
    }
  }

  depends_on = [aws_cloudwatch_log_group.watchdog, aws_iam_role_policy.watchdog]
}

# No retries and no on_failure mail here: the account check runs every 10 minutes, a
# broken watchdog would mail 144 times a day. The alarm below mails once instead.
resource "aws_lambda_function_event_invoke_config" "watchdog" {
  function_name          = aws_lambda_function.watchdog.function_name
  maximum_retry_attempts = 0
}

resource "aws_cloudwatch_metric_alarm" "watchdog_errors" {
  alarm_name        = "growit-watchdog-errors"
  alarm_description = "The watchdog failed: the account cap and the Neon estimate are not being checked. Logs: /aws/lambda/growit-watchdog"

  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.watchdog.function_name }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}

# --- Schedules --------------------------------------------------------------------------------

# EventBridge Scheduler calls the function with this role (the service itself cannot).
data "aws_iam_policy_document" "scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "watchdog_scheduler" {
  name               = "${local.watchdog_name}-scheduler"
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume.json
}

data "aws_iam_policy_document" "watchdog_scheduler" {
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.watchdog.arn]
  }
}

resource "aws_iam_role_policy" "watchdog_scheduler" {
  name   = "invoke-watchdog"
  role   = aws_iam_role.watchdog_scheduler.id
  policy = data.aws_iam_policy_document.watchdog_scheduler.json
}

locals {
  watchdog_schedules = {
    users = { expression = "rate(10 minutes)", description = "Account cap check" }
    daily = { expression = "cron(0 7 * * ? *)", description = "Daily Neon CU-hour report, 07:00 Europe/Warsaw" }
  }
}

resource "aws_scheduler_schedule" "watchdog" {
  for_each = local.watchdog_schedules

  name                         = "${local.watchdog_name}-${each.key}"
  description                  = each.value.description
  schedule_expression          = each.value.expression
  schedule_expression_timezone = "Europe/Warsaw"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_function.watchdog.arn
    role_arn = aws_iam_role.watchdog_scheduler.arn
    input    = jsonencode({ task = each.key })

    retry_policy {
      maximum_retry_attempts = 0 # the next run comes anyway
    }
  }
}
