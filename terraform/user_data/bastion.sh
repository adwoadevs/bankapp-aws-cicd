#!/bin/bash
# Bastion host first-boot script: hardens SSH and installs the SSM agent,
# which RHEL does not include by default.
set -euxo pipefail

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