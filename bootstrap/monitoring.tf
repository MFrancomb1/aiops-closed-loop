
resource "aws_cloudwatch_metric_alarm" "lambda_throttles" {
  alarm_name        = "aiops-lambda-throttling"
  alarm_description = "Detect throttled invocations of the demo Lambda"

  namespace   = "AWS/Lambda"
  metric_name = "Throttles"
  statistic   = "Sum"
  period      = 60

  dimensions = {
    FunctionName = "aiops-closed-loop-demo"
  }

  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  evaluation_periods  = 1
  datapoints_to_alarm = 1

  treat_missing_data = "notBreaching"
}
