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
# Java 17 JDK and Python 3 for the pipeline: the BankApp is built with Java 17,
# and the smoke test is a Python script.
dnf install -y fontconfig java-21-openjdk git java-17-openjdk-devel python3
dnf install -y jenkins

# Run Jenkins itself on Java 21, so installing Java 17 does not change it.
mkdir -p /etc/systemd/system/jenkins.service.d
cat > /etc/systemd/system/jenkins.service.d/java.conf <<'EOF'
[Service]
Environment="JENKINS_JAVA_CMD=/usr/lib/jvm/jre-21-openjdk/bin/java"
EOF

# Apache Maven, used by the pipeline to build, test and publish the BankApp.
# The download is checked against its published SHA-512 checksum before use.
MAVEN_VERSION="3.9.9"
MAVEN_URL="https://archive.apache.org/dist/maven/maven-3/${MAVEN_VERSION}/binaries/apache-maven-${MAVEN_VERSION}-bin.tar.gz"
cd /tmp
curl -fsSL -o maven.tar.gz "$MAVEN_URL"
echo "$(curl -fsSL "${MAVEN_URL}.sha512" | awk '{print $1}')  maven.tar.gz" | sha512sum -c -
tar -xzf maven.tar.gz -C /opt
ln -sfn "/opt/apache-maven-${MAVEN_VERSION}" /opt/maven
ln -sfn /opt/maven/bin/mvn /usr/local/bin/mvn
rm -f maven.tar.gz

systemctl daemon-reload
systemctl enable --now jenkins