#!/bin/bash
# Ansible server first-boot script: hardens SSH, installs the SSM agent,
# Ansible, Docker and the AWS CLI, then creates the SSH key Ansible uses to log in
# to the Docker hosts and publishes its public half to Parameter Store.
set -euxo pipefail

# Hostname, so the server is easy to recognise in the terminal prompt.
hostnamectl set-hostname bankapp-ansible

# Keep the hostname when cloud-init runs again.
echo "preserve_hostname: true" > /etc/cloud/cloud.cfg.d/99_hostname.cfg

# SSH: keys only, no root login, limit login attempts.
cat > /etc/ssh/sshd_config.d/10-hardening.conf <<'EOF'
PasswordAuthentication no
PermitRootLogin no
MaxAuthTries 3
X11Forwarding no
EOF
systemctl reload sshd

# AWS Systems Manager agent, for Session Manager and Run Command.
dnf install -y https://s3.eu-west-3.amazonaws.com/amazon-ssm-eu-west-3/latest/linux_amd64/amazon-ssm-agent.rpm
systemctl enable --now amazon-ssm-agent

# Ansible (included in RHEL 9), unzip (for the AWS CLI installer) and Git
# (to download the playbooks).
dnf install -y ansible-core unzip git

# Ansible collection with the modules for managing Docker containers.
runuser -u ec2-user -- ansible-galaxy collection install community.docker

# Trivy, used by the image playbook to scan the BankApp image for known
# vulnerabilities before it is pushed. Installed from Aqua Security's signed
# package repository.
cat > /etc/yum.repos.d/trivy.repo <<'EOF'
[trivy]
name=Trivy repository
baseurl=https://aquasecurity.github.io/trivy-repo/rpm/releases/$basearch/
gpgcheck=1
enabled=1
gpgkey=https://aquasecurity.github.io/trivy-repo/rpm/public.key
EOF
dnf install -y trivy

# AWS CLI v2, used below to publish the public key. RHEL does not include it.
cd /tmp
curl -fsSL -o awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
unzip -q awscliv2.zip
./aws/install
rm -rf aws awscliv2.zip

# Docker, used by the image playbook to build the BankApp image and push it
# to the Nexus registry. podman and runc come with RHEL and conflict with Docker.
dnf remove -y podman runc || true
dnf install -y dnf-plugins-core
dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo
dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin

# Docker settings:
# - log rotation: at most 3 log files of 10 MB per container, so logs cannot fill the disk
# - live-restore: containers keep running if the Docker service restarts
# - no-new-privileges: processes in containers cannot gain extra privileges
# - insecure-registries: the Nexus registry on 8085 is plain HTTP for now, so
#   Docker has to be told to trust it. The address is filled in by Terraform.
install -d -m 0755 /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  },
  "live-restore": true,
  "no-new-privileges": true,
  "insecure-registries": ["${nexus_address}:8085"]
}
EOF

# Start Docker now and on every boot. ec2-user is added to the docker group
# because the image playbook runs as ec2-user and needs to build and push images.
systemctl enable --now docker
usermod -aG docker ec2-user

# SSH key that Ansible uses to log in to the Docker hosts. It is created on
# this server and the private key never leaves it. Skipped if it already exists.
install -d -m 0700 -o ec2-user -g ec2-user /home/ec2-user/.ssh
if [ ! -f /home/ec2-user/.ssh/ansible_key ]; then
  runuser -u ec2-user -- ssh-keygen -t ed25519 -N "" -C "ansible@bankapp" -f /home/ec2-user/.ssh/ansible_key
fi

# Publish the public key. The Docker hosts read it and add it to their
# authorized keys. The parameter is created by Terraform with the value "pending".
/usr/local/bin/aws ssm put-parameter \
  --region eu-west-3 \
  --name "/bankapp/ansible/public-key" \
  --value "$(cat /home/ec2-user/.ssh/ansible_key.pub)" \
  --overwrite

# Ansible inventory: the Docker hosts to deploy to, and the Nexus address the
# playbooks use. /etc/ansible/hosts is Ansible's default, so no -i is needed.
# The addresses are filled in by Terraform.
install -d -m 0755 /etc/ansible
cat > /etc/ansible/hosts <<'EOF'
[stage]
${stage_address}

[prod]
${prod_address}

[docker_hosts:children]
stage
prod

[all:vars]
nexus_address=${nexus_address}
ansible_user=ec2-user
ansible_ssh_private_key_file=/home/ec2-user/.ssh/ansible_key
ansible_ssh_common_args='-o StrictHostKeyChecking=accept-new'
EOF


# The playbooks, from the infrastructure repo on GitHub (public, read-only).
# The pipeline runs git pull before each playbook, so the latest version on
# main is always used without rebuilding this server.
runuser -u ec2-user -- git clone https://github.com/adwoadevs/bankapp-aws-cicd.git /home/ec2-user/bankapp-aws-cicd