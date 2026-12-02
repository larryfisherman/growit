# Settings that can change without touching the resource code.
# NO secrets here: variable values end up in the Terraform state.
# Values without a default (alert_email) come from terraform.tfvars, which git ignores:
# copy terraform.tfvars.example and fill it in.

variable "alert_email" {
  description = "Where every guardrail (kill switch, budget, sign-up breaker, watchdog) reports. Kept out of the public repo: set it in terraform.tfvars."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alert_email))
    error_message = "alert_email must be an e-mail address."
  }
}

variable "refresh_token_validity_days" {
  description = "How long the mobile app stays signed in. Counted from sign-in (no rotation), so even an active user signs in again after this many days."
  type        = number
  default     = 90

  validation {
    condition     = var.refresh_token_validity_days >= 1 && var.refresh_token_validity_days <= 3650
    error_message = "Cognito accepts 1 to 3650 days."
  }
}

variable "api_reserved_concurrency" {
  description = "Max parallel copies of the API function (~10 req/s each for short requests). Only applied at creation: later changes are ignored so the Stage 6 kill switch (0) is not undone."
  type        = number
  default     = 5
}

variable "api_kill_threshold_5m" {
  description = "API invocations within 5 minutes that switch the API off (~10 req/s for 5 minutes; 20 people training never get close). Tune after the first week."
  type        = number
  default     = 3000
}

variable "api_kill_threshold_1h" {
  description = "API invocations within one clock hour that switch the API off; catches a flood slow enough to stay under the 5-minute threshold."
  type        = number
  default     = 8000
}

variable "signup_breaker_threshold_1m" {
  description = "Sign-up attempts (failed ones included) within one minute that close self sign-up. A launch evening with 20 friends stays far below."
  type        = number
  default     = 10
}

variable "signup_breaker_threshold_1h" {
  description = "Sign-up attempts within one clock hour that close self sign-up; catches a slower flood."
  type        = number
  default     = 30
}

variable "signup_user_cap" {
  description = "Accounts in the pool above which the watchdog closes self sign-up (checked every 10 minutes). ~7x the MVP group, far below 10,000 free MAU. Raise it before opening the app wider."
  type        = number
  default     = 150
}

variable "neon_warn_cu_hours" {
  description = "Forecast Neon CU-hours per month (of 100 free) above which the daily report says WARNING."
  type        = number
  default     = 90
}

variable "budget_limit_usd" {
  description = "Monthly cost of the WHOLE account (not only GrowIt) that switches the API off when actually reached. Mails at 80% actual and 100% forecast. Keep it BELOW the 5 USD of the hand-made growit-kill-switch-5usd budget, which locks the growit-dev user (see budget.tf)."
  type        = number
  default     = 4
}

variable "config_revision" {
  description = "Bump after changing anything in SSM /growit/prod (e.g. the DB password), then deploy: Lambda starts fresh environments that re-read SSM."
  type        = number
  default     = 1
}
