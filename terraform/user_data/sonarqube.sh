#!/bin/bash
# SonarQube server first-boot script: hardens SSH, installs the SSM agent
# and Docker, then runs SonarQube Community Build and PostgreSQL in containers.

# Stop if a command fails, a variable is missing, or a pipeline fails.
# "set -x" is not used because it could expose the database password in boot logs.
set -euo pipefail

# Files created by this script are readable by root only.
umask 077

# =========================================================
# 1. Hostname
# =========================================================

hostnamectl set-hostname bankapp-sonarqube

# Keep the hostname when cloud-init runs again.
echo "preserve_hostname: true" > /etc/cloud/cloud.cfg.d/99_hostname.cfg

# =========================================================
# 2. SSH hardening and Session Manager
# =========================================================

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

# =========================================================
# 3. Docker
#
# RHEL's own container tools can conflict with Docker, so they are removed first.
# curl is not installed here: RHEL 9 already provides it (curl-minimal),
# and installing the full curl package conflicts with that.
# =========================================================

dnf remove -y podman runc || true
dnf install -y dnf-plugins-core openssl

dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo

dnf install -y \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

systemctl enable --now docker

# =========================================================
# 4. Kernel settings for SonarQube's built-in Elasticsearch
#
# Containers share the host kernel, so these are set on the host.
# =========================================================

cat > /etc/sysctl.d/99-sonarqube.conf <<'SYSCTL'
vm.max_map_count=524288
fs.file-max=131072
SYSCTL

sysctl --system

# =========================================================
# 5. Protected configuration directory and database password
# =========================================================

install -d -m 0700 /opt/sonarqube-stack
cd /opt/sonarqube-stack

# The password is generated on the server, so it is never stored in Git,
# EC2 user data or Terraform state. It is kept if the script runs again.
if [ ! -f .env ]; then
  database_password="$(openssl rand -hex 32)"
  printf 'POSTGRES_PASSWORD=%s\n' "$database_password" > .env
  unset database_password
fi

chmod 0600 .env

# =========================================================
# 6. SonarQube and PostgreSQL containers
#
# PostgreSQL publishes no port, so only containers on this Docker network
# can reach it. SonarQube publishes port 9000.
# Image versions are pinned so every build uses the same, known versions.
# Named volumes keep data when containers are recreated. They stay on the
# EC2 disk and are NOT backups.
# =========================================================

cat > compose.yaml <<'COMPOSE'
services:
  database:
    image: postgres:17.12
    restart: unless-stopped
    environment:
      POSTGRES_USER: sonar
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: sonarqube
    volumes:
      - postgres_data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U sonar -d sonarqube"]
      interval: 10s
      timeout: 5s
      retries: 30

  sonarqube:
    image: sonarqube:26.12.0.136340-community
    restart: unless-stopped
    depends_on:
      database:
        condition: service_healthy
    ports:
      - "9000:9000"
    environment:
      SONAR_JDBC_URL: jdbc:postgresql://database:5432/sonarqube
      SONAR_JDBC_USERNAME: sonar
      SONAR_JDBC_PASSWORD: ${POSTGRES_PASSWORD}
    volumes:
      - sonar_data:/opt/sonarqube/data
      - sonar_extensions:/opt/sonarqube/extensions
      - sonar_logs:/opt/sonarqube/logs
    ulimits:
      nofile:
        soft: 131072
        hard: 131072
      nproc: 8192

volumes:
  postgres_data:
  sonar_data:
  sonar_extensions:
  sonar_logs:
COMPOSE

# =========================================================
# 7. Download images and start the containers
#
# Needs outbound internet access through the NAT gateway.
# =========================================================

docker compose pull
docker compose up -d

# =========================================================
# 8. Wait until SonarQube reports it is ready
#
# A responding web page does not mean SonarQube is ready, so this waits
# for the status API to report UP, for up to 15 minutes.
# =========================================================

for attempt in $(seq 1 90); do
  if curl --silent --show-error --fail \
    --connect-timeout 5 \
    --max-time 10 \
    http://127.0.0.1:9000/api/system/status \
    | grep -Eq '"status"[[:space:]]*:[[:space:]]*"UP"'; then

    echo "SonarQube is operational on port 9000."
    echo "Change the initial administrator password immediately."
    exit 0
  fi

  sleep 10
done

echo "ERROR: SonarQube did not become operational in time." >&2
docker compose ps
exit 1