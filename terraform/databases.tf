# Databases: Amazon RDS for MySQL, one for stage and one for prod. Private,
# encrypted, reachable only from the Docker hosts and the Ansible server.

# Stage is a single instance. Prod is Multi-AZ: RDS keeps a standby copy in the
# other availability zone and fails over to it automatically.
locals {
  databases = {
    stage = { multi_az = false }
    prod  = { multi_az = true }
  }

  # Each environment has two database users besides the master user:
  # app     - used by the running BankApp: read and write data only
  # migrate - used by Flyway at startup: may create and change tables
  db_users = {
    for pair in setproduct(keys(local.databases), ["app", "migrate"]) :
    "${pair[0]}-${pair[1]}" => { environment = pair[0], user = pair[1] }
  }
}

# The private subnets the databases may use, one in each availability zone.
resource "aws_db_subnet_group" "main" {
  name        = "${var.project_name}-db-subnets"
  description = "Private subnets for the BankApp databases"
  subnet_ids  = aws_subnet.private[*].id

  tags = {
    Name = "${var.project_name}-db-subnets"
  }
}

# Security group for the databases: MySQL from the Docker hosts (the app) and
# the Ansible server (creates the database users). No other access.
resource "aws_security_group" "database" {
  name        = "${var.project_name}-database-sg"
  description = "RDS MySQL - from Docker hosts and Ansible only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "MySQL from the Docker hosts and Ansible"
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.docker.id, aws_security_group.ansible.id]
  }

  tags = {
    Name = "${var.project_name}-database-sg"
  }
}

# MySQL settings: only encrypted (TLS) connections are accepted, and queries
# slower than 1 second are written to the slow query log.
resource "aws_db_parameter_group" "main" {
  name        = "${var.project_name}-mysql84"
  family      = "mysql8.4"
  description = "BankApp MySQL 8.4 settings"

  parameter {
    name  = "require_secure_transport"
    value = "1"
  }

  parameter {
    name  = "slow_query_log"
    value = "1"
  }

  parameter {
    name  = "long_query_time"
    value = "1"
  }
}

resource "aws_db_instance" "main" {
  for_each = local.databases

  identifier     = "${var.project_name}-${each.key}-db"
  engine         = "mysql"
  engine_version = "8.4"
  instance_class = "db.t4g.micro"
  multi_az       = each.value.multi_az

  # Storage: encrypted, grows automatically from 20 GB up to 50 GB.
  storage_type          = "gp3"
  allocated_storage     = 20
  max_allocated_storage = 50
  storage_encrypted     = true

  # The database the app uses. Flyway creates the tables in it.
  db_name = "bankapp"

  # Master user. RDS creates the password, stores it in Secrets Manager and
  # rotates it. It is never written in code or in the Terraform state.
  username                    = "bankapp_admin"
  manage_master_user_password = true

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.database.id]
  parameter_group_name   = aws_db_parameter_group.main.name
  publicly_accessible    = false

  # Daily backups kept for 7 days, and the error and slow query logs sent to
  # CloudWatch Logs. Times are UTC.
  backup_retention_period         = 7
  backup_window                   = "02:00-03:00"
  maintenance_window              = "sun:03:30-sun:04:30"
  copy_tags_to_snapshot           = true
  enabled_cloudwatch_logs_exports = ["error", "slowquery"]
  auto_minor_version_upgrade      = true

  # The environment is destroyed after each session, so no final snapshot and
  # no deletion protection. A real production database would have both.
  skip_final_snapshot = true
  deletion_protection = false
  apply_immediately   = true

  tags = {
    Name        = "${var.project_name}-${each.key}-db"
    Environment = each.key
  }
}

# Passwords for the app and migrate users, created by Secrets Manager. They are
# ephemeral in Terraform: written to the secret but never stored in the state.
ephemeral "aws_secretsmanager_random_password" "db_user" {
  for_each = local.db_users

  password_length     = 32
  exclude_punctuation = true
}

resource "aws_secretsmanager_secret" "db_user" {
  for_each = local.db_users

  name        = "${var.project_name}/${each.value.environment}/db-${each.value.user}-password"
  description = "Password of the bankapp_${each.value.user} MySQL user on the ${each.value.environment} database"

  # Deleted straight away on destroy, so the same name can be used on the next build.
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "db_user" {
  for_each = local.db_users

  secret_id                = aws_secretsmanager_secret.db_user[each.key].id
  secret_string_wo         = ephemeral.aws_secretsmanager_random_password.db_user[each.key].random_password
  secret_string_wo_version = 1
}

# Lets each Docker host read the app and migrate passwords of its own
# environment only, to start the BankApp.
resource "aws_iam_role_policy" "docker_read_db_secrets" {
  for_each = aws_iam_role.docker

  name = "read-db-user-secrets"
  role = each.value.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = [for key, secret in aws_secretsmanager_secret.db_user : secret.arn if local.db_users[key].environment == each.key]
      }
    ]
  })
}

# Lets the Ansible server find the databases, and read the master password and
# the user passwords, to create the app and migrate users.
resource "aws_iam_role_policy" "ansible_manage_db_users" {
  name = "manage-db-users"
  role = aws_iam_role.ansible.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "rds:DescribeDBInstances"
        Resource = [for db in aws_db_instance.main : db.arn]
      },
      {
        Effect = "Allow"
        Action = "secretsmanager:GetSecretValue"
        Resource = concat(
          [for db in aws_db_instance.main : db.master_user_secret[0].secret_arn],
          [for secret in aws_secretsmanager_secret.db_user : secret.arn]
        )
      }
    ]
  })
}

# Monitoring: CloudWatch alarms and a dashboard for both databases. RDS sends
# these metrics to CloudWatch every minute; the alarms check 5-minute periods.
locals {
  db_alarms = {
    high-cpu = {
      description = "CPU above 80% for 5 minutes"
      metric      = "CPUUtilization"
      statistic   = "Average"
      operator    = "GreaterThanThreshold"
      threshold   = 80
      periods     = 1
    }
    low-storage = {
      description = "Less than 2 GB of free storage"
      metric      = "FreeStorageSpace"
      statistic   = "Minimum"
      operator    = "LessThanThreshold"
      threshold   = 2000000000
      periods     = 1
    }
    high-connections = {
      description = "More than 60 connections for 5 minutes"
      metric      = "DatabaseConnections"
      statistic   = "Maximum"
      operator    = "GreaterThanThreshold"
      threshold   = 60
      periods     = 1
    }
    high-read-latency = {
      description = "Read latency above 20 ms for 5 minutes"
      metric      = "ReadLatency"
      statistic   = "Average"
      operator    = "GreaterThanThreshold"
      threshold   = 0.02
      periods     = 1
    }
    high-write-latency = {
      description = "Write latency above 20 ms for 5 minutes"
      metric      = "WriteLatency"
      statistic   = "Average"
      operator    = "GreaterThanThreshold"
      threshold   = 0.02
      periods     = 1
    }
  }

  # One alarm for every database and every check above: 2 x 5 = 10 alarms.
  db_alarm_list = {
    for pair in setproduct(keys(local.databases), keys(local.db_alarms)) :
    "${pair[0]}-${pair[1]}" => merge(local.db_alarms[pair[1]], { database = pair[0], check = pair[1] })
  }
}

resource "aws_cloudwatch_metric_alarm" "database" {
  for_each = local.db_alarm_list

  alarm_name          = "${var.project_name}-${each.value.database}-db-${each.value.check}"
  alarm_description   = "${each.value.database} database: ${each.value.description}"
  namespace           = "AWS/RDS"
  metric_name         = each.value.metric
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main[each.value.database].identifier }
  statistic           = each.value.statistic
  period              = 300
  evaluation_periods  = each.value.periods
  comparison_operator = each.value.operator
  threshold           = each.value.threshold

  # Email the admin when the alarm goes off and when it clears.
  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}


# Dashboard: CPU, connections, read and write latency, and free storage for
# stage and prod side by side.
resource "aws_cloudwatch_dashboard" "database" {
  dashboard_name = "${var.project_name}-databases"

  dashboard_body = jsonencode({
    widgets = [
      for index, metric in ["CPUUtilization", "DatabaseConnections", "ReadLatency", "WriteLatency", "FreeStorageSpace"] : {
        type   = "metric"
        x      = (index % 2) * 12
        y      = floor(index / 2) * 6
        width  = 12
        height = 6
        properties = {
          title  = metric
          region = "eu-west-3"
          stat   = "Average"
          period = 300
          metrics = [
            for name, db in aws_db_instance.main : ["AWS/RDS", metric, "DBInstanceIdentifier", db.identifier, { label = name }]
          ]
        }
      }
    ]
  })
}