resource "aws_db_subnet_group" "main" {
  name       = "${var.app_name}-aurora"
  subnet_ids = var.public_subnet_ids
}

resource "aws_rds_cluster" "main" {
  cluster_identifier     = "${var.app_name}-aurora"
  engine                 = "aurora-postgresql"
  engine_version         = "16.14"
  database_name          = var.db_name
  master_username        = var.db_master_username
  master_password        = var.db_master_password
  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [var.aurora_sg_id]
  skip_final_snapshot    = true
  deletion_protection    = false
  storage_encrypted      = true
  enable_http_endpoint = true

  serverlessv2_scaling_configuration {
    min_capacity = 0
    max_capacity = 1
  }
}

resource "aws_rds_cluster_instance" "main" {
  identifier          = "${var.app_name}-aurora-1"
  cluster_identifier  = aws_rds_cluster.main.id
  instance_class      = "db.serverless"
  engine              = aws_rds_cluster.main.engine
  engine_version      = aws_rds_cluster.main.engine_version
  # Private: no public address (it would cost $0.005 an hour). Only the ECS tasks and the API Lambda reach the database,
  # from inside the VPC. For manual SQL use the console Query Editor (see infra/terraform/README.md).
  publicly_accessible = false
  # apply the change now instead of at the next maintenance window
  apply_immediately = true
}
