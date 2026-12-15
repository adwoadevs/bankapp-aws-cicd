# creating a VPC
resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.project_name}-vpc"
  }
}

# Public subnets: for resources that must be reachable from the internet,
# such as the bastion host and the load balancer.
resource "aws_subnet" "public" {
  count             = length(var.public_subnet_cidrs)
  vpc_id            = aws_vpc.main.id
  cidr_block        = var.public_subnet_cidrs[count.index]
  availability_zone = var.availability_zones[count.index]

  tags = {
    Name = "${var.project_name}-public-${var.availability_zones[count.index]}"
  }
}

# Private subnets: for servers that must not be reachable from the internet,
# such as Jenkins, SonarQube, Nexus, Ansible and the Docker hosts.
resource "aws_subnet" "private" {
  count             = length(var.private_subnet_cidrs)
  vpc_id            = aws_vpc.main.id
  cidr_block        = var.private_subnet_cidrs[count.index]
  availability_zone = var.availability_zones[count.index]

  tags = {
    Name = "${var.project_name}-private-${var.availability_zones[count.index]}"
  }
}

# creating internet gateway
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "${var.project_name}-igw"
  }
}

# creating route table for public subnets
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
  tags = {
    Name = "${var.project_name}-public-rt"
  }
}

# associating public subnets with the public route table
resource "aws_route_table_association" "public" {
  count          = length(var.public_subnet_cidrs)
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# creating route table for private subnets
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main.id
  }
  tags = {
    Name = "${var.project_name}-private-rt"
  }
}

# associating private subnets with the private route table
resource "aws_route_table_association" "private" {
  count          = length(var.private_subnet_cidrs)
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

#creating elastic IP for NAT gateway
resource "aws_eip" "nat" {
  domain     = "vpc"
  depends_on = [aws_internet_gateway.main]
  tags = {
    Name = "${var.project_name}-nat-eip"
  }
}

#creating NAT gateway
resource "aws_nat_gateway" "main" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id
  depends_on    = [aws_internet_gateway.main]

  tags = {
    Name = "${var.project_name}-nat-gateway"
  }
}

# SSH key pair for logging in to the servers. Only the public key is sent
# to AWS; the private key stays in ~/.ssh on the admin's machine.
resource "aws_key_pair" "main" {
  key_name   = "${var.project_name}-key"
  public_key = file(pathexpand("~/.ssh/bankapp-key.pub"))

  tags = {
    Name = "${var.project_name}-key"
  }
}

# Latest official Red Hat Enterprise Linux 9 image, published by Red Hat.
data "aws_ami" "rhel" {
  most_recent = true
  owners      = ["309956199498"]

  filter {
    name   = "name"
    values = ["RHEL-9.*_HVM-*-x86_64-*Hourly2-GP3"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
}

# IAM role for the EC2 servers, so they can be reached with
# AWS Systems Manager Session Manager without opening extra ports.
resource "aws_iam_role" "ec2" {
  name = "${var.project_name}-ec2-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name = "${var.project_name}-ec2-role"
  }
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ec2" {
  name = "${var.project_name}-ec2-profile"
  role = aws_iam_role.ec2.name
}

# Security group for the bastion host: SSH from the admin IP only.
resource "aws_security_group" "bastion" {
  name        = "${var.project_name}-bastion-sg"
  description = "Bastion host - SSH from admin IP only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "SSH from admin IP"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.admin_cidr]
  }

  egress {
    description = "All outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-bastion-sg"
  }
}

# Security group for Jenkins: SSH and web UI from the bastion only.
resource "aws_security_group" "jenkins" {
  name        = "${var.project_name}-jenkins-sg"
  description = "Jenkins - SSH and web UI from bastion only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "SSH from bastion"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion.id]
  }

  ingress {
    description     = "Jenkins web UI from the load balancer and bastion (SSH tunnel)"
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion.id, aws_security_group.alb.id]
  }

  ingress {
    description = "SonarQube webhook to Jenkins (quality gate result)"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = [var.private_subnet_cidrs[1]]
  }

  egress {
    description = "All outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-jenkins-sg"
  }
}

# Security group for SonarQube: web UI and API for Jenkins and the bastion.
resource "aws_security_group" "sonarqube" {
  name        = "${var.project_name}-sonarqube-sg"
  description = "SonarQube - SSH from bastion, web UI from Jenkins and bastion"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "SSH from bastion"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion.id]
  }

  ingress {
    description     = "SonarQube web UI and API from Jenkins, the load balancer, and bastion"
    from_port       = 9000
    to_port         = 9000
    protocol        = "tcp"
    security_groups = [aws_security_group.jenkins.id, aws_security_group.bastion.id, aws_security_group.alb.id]
  }

  egress {
    description = "All outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-sonarqube-sg"
  }
}

# Security group for Ansible: SSH from the bastion only.
resource "aws_security_group" "ansible" {
  name        = "${var.project_name}-ansible-sg"
  description = "Ansible - SSH from bastion only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "SSH from bastion"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion.id]
  }

  egress {
    description = "All outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-ansible-sg"
  }
}

# Security group for the Docker hosts (stage and prod): SSH from the bastion
# and Ansible, and the application port from the bastion for testing.
resource "aws_security_group" "docker" {
  name        = "${var.project_name}-docker-sg"
  description = "Docker hosts - SSH from bastion and Ansible, app port from bastion"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "SSH from bastion and Ansible"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion.id, aws_security_group.ansible.id]
  }

  ingress {
    description     = "BankApp from the load balancer and bastion (SSH tunnel)"
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion.id, aws_security_group.alb.id]
  }

  egress {
    description = "All outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-docker-sg"
  }
}

# Security group for Nexus: web UI and Maven repositories on 8081, Docker
# registry on 8085. Only Jenkins, Ansible, the Docker hosts and the bastion can connect.
resource "aws_security_group" "nexus" {
  name        = "${var.project_name}-nexus-sg"
  description = "Nexus - UI and repositories from Jenkins, Ansible, Docker hosts and bastion"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "SSH from bastion"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.bastion.id]
  }

  ingress {
    description     = "Nexus web UI and Maven repositories"
    from_port       = 8081
    to_port         = 8081
    protocol        = "tcp"
    security_groups = [aws_security_group.jenkins.id, aws_security_group.docker.id, aws_security_group.bastion.id, aws_security_group.ansible.id, aws_security_group.alb.id]
  }

  ingress {
    description     = "Docker registry (push from Ansible, pull from Docker hosts)"
    from_port       = 8085
    to_port         = 8085
    protocol        = "tcp"
    security_groups = [aws_security_group.docker.id, aws_security_group.ansible.id]
  }

  egress {
    description = "All outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-nexus-sg"
  }
}

# Security group for the load balancer: HTTPS and HTTP from anywhere, because
# the BankApp is public. Access to stage and the tools is limited to approved
# IPs by the listener rules, not here.
resource "aws_security_group" "alb" {
  name        = "${var.project_name}-alb-sg"
  description = "Load balancer - HTTP and HTTPS from the internet"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "HTTPS from the internet"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTP from the internet (redirected to HTTPS)"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "To the servers inside the VPC"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.vpc_cidr]
  }

  tags = {
    Name = "${var.project_name}-alb-sg"
  }
}

# Bastion host: the only server reachable from the internet, used to
# reach the private servers. SSH is limited to the admin IP.
resource "aws_instance" "bastion" {
  ami                         = data.aws_ami.rhel.id
  instance_type               = "t3.small"
  subnet_id                   = aws_subnet.public[0].id
  vpc_security_group_ids      = [aws_security_group.bastion.id]
  key_name                    = aws_key_pair.main.key_name
  iam_instance_profile        = aws_iam_instance_profile.ec2.name
  associate_public_ip_address = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    encrypted   = true
  }

  user_data = file("${path.module}/user_data/bastion.sh")
  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name = "${var.project_name}-bastion"
  }
}

# IAM role for Jenkins: Session Manager access, plus permission to run
# commands on the Ansible server only (SSM Run Command), so the pipeline can
# start the Ansible playbooks without any SSH key on Jenkins.
resource "aws_iam_role" "jenkins" {
  name = "${var.project_name}-jenkins-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name = "${var.project_name}-jenkins-role"
  }
}

resource "aws_iam_role_policy_attachment" "jenkins_ssm" {
  role       = aws_iam_role.jenkins.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "jenkins_run_ansible" {
  name = "run-commands-on-ansible"
  role = aws_iam_role.jenkins.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Send a shell command, but only to the Ansible server.
        Effect = "Allow"
        Action = "ssm:SendCommand"
        Resource = [
          aws_instance.ansible.arn,
          "arn:aws:ssm:*::document/AWS-RunShellScript"
        ]
      },
      {
        # Read back the result and output of the command it sent.
        Effect   = "Allow"
        Action   = ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "jenkins" {
  name = "${var.project_name}-jenkins-profile"
  role = aws_iam_role.jenkins.name
}

# Jenkins server: runs the CI/CD pipeline. Private subnet, no public IP;
# reached through the bastion or Session Manager.
resource "aws_instance" "jenkins" {
  ami                    = data.aws_ami.rhel.id
  instance_type          = "t3.medium"
  subnet_id              = aws_subnet.private[0].id
  vpc_security_group_ids = [aws_security_group.jenkins.id]
  key_name               = aws_key_pair.main.key_name
  iam_instance_profile   = aws_iam_instance_profile.jenkins.name

  # Require IMDSv2 tokens for the instance metadata service.
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
  }

  user_data = templatefile("${path.module}/user_data/jenkins.sh", {
    nexus_address       = aws_instance.nexus.private_ip
    sonarqube_address   = aws_instance.sonarqube.private_ip
    ansible_instance_id = aws_instance.ansible.id
  })

  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name = "${var.project_name}-jenkins"
  }
}

# SonarQube server: code quality and security analysis. Runs SonarQube and
# PostgreSQL in Docker. Private subnet in the second availability zone.
resource "aws_instance" "sonarqube" {
  ami                    = data.aws_ami.rhel.id
  instance_type          = "t3.large"
  subnet_id              = aws_subnet.private[1].id
  vpc_security_group_ids = [aws_security_group.sonarqube.id]
  key_name               = aws_key_pair.main.key_name
  iam_instance_profile   = aws_iam_instance_profile.ec2.name

  # Require IMDSv2 tokens for the instance metadata service.
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
  }

  user_data = file("${path.module}/user_data/sonarqube.sh")

  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name = "${var.project_name}-sonarqube"
  }
}

# Holds the Ansible server's public SSH key. The Ansible server writes its key
# here at first boot; the Docker hosts read it and allow it to log in.
# Terraform creates it with a placeholder so it is removed on destroy and a key
# from a previous session is never reused.
resource "aws_ssm_parameter" "ansible_public_key" {
  name        = "/${var.project_name}/ansible/public-key"
  description = "Public SSH key of the Ansible server, read by the Docker hosts"
  type        = "String"
  value       = "pending"

  # The Ansible server replaces the value at boot; Terraform must not change it back.
  lifecycle {
    ignore_changes = [value]
  }

  tags = {
    Name = "${var.project_name}-ansible-public-key"
  }
}

# IAM role for the Ansible server: Session Manager access, plus permission to
# write its public key to the one Parameter Store entry above (least privilege).
resource "aws_iam_role" "ansible" {
  name = "${var.project_name}-ansible-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name = "${var.project_name}-ansible-role"
  }
}

resource "aws_iam_role_policy_attachment" "ansible_ssm" {
  role       = aws_iam_role.ansible.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "ansible_public_key" {
  name = "write-ansible-public-key"
  role = aws_iam_role.ansible.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ssm:PutParameter"
        Resource = aws_ssm_parameter.ansible_public_key.arn
      }
    ]
  })
}

# Lets Ansible read the Nexus jenkins password, to log in and push images.
resource "aws_iam_role_policy" "ansible_read_nexus_secret" {
  name = "read-nexus-jenkins-secret"
  role = aws_iam_role.ansible.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = data.aws_secretsmanager_secret.nexus["jenkins"].arn
      }
    ]
  })
}

resource "aws_iam_instance_profile" "ansible" {
  name = "${var.project_name}-ansible-profile"
  role = aws_iam_role.ansible.name
}

# Ansible server: configures the Docker hosts and deploys the BankApp
# containers. Private subnet, no public IP; uses its own IAM role.
resource "aws_instance" "ansible" {
  ami                    = data.aws_ami.rhel.id
  instance_type          = "t3.small"
  subnet_id              = aws_subnet.private[0].id
  vpc_security_group_ids = [aws_security_group.ansible.id]
  key_name               = aws_key_pair.main.key_name
  iam_instance_profile   = aws_iam_instance_profile.ansible.name

  # Require IMDSv2 tokens for the instance metadata service.
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    # Trivy's vulnerability databases (over 1 GB) plus Docker images filled
    # the default 10 GB disk.
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
  }

  user_data = templatefile("${path.module}/user_data/ansible.sh", {
    nexus_address = aws_instance.nexus.private_ip
    stage_address = aws_instance.docker["stage"].private_ip
    prod_address  = aws_instance.docker["prod"].private_ip
  })

  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name = "${var.project_name}-ansible"
  }
}

# IAM roles for the Docker hosts, one per environment, so the stage host cannot
# read prod's secrets and the prod host cannot read stage's. Each role has
# Session Manager access, plus permission to read the Ansible public key and
# the Nexus docker-pull password (least privilege).
resource "aws_iam_role" "docker" {
  for_each = toset(["stage", "prod"])

  name = "${var.project_name}-docker-${each.key}-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name        = "${var.project_name}-docker-${each.key}-role"
    Environment = each.key
  }
}

resource "aws_iam_role_policy_attachment" "docker_ssm" {
  for_each = aws_iam_role.docker

  role       = each.value.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "docker_read_ansible_key" {
  for_each = aws_iam_role.docker

  name = "read-ansible-public-key"
  role = each.value.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = aws_ssm_parameter.ansible_public_key.arn
      }
    ]
  })
}

# Lets the Docker hosts read the Nexus docker-pull password, to log in and pull images.
resource "aws_iam_role_policy" "docker_read_nexus_secret" {
  for_each = aws_iam_role.docker

  name = "read-nexus-docker-pull-secret"
  role = each.value.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = data.aws_secretsmanager_secret.nexus["docker-pull"].arn
      }
    ]
  })
}

resource "aws_iam_instance_profile" "docker" {
  for_each = aws_iam_role.docker

  name = "${var.project_name}-docker-${each.key}-profile"
  role = each.value.name
}

# Docker hosts: run the BankApp containers. One for stage (first private
# subnet) and one for prod (second private subnet). No public IPs.
resource "aws_instance" "docker" {
  for_each = {
    stage = aws_subnet.private[0].id
    prod  = aws_subnet.private[1].id
  }

  ami                    = data.aws_ami.rhel.id
  instance_type          = "t3.small"
  subnet_id              = each.value
  vpc_security_group_ids = [aws_security_group.docker.id]
  key_name               = aws_key_pair.main.key_name
  iam_instance_profile   = aws_iam_instance_profile.docker[each.key].name

  # Require IMDSv2 tokens for the instance metadata service.
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 20
    encrypted   = true
  }

  user_data = templatefile("${path.module}/user_data/docker_host.sh", {
    environment           = each.key
    ansible_key_parameter = aws_ssm_parameter.ansible_public_key.name
    nexus_address         = aws_instance.nexus.private_ip
  })

  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name        = "${var.project_name}-${each.key}"
    Environment = each.key
  }
}

# The three Nexus passwords. They are created outside Terraform so they stay
# the same across rebuilds. This data source reads only each secret's details
# (such as its ARN), never the password, so no password is stored in state.
data "aws_secretsmanager_secret" "nexus" {
  for_each = toset(["admin", "jenkins", "docker-pull"])
  name     = "${var.project_name}/nexus/${each.key}-password"
}

# IAM role for the Nexus server: Session Manager access, plus permission to
# read only the three Nexus secrets (least privilege).
resource "aws_iam_role" "nexus" {
  name = "${var.project_name}-nexus-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name = "${var.project_name}-nexus-role"
  }
}

resource "aws_iam_role_policy_attachment" "nexus_ssm" {
  role       = aws_iam_role.nexus.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "nexus_read_secrets" {
  name = "read-nexus-secrets"
  role = aws_iam_role.nexus.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = [for secret in data.aws_secretsmanager_secret.nexus : secret.arn]
      }
    ]
  })
}

resource "aws_iam_instance_profile" "nexus" {
  name = "${var.project_name}-nexus-profile"
  role = aws_iam_role.nexus.name
}

# Nexus server: stores build artifacts and Docker images. Runs Nexus in Docker
# and configures itself on every boot. Private subnet, no public IP.
resource "aws_instance" "nexus" {
  ami                    = data.aws_ami.rhel.id
  instance_type          = "t3.large"
  subnet_id              = aws_subnet.private[1].id
  vpc_security_group_ids = [aws_security_group.nexus.id]
  key_name               = aws_key_pair.main.key_name
  iam_instance_profile   = aws_iam_instance_profile.nexus.name

  # Require IMDSv2 tokens for the instance metadata service.
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 50
    encrypted   = true
  }

  # file(), not templatefile(): the script uses ${...} for its own shell variables.
  user_data = file("${path.module}/user_data/nexus.sh")

  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name = "${var.project_name}-nexus"
  }
}

# Application load balancer: the single public entry point for the BankApp
# and the tools. It sits in both public subnets; the servers stay private.
resource "aws_lb" "main" {
  name               = "${var.project_name}-alb"
  load_balancer_type = "application"
  internal           = false
  subnets            = aws_subnet.public[*].id
  security_groups    = [aws_security_group.alb.id]

  # Drop requests with malformed headers instead of passing them on.
  drop_invalid_header_fields = true

  tags = {
    Name = "${var.project_name}-alb"
  }
}

# What the load balancer serves: one entry per subdomain, with the server,
# its port and the page used as a health check.
locals {
  alb_targets = {
    bankapp = { instance = aws_instance.docker["prod"].id, port = 8080, health_path = "/actuator/health" }
    stage   = { instance = aws_instance.docker["stage"].id, port = 8080, health_path = "/actuator/health" }
    jenkins = { instance = aws_instance.jenkins.id, port = 8080, health_path = "/login" }
    sonar   = { instance = aws_instance.sonarqube.id, port = 9000, health_path = "/api/system/status" }
    nexus   = { instance = aws_instance.nexus.id, port = 8081, health_path = "/service/rest/v1/status" }
  }
}

# One target group per subdomain, each with its own health check.
resource "aws_lb_target_group" "main" {
  for_each = local.alb_targets

  name     = "${var.project_name}-${each.key}-tg"
  port     = each.value.port
  protocol = "HTTP"
  vpc_id   = aws_vpc.main.id

  # Wait 30 seconds (instead of 5 minutes) for open requests to finish when
  # a server is removed, so deploys and destroys are quicker.
  deregistration_delay = 30

  health_check {
    path                = each.value.health_path
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = {
    Name = "${var.project_name}-${each.key}-tg"
  }
}

# Puts each server into its target group.
resource "aws_lb_target_group_attachment" "main" {
  for_each = local.alb_targets

  target_group_arn = aws_lb_target_group.main[each.key].arn
  target_id        = each.value.instance
  port             = each.value.port
}

# Who may use each subdomain. The BankApp is public; stage and the tools only
# accept the admin IP. Stage also accepts the NAT gateway's IP, so the
# pipeline (Jenkins, in a private subnet) can test stage through its URL.
locals {
  alb_allowed_ips = {
    stage   = [var.admin_cidr, "${aws_eip.nat.public_ip}/32"]
    jenkins = [var.admin_cidr]
    sonar   = [var.admin_cidr]
    nexus   = [var.admin_cidr]
  }
}

# HTTP listener: sends every request to HTTPS.
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      protocol    = "HTTPS"
      port        = "443"
      status_code = "HTTP_301"
    }
  }
}

# HTTPS listener with the ACM certificate. Uses the validated certificate,
# so Terraform waits until it is Issued. TLS 1.2 and 1.3 only.
resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate_validation.main.certificate_arn

  # Any name without a rule below gets a plain 404.
  default_action {
    type = "fixed-response"

    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }
}

# One rule per subdomain: match the name, and for stage and the tools also
# the visitor's IP, then forward to that target group.
resource "aws_lb_listener_rule" "main" {
  for_each = local.alb_targets

  listener_arn = aws_lb_listener.https.arn
  priority     = index(keys(local.alb_targets), each.key) + 1

  condition {
    host_header {
      values = ["${each.key}.${var.domain_name}"]
    }
  }

  # Only added for names listed in alb_allowed_ips.
  dynamic "condition" {
    for_each = contains(keys(local.alb_allowed_ips), each.key) ? [1] : []
    content {
      source_ip {
        values = local.alb_allowed_ips[each.key]
      }
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.main[each.key].arn
  }
}

# DNS records: each subdomain points to the load balancer. Alias records are
# free in Route 53 and follow the load balancer if its IP addresses change.
resource "aws_route53_record" "alb" {
  for_each = local.alb_targets

  zone_id = data.aws_route53_zone.main.zone_id
  name    = "${each.key}.${var.domain_name}"
  type    = "A"

  alias {
    name                   = aws_lb.main.dns_name
    zone_id                = aws_lb.main.zone_id
    evaluate_target_health = true
  }
}

# DNS and HTTPS: the hosted zone is created outside Terraform (so its
# nameservers never change); Terraform only looks it up.
data "aws_route53_zone" "main" {
  name = var.domain_name
}

# SSL/TLS certificate for the domain and every subdomain (*.domain), such as
# bankapp, jenkins, sonar and nexus. Free with ACM, renewed automatically.
# Must be in the same region as the load balancer (eu-west-3).
resource "aws_acm_certificate" "main" {
  domain_name               = var.domain_name
  subject_alternative_names = ["*.${var.domain_name}"]
  validation_method         = "DNS"

  # When the certificate is replaced, create the new one before deleting the
  # old one, so the load balancer is never left without a certificate.
  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name = "${var.project_name}-certificate"
  }
}

# DNS records ACM asks for, to prove we own the domain.
resource "aws_route53_record" "certificate_validation" {
  for_each = {
    for option in aws_acm_certificate.main.domain_validation_options : option.domain_name => {
      name   = option.resource_record_name
      type   = option.resource_record_type
      record = option.resource_record_value
    }
  }

  zone_id = data.aws_route53_zone.main.zone_id
  name    = each.value.name
  type    = each.value.type
  records = [each.value.record]
  ttl     = 300

  # The domain and the wildcard ask for the same record, so the second one
  # is allowed to overwrite the first instead of failing.
  allow_overwrite = true
}

# Waits until ACM has checked the records and the certificate is Issued.
resource "aws_acm_certificate_validation" "main" {
  certificate_arn         = aws_acm_certificate.main.arn
  validation_record_fqdns = [for record in aws_route53_record.certificate_validation : record.fqdn]
}