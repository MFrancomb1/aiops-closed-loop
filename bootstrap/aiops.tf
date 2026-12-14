# Read-only AIOps investigator triggered automatically by the throttling alarm.
# Reports are written to a dedicated prefix in the existing CodePipeline artifact bucket.

data "aws_caller_identity" "aiops" {}

locals {
  aiops_reports_bucket = "aiops-closed-loop-${data.aws_caller_identity.aiops.account_id}-use1-artifacts"
  aiops_function_name  = "aiops-incident-investigator"
  aiops_target_name    = "aiops-closed-loop-demo"
}

data "archive_file" "aiops_agent" {
  type        = "zip"
  source_file = "${path.module}/aiops_agent.py"
  output_path = "${path.module}/.terraform/aiops_agent.zip"
}

resource "aws_cloudwatch_log_group" "aiops_agent" {
  name              = "/aws/lambda/${local.aiops_function_name}"
  retention_in_days = 7
}

resource "aws_iam_role" "aiops_agent" {
  name = "aiops-incident-investigator-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "aiops_agent" {
  name = "aiops-read-only-investigation"
  role = aws_iam_role.aiops_agent.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadCloudWatchMetrics"
        Effect   = "Allow"
        Action   = ["cloudwatch:GetMetricStatistics"]
        Resource = "*"
      },
      {
        Sid      = "ReadDemoLambda"
        Effect   = "Allow"
        Action   = ["lambda:GetFunctionConfiguration", "lambda:GetFunctionConcurrency"]
        Resource = "arn:aws:lambda:us-east-1:${data.aws_caller_identity.aiops.account_id}:function:${local.aiops_target_name}"
      },
      {
        Sid      = "InvokeBedrockModel"
        Effect   = "Allow"
        Action   = ["bedrock:InvokeModel"]
        Resource = "arn:aws:bedrock:us-east-1::foundation-model/openai.gpt-oss-120b-1:0"
      },
      {
        Sid      = "StoreIncidentReports"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "arn:aws:s3:::${local.aiops_reports_bucket}/aiops-reports/*"
      },
      {
        Sid      = "WriteOwnLambdaLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.aiops_agent.arn}:*"
      },
      {
        Sid      = "StartRemediationReview"
        Effect   = "Allow"
        Action   = ["codepipeline:StartPipelineExecution"]
        Resource = aws_codepipeline.aiops_remediation.arn
      }
    ]
  })
}

resource "aws_lambda_function" "aiops_agent" {
  function_name    = local.aiops_function_name
  role             = aws_iam_role.aiops_agent.arn
  runtime          = "python3.12"
  handler          = "aiops_agent.lambda_handler"
  filename         = data.archive_file.aiops_agent.output_path
  source_code_hash = data.archive_file.aiops_agent.output_base64sha256
  timeout          = 180
  memory_size      = 256

  environment {
    variables = {
      REMEDIATION_PIPELINE = aws_codepipeline.aiops_remediation.name
      TARGET_FUNCTION      = local.aiops_target_name
      REPORT_BUCKET        = local.aiops_reports_bucket
      BEDROCK_MODEL_ID     = "openai.gpt-oss-120b-1:0"
    }
  }

  depends_on = [aws_iam_role_policy.aiops_agent, aws_cloudwatch_log_group.aiops_agent]
}

resource "aws_cloudwatch_event_rule" "aiops_alarm" {
  name        = "aiops-lambda-throttling-investigation"
  description = "Investigate real Lambda throttling alarms with Bedrock"
  event_pattern = jsonencode({
    source        = ["aws.cloudwatch"]
    "detail-type" = ["CloudWatch Alarm State Change"]
    detail = {
      alarmName = ["aiops-lambda-throttling"]
      state     = { value = ["ALARM"] }
    }
  })
}

resource "aws_cloudwatch_event_target" "aiops_agent" {
  rule = aws_cloudwatch_event_rule.aiops_alarm.name
  arn  = aws_lambda_function.aiops_agent.arn
}

resource "aws_lambda_permission" "allow_eventbridge_aiops" {
  statement_id  = "AllowCloudWatchAlarmViaEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.aiops_agent.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.aiops_alarm.arn
}

output "aiops_reports_s3_prefix" {
  value = "s3://${local.aiops_reports_bucket}/aiops-reports/"
}
