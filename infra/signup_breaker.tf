# Sign-up circuit breaker: closes self sign-up when sign-up attempts spike.
# Code: lambdas/signup_breaker/handler.py. Opening/closing by hand:
# infra/scripts/signup-open.sh and signup-close.sh (they invoke the same function).
#
# Why: a script can call SignUp ~50 times per second. Every call creates an account, even
# an unconfirmed one and even after Cognito's 50 e-mails/day are used up (Pitfall 11), and
# every account counts as a monthly active user. Above 10,000 MAU each costs $0.0055:
# roughly $860 per hour of attack without this breaker.
#
# Cost: $0 (runs only during an incident; 2 more alarms within the free 10).

locals {
  signup_breaker_name = "growit-signup-breaker"
}

data "archive_file" "signup_breaker" {
  type        = "zip"
  source_file = "${path.module}/../lambdas/signup_breaker/handler.py"
  output_path = "${path.module}/build/signup_breaker.zip"
}

resource "aws_cloudwatch_log_group" "signup_breaker" {
  name              = "/aws/lambda/${local.signup_breaker_name}"
  retention_in_days = 14
}

resource "aws_iam_role" "signup_breaker" {
  name               = "${local.signup_breaker_name}-lambda"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

# Read and rewrite the configuration of this one pool, report, write own logs.
data "aws_iam_policy_document" "signup_breaker" {
  statement {
    sid       = "FlipSignUpFlag"
    actions   = ["cognito-idp:DescribeUserPool", "cognito-idp:UpdateUserPool"]
    resources = [aws_cognito_user_pool.main.arn]
  }

  statement {
    sid       = "Report"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }

  statement {
    sid       = "WriteOwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.signup_breaker.arn}:*"]
  }
}

resource "aws_iam_role_policy" "signup_breaker" {
  name   = "flip-signup"
  role   = aws_iam_role.signup_breaker.id
  policy = data.aws_iam_policy_document.signup_breaker.json
}

resource "aws_lambda_function" "signup_breaker" {
  function_name = local.signup_breaker_name
  role          = aws_iam_role.signup_breaker.arn

  runtime       = "python3.13"
  handler       = "handler.handler"
  architectures = ["arm64"]
  memory_size   = 128
  timeout       = 30

  filename         = data.archive_file.signup_breaker.output_path
  source_code_hash = data.archive_file.signup_breaker.output_base64sha256

  environment {
    variables = {
      USER_POOL_ID     = aws_cognito_user_pool.main.id
      ALERTS_TOPIC_ARN = aws_sns_topic.alerts.arn
    }
  }

  depends_on = [aws_cloudwatch_log_group.signup_breaker, aws_iam_role_policy.signup_breaker]
}

# Same as the kill switch: 2 retries, then the failed event goes to the alerts topic.
resource "aws_lambda_function_event_invoke_config" "signup_breaker" {
  function_name          = aws_lambda_function.signup_breaker.function_name
  maximum_retry_attempts = 2

  destination_config {
    on_failure {
      destination = aws_sns_topic.alerts.arn
    }
  }
}

# --- Alarms on sign-up attempts -------------------------------------------------------------

# SampleCount, not Sum: SignUpSuccesses has a data point for every SignUp call (1 = success,
# 0 = failure), and calls failing with LimitExceeded still create an account (Pitfall 11).
# Sum would see only the successes; SampleCount sees every attempt.
locals {
  signup_alarms = {
    "1m" = { period = 60, threshold = var.signup_breaker_threshold_1m }
    "1h" = { period = 3600, threshold = var.signup_breaker_threshold_1h }
  }
}

resource "aws_cloudwatch_metric_alarm" "signup_attempts" {
  for_each = local.signup_alarms

  alarm_name        = "growit-signup-attempts-${each.key}"
  alarm_description = "Too many sign-up attempts: closes self sign-up (breaker) and e-mails. Reopen: infra/scripts/signup-open.sh"

  namespace   = "AWS/Cognito"
  metric_name = "SignUpSuccesses"
  dimensions = {
    UserPool       = aws_cognito_user_pool.main.id
    UserPoolClient = aws_cognito_user_pool_client.mobile.id
  }
  statistic           = "SampleCount"
  period              = each.value.period
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = each.value.threshold
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_lambda_function.signup_breaker.arn, aws_sns_topic.alerts.arn]
  # Back to OK means the flood stopped: signup-open.sh opens only in this state.
  ok_actions = [aws_sns_topic.alerts.arn]
}

resource "aws_lambda_permission" "signup_breaker_from_alarms" {
  for_each = aws_cloudwatch_metric_alarm.signup_attempts

  statement_id   = "AllowAlarm-signup-${each.key}"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.signup_breaker.function_name
  principal      = "lambda.alarms.cloudwatch.amazonaws.com"
  source_arn     = each.value.arn
  source_account = data.aws_caller_identity.current.account_id
}

# --- The budget closes sign-up too ------------------------------------------------------------

resource "aws_sns_topic_subscription" "budget_signup_breaker" {
  topic_arn = aws_sns_topic.budget.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.signup_breaker.arn
}

resource "aws_lambda_permission" "signup_breaker_from_budget" {
  statement_id  = "AllowBudgetTopic"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.signup_breaker.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.budget.arn
}
