#!/bin/bash
# Jenkins server first-boot script: hardens SSH, installs the SSM agent,
# Java 21, Git and Jenkins LTS from the official Jenkins repository.
set -euxo pipefail


# Hostname, so the server is easy to recognise in the terminal prompt.
hostnamectl set-hostname bankapp-jenkins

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

# Jenkins LTS repository. The repo file enables GPG signature checks.
curl -fsSL -o /etc/yum.repos.d/jenkins.repo https://pkg.jenkins.io/rpm-stable/jenkins.repo

# Java 21 (required by Jenkins), fontconfig (needed by Jenkins) and Git (for pipelines).
dnf install -y fontconfig java-21-openjdk git
dnf install -y jenkins

systemctl daemon-reload
systemctl enable --now jenkins