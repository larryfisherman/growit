# Values printed after apply and readable with `terraform output <name>`.

output "aws_account_id" {
  description = "Account the growit profile points at; check it before the first apply."
  value       = data.aws_caller_identity.current.account_id
}

output "user_pool_id" {
  description = "Goes to mobile/.env as EXPO_PUBLIC_COGNITO_USER_POOL_ID."
  value       = aws_cognito_user_pool.main.id
}

output "app_client_id" {
  description = "Goes to mobile/.env as EXPO_PUBLIC_COGNITO_CLIENT_ID and to appsettings.json as Cognito:ClientId."
  value       = aws_cognito_user_pool_client.mobile.id
}

output "cognito_authority" {
  description = "Goes to appsettings.json as Cognito:Authority (token issuer the API trusts)."
  value       = "https://${aws_cognito_user_pool.main.endpoint}"
}

output "api_url" {
  description = "Public API address, without the trailing slash (Pitfall 19). Goes to mobile/.env.production in Stage 7."
  value       = trimsuffix(aws_lambda_function_url.api.function_url, "/")
}

output "alerts_topic_arn" {
  description = "SNS topic every guardrail reports to; for a test: aws sns publish --topic-arn <this> --message test."
  value       = aws_sns_topic.alerts.arn
}

output "budget_topic_arn" {
  description = "Topic the budget publishes to at 100%; publishing here by hand simulates a budget kill (test)."
  value       = aws_sns_topic.budget.arn
}

output "api_reserved_concurrency" {
  description = "Concurrency the API runs with when it is on; reopen-api.sh restores it after the kill switch."
  value       = var.api_reserved_concurrency
}

output "signup_breaker_function_name" {
  description = "Invoked by signup-open.sh / signup-close.sh."
  value       = aws_lambda_function.signup_breaker.function_name
}

output "api_function_name" {
  description = "For aws lambda / aws logs commands."
  value       = aws_lambda_function.api.function_name
}
