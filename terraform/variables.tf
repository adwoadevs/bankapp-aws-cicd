variable "project_name" {
  description = "Name used as a prefix in resource names"
  type        = string
  default     = "bankapp"
}

variable "vpc_cidr" {
  description = "IP address range for the whole VPC"
  type        = string
  default     = "10.0.0.0/16"
}

variable "availability_zones" {
  description = "Availability zones to spread subnets across"
  type        = list(string)
  default     = ["eu-west-3a", "eu-west-3b"]
}

variable "public_subnet_cidrs" {
  description = "IP ranges for the public subnets, one per availability zone"
  type        = list(string)
  default     = ["10.0.1.0/24", "10.0.2.0/24"]
}

variable "private_subnet_cidrs" {
  description = "IP ranges for the private subnets, one per availability zone"
  type        = list(string)
  default     = ["10.0.11.0/24", "10.0.12.0/24"]
}

variable "admin_cidr" {
  description = "IP range allowed to SSH to the bastion host"
  type        = string
}

variable "domain_name" {
  description = "Domain for the project. The Route 53 hosted zone for it is created outside Terraform."
  type        = string
  default     = "elidevops.xyz"
}

variable "alert_email" {
  description = "Email address that receives the CloudWatch alarm notifications. Set in terraform.tfvars, which is not committed."
  type        = string
}