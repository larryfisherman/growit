# Where the guardrails report: one SNS topic with an e-mail subscription.
#
# Every guardrail added in Stage 6 (API kill switch, budget, sign-up breaker, watchdog)
# publishes here, so one inbox sees every automatic action and every alarm.
#
# Cost: $0. SNS gives 1M publishes and 1,000 e-mail deliveries per month for free.

resource "aws_sns_topic" "alerts" {
  name = "growit-alerts"

  # No server-side encryption on purpose. CloudWatch alarms cannot publish to a topic
  # encrypted with the AWS-managed key aws/sns (its key policy cannot be changed to let
  # the CloudWatch service use it), and a customer-managed key costs $1/month. The
  # messages carry alarm names and counts, nothing secret.
}

# AWS sends a "Subscription Confirmation" e-mail; nothing is delivered until the link
# in it is clicked. Until then the subscription is "PendingConfirmation" and
# Terraform shows it as created anyway.
resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}
