output "vpc_id" {
  description = "ID of the VPC"
  value       = aws_vpc.main.id
}

output "public_subnet_ids" {
  description = "IDs of the public subnets"
  value       = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  description = "IDs of the private subnets"
  value       = aws_subnet.private[*].id
}

output "nat_gateway_public_ip" {
  description = "Public IP address the private servers use to reach the internet"
  value       = aws_eip.nat.public_ip
}

output "bastion_public_ip" {
  description = "Public IP address of the bastion host"
  value       = aws_instance.bastion.public_ip
}

output "jenkins_private_ip" {
  description = "Private IP address of the Jenkins server"
  value       = aws_instance.jenkins.private_ip
}

output "sonarqube_private_ip" {
  description = "Private IP address of the SonarQube server"
  value       = aws_instance.sonarqube.private_ip
}

output "ansible_private_ip" {
  description = "Private IP address of the Ansible server"
  value       = aws_instance.ansible.private_ip
}

output "docker_host_private_ips" {
  description = "Private IP addresses of the Docker hosts, by environment"
  value       = { for env, host in aws_instance.docker : env => host.private_ip }
}

output "nexus_private_ip" {
  description = "Private IP address of the Nexus server"
  value       = aws_instance.nexus.private_ip
}

output "app_urls" {
  description = "HTTPS addresses of the BankApp, stage and the tools"
  value       = { for name, _ in local.alb_targets : name => "https://${name}.${var.domain_name}" }
}