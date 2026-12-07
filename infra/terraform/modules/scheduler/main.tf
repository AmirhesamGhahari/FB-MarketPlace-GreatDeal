data "archive_file" "fanout" {
  type        = "zip"
  source_dir  = var.lambda_source_dir
  output_path = "${path.module}/fanout.zip"
}

# ── DynamoDB: per-config run state (pk = "{config}#facebook_legacy#{market}"; the old key without a city is still read for Toronto) ──────────
resource "aws_dynamodb_table" "pipeline_state" {
  name         = "${var.app_name}-pipeline-state"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }
}

# ── Lambda: TaskProducer — reads DynamoDB mode, returns task list for SFN ─────
resource "aws_iam_role" "lambda" {
  name = "${var.app_name}-fanout-lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_basic" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "lambda_policy" {
  name = "dispatcher-policy"
  role = aws_iam_role.lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["dynamodb:BatchGetItem"]
      Resource = [aws_dynamodb_table.pipeline_state.arn]
    }]
  })
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${var.app_name}-fanout"
  retention_in_days = 14
}

resource "aws_lambda_function" "fanout" {
  function_name    = "${var.app_name}-fanout"
  filename         = data.archive_file.fanout.output_path
  source_code_hash = data.archive_file.fanout.output_base64sha256
  role             = aws_iam_role.lambda.arn
  handler          = "handler.lambda_handler"
  runtime          = "python3.12"
  architectures    = ["arm64"]
  timeout          = 60

  depends_on = [aws_cloudwatch_log_group.lambda]

  environment {
    variables = {
      STATE_TABLE_NAME = aws_dynamodb_table.pipeline_state.name
      CATEGORY_CONFIGS = jsonencode(var.category_configs)
      MARKET_ROLLOUT   = jsonencode(var.market_rollout)
    }
  }
}

# ── Step Functions ─────────────────────────────────────────────────────────────
resource "aws_cloudwatch_log_group" "sfn" {
  name              = "/aws/states/${var.app_name}-dispatcher"
  retention_in_days = 30
}

resource "aws_iam_role" "sfn" {
  name = "${var.app_name}-sfn-dispatcher"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "states.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "sfn_policy" {
  name = "sfn-dispatcher-policy"
  role = aws_iam_role.sfn.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ecs:RunTask", "ecs:StopTask", "ecs:DescribeTasks"]
        Resource = ["arn:aws:ecs:*:*:task-definition/${var.task_family}:*", "arn:aws:ecs:*:*:task/*"]
      },
      {
        Effect   = "Allow"
        Action   = ["iam:PassRole"]
        Resource = [var.execution_role_arn, var.task_role_arn]
      },
      {
        Effect   = "Allow"
        Action   = ["lambda:InvokeFunction"]
        Resource = [aws_lambda_function.fanout.arn]
      },
      {
        # .sync integration — SFN creates/manages this EventBridge rule internally
        Effect   = "Allow"
        Action   = ["events:PutTargets", "events:PutRule", "events:DescribeRule"]
        Resource = ["arn:aws:events:*:*:rule/StepFunctionsGetEventsForECSTaskRule"]
      },
      {
        # The BuildWebsite state starts the website pipeline
        Effect   = "Allow"
        Action   = ["codepipeline:StartPipelineExecution"]
        Resource = [var.web_pipeline_arn]
      },
      {
        # Marks mode=periodic after each successful ECS task
        Effect   = "Allow"
        Action   = ["dynamodb:UpdateItem"]
        Resource = [aws_dynamodb_table.pipeline_state.arn]
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogDelivery", "logs:GetLogDelivery", "logs:UpdateLogDelivery",
          "logs:DeleteLogDelivery", "logs:ListLogDeliveries",
          "logs:PutResourcePolicy", "logs:DescribeResourcePolicies", "logs:DescribeLogGroups"
        ]
        Resource = ["*"]
      }
    ]
  })
}

# ── Locals: ASL building blocks ───────────────────────────────────────────────
locals {
  lambda_retry = [{
    ErrorEquals     = ["Lambda.ServiceException", "Lambda.AWSLambdaException", "Lambda.SdkClientException", "Lambda.TooManyRequestsException"]
    IntervalSeconds = 2
    MaxAttempts     = 3
    BackoffRate     = 2
  }]

  _ecs_task_params = {
    LaunchType     = "FARGATE"
    Cluster        = var.ecs_cluster_arn
    TaskDefinition = var.task_family
    NetworkConfiguration = {
      AwsvpcConfiguration = {
        Subnets        = [var.public_subnet_ids[0]]
        SecurityGroups = [var.ecs_task_sg_id]
        AssignPublicIp = "ENABLED"
      }
    }
    Overrides = {
      ContainerOverrides = [{
        Name        = "pipeline"
        "Command.$" = "$.task.command"
      }]
    }
  }

  _dynamo_set_periodic_params = {
    TableName = aws_dynamodb_table.pipeline_state.name
    Key = {
      pk = { "S.$" = "$.task.state_key" }
    }
    UpdateExpression          = "SET #m = :periodic"
    ExpressionAttributeNames  = { "#m" = "mode" }
    ExpressionAttributeValues = { ":periodic" = { "S" = "periodic" } }
  }

  task_iterator_fl = {
    StartAt = "LaunchFL"
    States = {
      LaunchFL = {
        Type           = "Task"
        Resource       = "arn:aws:states:::ecs:runTask.sync"
        TimeoutSeconds = 18000
        Parameters     = local._ecs_task_params
        ResultPath     = null
        Next           = "SetPeriodicFL"
        Catch          = [{ ErrorEquals = ["States.ALL"], ResultPath = null, Next = "EndFL" }]
      }
      SetPeriodicFL = {
        Type       = "Task"
        Resource   = "arn:aws:states:::dynamodb:updateItem"
        Parameters = local._dynamo_set_periodic_params
        ResultPath = null
        Next       = "EndFL"
        Catch      = [{ ErrorEquals = ["States.ALL"], ResultPath = null, Next = "EndFL" }]
      }
      EndFL = { Type = "Pass", End = true }
    }
  }
}

locals {
  # One group per category. Categories run in parallel; the cities of ONE category run one after another
  # (MaxConcurrency 1), so two runs of the same category never write at the same time.
  category_iterator_fl = {
    StartAt = "RunCitiesOfCategory"
    States = {
      RunCitiesOfCategory = {
        Type           = "Map"
        ItemsPath      = "$.group.items"
        MaxConcurrency = 1
        Parameters     = { "task.$" = "$$.Map.Item.Value" }
        Iterator       = local.task_iterator_fl
        ResultPath     = null
        End            = true
      }
    }
  }
}

resource "aws_sfn_state_machine" "dispatcher" {
  name     = "${var.app_name}-dispatcher"
  role_arn = aws_iam_role.sfn.arn

  logging_configuration {
    level                  = "ERROR"
    include_execution_data = true
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
  }

  definition = jsonencode({
    Comment = "FB Marketplace Great Deals — pipeline dispatcher"
    StartAt = "TaskProducer"

    States = {
      TaskProducer = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.fanout.arn
          "Payload.$"  = "$"
        }
        ResultSelector = {
          "run.$"   = "$.Payload.run"
          "tasks.$" = "$.Payload.tasks"
        }
        Retry = local.lambda_retry
        Next  = "RunFBLegacy"
      }

      RunFBLegacy = {
        Type           = "Map"
        ItemsPath      = "$.tasks.facebook_legacy"
        MaxConcurrency = 5
        Parameters     = { "group.$" = "$$.Map.Item.Value" }
        Iterator       = local.category_iterator_fl
        Next           = "RunTransform"
      }

      RunTransform = {
        Type           = "Task"
        Resource       = "arn:aws:states:::ecs:runTask.sync"
        TimeoutSeconds = 1800
        Parameters = {
          LaunchType     = "FARGATE"
          Cluster        = var.ecs_cluster_arn
          TaskDefinition = var.task_family
          NetworkConfiguration = {
            AwsvpcConfiguration = {
              Subnets        = [var.public_subnet_ids[0]]
              SecurityGroups = [var.ecs_task_sg_id]
              AssignPublicIp = "ENABLED"
            }
          }
          Overrides = {
            ContainerOverrides = [{
              Name    = "pipeline"
              Command = ["run-facebook", "transform"]
            }]
          }
        }
        ResultPath = null
        Next       = "BuildWebsite"
      }

      # Phase 6.2: the data is fresh, so start the website build (CodePipeline: CodeBuild clears the cached API answers,
      # builds the site and uploads it). The start call returns at once and the build runs on its own. If even the start
      # fails, the alert emails below must still go out, so the error is caught and the run continues. A build that
      # fails afterwards raises the CodeBuild alarm (modules/monitoring).
      BuildWebsite = {
        Type       = "Task"
        Resource   = "arn:aws:states:::aws-sdk:codepipeline:startPipelineExecution"
        Parameters = { Name = var.web_pipeline_name }
        ResultPath = null
        Next       = "RunNotify"
        Catch      = [{ ErrorEquals = ["States.ALL"], ResultPath = null, Next = "RunNotify" }]
      }

      RunNotify = {
        Type           = "Task"
        Resource       = "arn:aws:states:::ecs:runTask.sync"
        TimeoutSeconds = 900
        Parameters = {
          LaunchType     = "FARGATE"
          Cluster        = var.ecs_cluster_arn
          TaskDefinition = var.task_family
          NetworkConfiguration = {
            AwsvpcConfiguration = {
              Subnets        = [var.public_subnet_ids[0]]
              SecurityGroups = [var.ecs_task_sg_id]
              AssignPublicIp = "ENABLED"
            }
          }
          Overrides = {
            ContainerOverrides = [{
              Name    = "pipeline"
              Command = ["run-facebook", "notify"]
            }]
          }
        }
        ResultPath = null
        Next       = "EndNotify"
        Catch      = [{ ErrorEquals = ["States.ALL"], ResultPath = null, Next = "EndNotify" }]
      }

      EndNotify = { Type = "Pass", End = true }
    }
  })

  depends_on = [aws_cloudwatch_log_group.sfn]
}

# ── EventBridge Scheduler → Step Functions ─────────────────────────────────────
resource "aws_iam_role" "scheduler" {
  name = "${var.app_name}-eventbridge-scheduler"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "scheduler_invoke" {
  name = "start-step-functions"
  role = aws_iam_role.scheduler.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["states:StartExecution"]
      Resource = [aws_sfn_state_machine.dispatcher.arn]
    }]
  })
}

resource "aws_scheduler_schedule" "dispatcher" {
  name       = "${var.app_name}-dispatcher"
  group_name = "default"

  flexible_time_window { mode = "OFF" }

  # 00:00, 08:00, 16:00 Toronto time (3 runs a day, evenly spaced)
  schedule_expression          = "cron(0 */8 * * ? *)"
  schedule_expression_timezone = "America/Toronto"

  target {
    arn      = aws_sfn_state_machine.dispatcher.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = "{}"
  }
}
