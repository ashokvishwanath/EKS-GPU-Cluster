# Lives in bootstrap so the alert survives cluster teardown.
variable "alert_email" {
  description = "Budget alert recipient. Pass with TF_VAR_alert_email; do not commit it. Null disables the budget."
  type        = string
  default     = null
}

variable "monthly_budget_usd" {
  description = "Account-wide monthly budget in USD."
  type        = number
  default     = 50
}

resource "aws_budgets_budget" "monthly" {
  count = var.alert_email == null ? 0 : 1

  name         = "eks-gpu-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = {
      ACTUAL     = 50
      FORECASTED = 100
    }

    content {
      comparison_operator        = "GREATER_THAN"
      notification_type          = notification.key
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = [var.alert_email]
    }
  }
}
