# API kill switch: a small Python function that sets the API's reserved concurrency to 0.
# Code: lambdas/kill_switch/index.py. Triggered by the alarms in alarms.tf (and in step 3
# by the budget). Switching back on: infra/scripts/reopen-api.sh.
#
# It is a separate function on purpose: it must keep working while the API is flooded or
# broken, and the API itself must not hold the right to reconfigure itself.
#
# Cost: $0. It runs only during an incident (free tier: 1M requests per month).

locals {
  kill_switch_name = "growit-kill-switch"
}

# Terraform zips the single file during plan; infra/build/ is ignored by git.
data "archive_file" "kill_switch" {
  type        = "zip"
  source_file = "${path.module}/../lambdas/kill_switch/index.py"
  output_path = "${path.module}/build/kill_switch.zip"
}

resource "aws_cloudwatch_log_group" "kill_switch" {
  name              = "/aws/lambda/${local.kill_switch_name}"
  retention_in_days = 14 # Pitfall 21: an auto-created group would never expire
}

resource "aws_iam_role" "kill_switch" {
  name               = "${local.kill_switch_name}-lambda"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json # lambda.tf
}

# Only what the job needs: read and change the concurrency of the API function (and of no
# other function), report to the alerts topic, write its own logs.
data "aws_iam_policy_document" "kill_switch" {
  statement {
    sid       = "SwitchApiOff"
    actions   = ["lambda:GetFunctionConcurrency", "lambda:PutFunctionConcurrency"]
    resources = [aws_lambda_function.api.arn]
  }

  statement {
    sid       = "Report"
    actions   = ["sns:Publish"] # also used by the on_failure destination below
    resources = [aws_sns_topic.alerts.arn]
  }

  statement {
    sid       = "WriteOwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.kill_switch.arn}:*"]
  }
}

resource "aws_iam_role_policy" "kill_switch" {
  name   = "switch-api-off"
  role   = aws_iam_role.kill_switch.id
  policy = data.aws_iam_policy_document.kill_switch.json
}

resource "aws_lambda_function" "kill_switch" {
  function_name = local.kill_switch_name
  role          = aws_iam_role.kill_switch.arn

  runtime       = "python3.13"
  handler       = "index.handler"
  architectures = ["arm64"]
  memory_size   = 128 # two AWS API calls; the smallest size is plenty
  timeout       = 30

  filename         = data.archive_file.kill_switch.output_path
  source_code_hash = data.archive_file.kill_switch.output_base64sha256

  environment {
    variables = {
      TARGET_FUNCTION  = aws_lambda_function.api.function_name
      ALERTS_TOPIC_ARN = aws_sns_topic.alerts.arn
    }
  }

  depends_on = [aws_cloudwatch_log_group.kill_switch, aws_iam_role_policy.kill_switch]
}

# Alarms and SNS invoke asynchronously. If the function fails, Lambda retries twice and
# then sends the failed event to the alerts topic, so a broken kill switch is not silent
# (CloudWatch itself never checks that an alarm action worked: Pitfall 14).
resource "aws_lambda_function_event_invoke_config" "kill_switch" {
  function_name          = aws_lambda_function.kill_switch.function_name
  maximum_retry_attempts = 2

  destination_config {
    on_failure {
      destination = aws_sns_topic.alerts.arn
    }
  }
}

# Resource policy: which alarms may invoke the function. Without it CloudWatch accepts
# the alarm action but the invocation is refused.
resource "aws_lambda_permission" "kill_switch_from_alarms" {
  for_each = {
    invocations-5m = aws_cloudwatch_metric_alarm.api_invocations_5m.arn
    invocations-1h = aws_cloudwatch_metric_alarm.api_invocations_1h.arn
  }

  statement_id   = "AllowAlarm-${each.key}"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.kill_switch.function_name
  principal      = "lambda.alarms.cloudwatch.amazonaws.com"
  source_arn     = each.value
  source_account = data.aws_caller_identity.current.account_id
}
