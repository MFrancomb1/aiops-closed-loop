# SNS topic for AI-driven development notifications
resource "aws_sns_topic" "aidev_notifications" {
  name = "aiops-aidev-notifications"
}

# SNS topic for AI-driven operations notifications
resource "aws_sns_topic" "aiops_notifications" {
  name = "aiops-remediation-notifications"
}

# Email address that receives notifications
variable "notification_email" {
  description = "Email address for AIDev and AIOps notifications"
  type        = string
}

# Subscribe to AIDev notifications
resource "aws_sns_topic_subscription" "aidev_email" {
  topic_arn = aws_sns_topic.aidev_notifications.arn
  protocol  = "email"
  endpoint  = var.notification_email
}

# Subscribe to AIOps notifications
resource "aws_sns_topic_subscription" "aiops_email" {
  topic_arn = aws_sns_topic.aiops_notifications.arn
  protocol  = "email"
  endpoint  = var.notification_email
}