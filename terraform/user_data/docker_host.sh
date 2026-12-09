#!/bin/bash
# Docker host first-boot script (stage or prod): hardens SSH, installs the
# SSM agent, Docker and the AWS CLI, and allows the Ansible server to log in.
# Stop if a command fails, a variable is missing, or a pipeline fails.
set -euxo pipefail

# Hostname, e.g. bankapp-stage or bankapp-prod.
hostnamectl set-hostname bankapp-${environment}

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

# AWS Systems Manager agent, for Session Manager access.
dnf install -y https://s3.eu-west-3.amazonaws.com/amazon-ssm-eu-west-3/latest/linux_amd64/amazon-ssm-agent.rpm
systemctl enable --now amazon-ssm-agent

# Docker Engine. RHEL's own container tools can conflict, so they are removed first.
dnf remove -y podman runc || true
dnf install -y dnf-plugins-core unzip
dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo
dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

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

# Start Docker now and on every boot. ec2-user is NOT added to the docker group:
# only root (or sudo) can use Docker.
systemctl enable --now docker

# AWS CLI v2, used below to read the Ansible public key. RHEL does not include it.
cd /tmp
curl -fsSL -o awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
unzip -q awscliv2.zip
./aws/install
rm -rf aws awscliv2.zip

# Wait for the Ansible server to publish its public key (up to 20 minutes).
# The parameter holds "pending" until the Ansible server has written its key.
key="pending"
for attempt in $(seq 1 120); do
  key="$(/usr/local/bin/aws ssm get-parameter \
    --region eu-west-3 \
    --name "${ansible_key_parameter}" \
    --query Parameter.Value \
    --output text || true)"
  if [ -n "$key" ] && [ "$key" != "pending" ]; then
    break
  fi
  sleep 10
done

if [ -z "$key" ] || [ "$key" = "pending" ]; then
  echo "ERROR: the Ansible public key was not published in time." >&2
  exit 1
fi

# Allow the Ansible server to log in as ec2-user. Added only once.
install -d -m 0700 -o ec2-user -g ec2-user /home/ec2-user/.ssh
touch /home/ec2-user/.ssh/authorized_keys
grep -qxF "$key" /home/ec2-user/.ssh/authorized_keys || echo "$key" >> /home/ec2-user/.ssh/authorized_keys
chown ec2-user:ec2-user /home/ec2-user/.ssh/authorized_keys
chmod 0600 /home/ec2-user/.ssh/authorized_keys