#!/bin/bash
# Jenkins server first-boot script: hardens SSH, installs the SSM agent,
# Jenkins LTS on Java 21, and the build tools the pipeline needs: Java 17,
# Maven, Python 3 and the AWS CLI. The Nexus and SonarQube addresses are
# filled in by Terraform.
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
# Java 17 JDK and Python 3 for the pipeline: the BankApp is built with Java 17,
# and the smoke test is a Python script. unzip is for the AWS CLI installer.
dnf install -y fontconfig java-21-openjdk git java-17-openjdk-devel python3 unzip
dnf install -y jenkins

# Jenkins service settings:
# - run Jenkins itself on Java 21, so installing Java 17 does not change it
# - NEXUS_URL and SONAR_URL: private addresses of Nexus and SonarQube, and
#   ANSIBLE_INSTANCE_ID: the server the pipeline sends Ansible commands to.
#   Filled in by Terraform. Pipelines read them as environment variables.
mkdir -p /etc/systemd/system/jenkins.service.d
cat > /etc/systemd/system/jenkins.service.d/override.conf <<'EOF'
[Service]
Environment="JENKINS_JAVA_CMD=/usr/lib/jvm/jre-21-openjdk/bin/java"
Environment="NEXUS_URL=http://${nexus_address}:8081"
Environment="SONAR_URL=http://${sonarqube_address}:9000"
Environment="ANSIBLE_INSTANCE_ID=${ansible_instance_id}"
EOF

# Apache Maven, used by the pipeline to build, test and publish the BankApp.
# The download is checked against its published SHA-512 checksum before use.
MAVEN_VERSION="3.9.9"
MAVEN_URL="https://archive.apache.org/dist/maven/maven-3/$MAVEN_VERSION/binaries/apache-maven-$MAVEN_VERSION-bin.tar.gz"
cd /tmp
curl -fsSL -o maven.tar.gz "$MAVEN_URL"
echo "$(curl -fsSL "$MAVEN_URL.sha512" | awk '{print $1}')  maven.tar.gz" | sha512sum -c -
tar -xzf maven.tar.gz -C /opt
ln -sfn "/opt/apache-maven-$MAVEN_VERSION" /opt/maven
ln -sfn /opt/maven/bin/mvn /usr/local/bin/mvn
rm -f maven.tar.gz

# AWS CLI v2, used by the pipeline to send commands to the Ansible server
# through SSM Run Command. RHEL does not include it.
curl -fsSL -o awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
unzip -q awscliv2.zip
./aws/install
rm -rf aws awscliv2.zip

# gitleaks, used by the pipeline to scan the app repo's history for committed
# secrets (passwords, keys, tokens). The download is checked against the
# published SHA-256 checksum before use.
GITLEAKS_URL="https://github.com/gitleaks/gitleaks/releases/download/v8.21.2"
cd /tmp
curl -fsSL -o gitleaks_8.21.2_linux_x64.tar.gz "$GITLEAKS_URL/gitleaks_8.21.2_linux_x64.tar.gz"
curl -fsSL -o gitleaks_checksums.txt "$GITLEAKS_URL/gitleaks_8.21.2_checksums.txt"
grep " gitleaks_8.21.2_linux_x64.tar.gz$" gitleaks_checksums.txt | sha256sum -c -
tar -xzf gitleaks_8.21.2_linux_x64.tar.gz -C /usr/local/bin gitleaks
rm -f gitleaks_8.21.2_linux_x64.tar.gz gitleaks_checksums.txt

systemctl daemon-reload
systemctl enable --now jenkins