resource "aws_cloudwatch_log_group" "ecs" {
  name              = "/ecs/${var.app_name}"
  retention_in_days = 30
}

resource "aws_ecs_cluster" "main" {
  name = var.app_name
}

# Execution role — used by the ECS agent to pull images and inject the SSM parameters as environment variables
resource "aws_iam_role" "execution" {
  name = "${var.app_name}-ecs-execution"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "execution_base" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "execution_secrets" {
  name = "parameters-read"
  role = aws_iam_role.execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["ssm:GetParameters"]
      Resource = [
        var.db_url_parameter_arn,
        var.apify_token_parameter_arn,
        var.gemini_api_key_parameter_arn,
      ]
    }]
  })
}

# Task role — what the running container itself is allowed to do
resource "aws_iam_role" "task" {
  name = "${var.app_name}-ecs-task"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# The notify stage publishes the deal digest email through this SNS topic.
resource "aws_iam_role_policy" "task_sns_publish" {
  name = "deal-alerts-publish"
  role = aws_iam_role.task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["sns:Publish"]
      Resource = [var.deal_alerts_topic_arn]
    }]
  })
}

resource "aws_ecs_task_definition" "pipeline" {
  family                   = "${var.app_name}-pipeline"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "ARM64"
  }

  container_definitions = jsonencode([{
    name      = "pipeline"
    image     = "${var.ecr_repository_url}:latest"
    essential = true

    # Default command shows help; Lambda always overrides this with the real subcommand
    command = ["--help"]

    secrets = [
      {
        name      = "DATABASE_URL"
        valueFrom = var.db_url_parameter_arn
      },
      {
        name      = "APIFY_API_TOKEN"
        valueFrom = var.apify_token_parameter_arn
      },
      {
        name      = "GEMINI_API_KEY"
        valueFrom = var.gemini_api_key_parameter_arn
      }
    ]

    environment = [
      { name = "DEAL_ALERTS_TOPIC_ARN", value = var.deal_alerts_topic_arn },
      { name = "AWS_DEFAULT_REGION", value = var.region },
    ]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.ecs.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "pipeline"
      }
    }
  }])
}
