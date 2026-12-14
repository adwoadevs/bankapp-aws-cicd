#!/bin/bash
# Nexus server first-boot script: hardens SSH, installs the SSM agent, Docker
# and the AWS CLI, runs Nexus Repository Community Edition in Docker, and
# installs a setup service that configures Nexus automatically on every boot.
set -euxo pipefail

NEXUS_IMAGE="sonatype/nexus3:3.98.5"

# Hostname, so the server is easy to recognise in the terminal prompt.
hostnamectl set-hostname bankapp-nexus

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
dnf install -y dnf-plugins-core unzip python3
dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo
dnf install -y docker-ce docker-ce-cli containerd.io

# Docker settings: log rotation, containers keep running if Docker restarts,
# and processes in containers cannot gain extra privileges.
install -d -m 0755 /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  },
  "live-restore": true,
  "no-new-privileges": true
}
EOF
systemctl enable --now docker

# AWS CLI v2, used by the setup script to read the passwords from Secrets Manager.
cd /tmp
curl -fsSL -o awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
unzip -q awscliv2.zip
./aws/install
rm -rf aws awscliv2.zip

# Nexus container. Data is kept in the nexus-data volume. Memory settings follow
# Sonatype's minimum (2703 MB heap); the server has 8 GB of RAM.
docker volume create nexus-data
if ! docker container inspect nexus >/dev/null 2>&1; then
  docker run -d \
    --name nexus \
    --restart unless-stopped \
    --stop-timeout 120 \
    -p 8081:8081 \
    -p 8085:8085 \
    -v nexus-data:/nexus-data \
    -e INSTALL4J_ADD_VM_PARAMS="-Xms2703m -Xmx2703m -XX:MaxDirectMemorySize=2703m -Djava.util.prefs.userRoot=/nexus-data/javaprefs" \
    "$NEXUS_IMAGE"
fi

# Setup script: configures Nexus through its REST API. It runs on every boot
# (see the service below) and only changes what is missing.
cat > /usr/local/bin/nexus-setup.sh <<'SETUP'
#!/bin/bash
# Configures Nexus through its REST API. Safe to run any number of times:
# each step checks the current state first and only changes what is missing.
# Passwords come from AWS Secrets Manager and are never written to the log.
# No "set -x": it would print passwords.
set -euo pipefail
umask 077

exec >>/var/log/nexus-setup.log 2>&1

NEXUS="http://localhost:8081"
REGISTRY="http://localhost:8085"
REGION="eu-west-3"
OUT="$(mktemp)"
trap 'rm -f "$OUT"' EXIT

log() { echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }

# Read a secret. tr removes any carriage return or newline at the end, which
# a secret saved from Windows can carry and which Nexus rejects in a password.
get_secret() {
  /usr/local/bin/aws secretsmanager get-secret-value --region "$REGION" \
    --secret-id "$1" --query SecretString --output text | tr -d '\r\n'
}

# curl as a given user. The username and password are passed through a
# temporary file descriptor, so they never appear in the process list or the log.
# Prints the HTTP status code; the response body is saved in $OUT.
curl_as() {
  local user="$1" password="$2"
  shift 2
  curl -s -o "$OUT" -w '%{http_code}' \
    -K <(printf 'user = "%s:%s"\n' "$user" "$password") "$@" || true
}

# Admin API call. For anything other than GET, the JSON body is read from stdin.
api() {
  local method="$1" path="$2"
  if [ "$method" = "GET" ]; then
    curl_as admin "$ADMIN_PW" "$NEXUS$path"
  else
    curl_as admin "$ADMIN_PW" -X "$method" -H 'Content-Type: application/json' \
      --data-binary @- "$NEXUS$path"
  fi
}

# check <step description> <HTTP code> <allowed codes...>
check() {
  local step="$1" code="$2" ok
  shift 2
  for ok in "$@"; do
    if [ "$code" = "$ok" ]; then
      log "$step: HTTP $code"
      return 0
    fi
  done
  log "ERROR: $step: HTTP $code"
  exit 1
}

# Creates a hosted repository, or fixes it if its deployment policy (or Docker
# port) is wrong. Leaves it unchanged if it is already correct.
ensure_repo() {
  local format="$1" name="$2" body="$3" code
  code="$(api GET "/service/rest/v1/repositories/$format/hosted/$name")"
  if [ "$code" = "200" ]; then
    if python3 -c 'import json,sys
cur = json.load(open(sys.argv[1])); want = json.loads(sys.argv[2])
ok = cur["storage"]["writePolicy"].upper() == want["storage"]["writePolicy"].upper()
if "docker" in want:
    ok = ok and cur.get("docker", {}).get("httpPort") == want["docker"]["httpPort"]
sys.exit(0 if ok else 1)' "$OUT" "$body"; then
      log "Repository $name: already correct"
    else
      code="$(printf '%s' "$body" | api PUT "/service/rest/v1/repositories/$format/hosted/$name")"
      check "Repository $name updated" "$code" 204 200
    fi
  else
    code="$(printf '%s' "$body" | api POST "/service/rest/v1/repositories/$format/hosted")"
    check "Repository $name created" "$code" 201 204 200
  fi
}

# Creates a role if it does not exist.
ensure_role() {
  local id="$1" body="$2" code
  code="$(api GET "/service/rest/v1/security/roles/$id")"
  if [ "$code" = "200" ]; then
    log "Role $id: already exists"
  else
    code="$(printf '%s' "$body" | api POST /service/rest/v1/security/roles)"
    check "Role $id created" "$code" 200 201
  fi
}

# Creates a user with one role if it does not exist.
ensure_user() {
  local user="$1" password="$2" role="$3" code body
  code="$(api GET "/service/rest/v1/security/users?userId=$user")"
  check "Look up user $user" "$code" 200
  if python3 -c 'import json,sys
sys.exit(0 if any(u.get("userId") == sys.argv[2] for u in json.load(open(sys.argv[1]))) else 1)' "$OUT" "$user"; then
    log "User $user: already exists"
  else
    body="$(printf '{"userId":"%s","firstName":"%s","lastName":"service account","emailAddress":"%s@bankapp.local","password":"%s","status":"active","roles":["%s"]}' \
      "$user" "$user" "$user" "$password" "$role")"
    code="$(printf '%s' "$body" | api POST /service/rest/v1/security/users)"
    unset body
    check "User $user created" "$code" 200 201
  fi
}

log "=== Nexus setup started ==="

ADMIN_PW="$(get_secret bankapp/nexus/admin-password)"
JENKINS_PW="$(get_secret bankapp/nexus/jenkins-password)"
PULL_PW="$(get_secret bankapp/nexus/docker-pull-password)"
log "Passwords read from Secrets Manager"

# 1. Wait until Nexus is ready (up to 15 minutes).
code="000"
for attempt in $(seq 1 90); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "$NEXUS/service/rest/v1/status/writable" || true)"
  [ "$code" = "200" ] && break
  sleep 10
done
check "Nexus ready" "$code" 200

# 2. Admin password: if the Secrets Manager password already works, nothing to do.
#    Otherwise change it from the one-time initial password.
code="$(api GET "/service/rest/v1/security/users?userId=admin")"
if [ "$code" = "200" ]; then
  log "Admin password: already set from Secrets Manager"
else
  INITIAL_PW="$(docker exec nexus cat /nexus-data/admin.password)" || {
    log "ERROR: admin password does not match the secret and no initial password file exists"
    exit 1
  }
  code="$(printf '%s' "$ADMIN_PW" | curl_as admin "$INITIAL_PW" -X PUT \
    -H 'Content-Type: text/plain' --data-binary @- \
    "$NEXUS/service/rest/v1/security/users/admin/change-password")"
  unset INITIAL_PW
  check "Admin password changed" "$code" 204 200
fi

# 3. Accept the Community Edition EULA. Nexus requires the exact disclaimer text
#    it returns, so it is read from Nexus and sent back with accepted = true.
code="$(api GET /service/rest/v1/system/eula)"
check "Read EULA status" "$code" 200
if python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("accepted") else 1)' "$OUT"; then
  log "EULA: already accepted"
else
  body="$(python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); d["accepted"] = True; print(json.dumps(d))' "$OUT")"
  code="$(printf '%s' "$body" | api POST /service/rest/v1/system/eula)"
  check "EULA accepted" "$code" 204 200
fi

# 4. Turn off anonymous access.
code="$(api GET /service/rest/v1/security/anonymous)"
check "Read anonymous access" "$code" 200
if python3 -c 'import json,sys; sys.exit(0 if not json.load(open(sys.argv[1])).get("enabled") else 1)' "$OUT"; then
  log "Anonymous access: already off"
else
  body="$(python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); d["enabled"] = False; print(json.dumps(d))' "$OUT")"
  code="$(printf '%s' "$body" | api PUT /service/rest/v1/security/anonymous)"
  check "Anonymous access turned off" "$code" 200 204
fi

# 5. Enable the Docker Bearer Token realm, needed for "docker login".
code="$(api GET /service/rest/v1/security/realms/active)"
check "Read active realms" "$code" 200
if python3 -c 'import json,sys; sys.exit(0 if "DockerToken" in json.load(open(sys.argv[1])) else 1)' "$OUT"; then
  log "Docker Bearer Token realm: already active"
else
  body="$(python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); d.append("DockerToken"); print(json.dumps(d))' "$OUT")"
  code="$(printf '%s' "$body" | api PUT /service/rest/v1/security/realms/active)"
  check "Docker Bearer Token realm activated" "$code" 204 200
fi

# 6. Repositories, both with "Disable redeploy" (writePolicy ALLOW_ONCE).
ensure_repo maven maven-releases '{"name":"maven-releases","online":true,"storage":{"blobStoreName":"default","strictContentTypeValidation":true,"writePolicy":"ALLOW_ONCE"},"maven":{"versionPolicy":"RELEASE","layoutPolicy":"STRICT","contentDisposition":"INLINE"}}'
ensure_repo docker bankapp-docker '{"name":"bankapp-docker","online":true,"storage":{"blobStoreName":"default","strictContentTypeValidation":true,"writePolicy":"ALLOW_ONCE","latestPolicy":false},"docker":{"v1Enabled":false,"forceBasicAuth":true,"httpPort":8085}}'

# 7. Roles: jenkins can browse, read, add and edit (no delete) in both repositories.
#    docker-pull can only browse and read the Docker repository.
ensure_role bankapp-jenkins '{"id":"bankapp-jenkins","name":"bankapp-jenkins","description":"Upload and read BankApp artifacts and images. No delete.","privileges":["nx-repository-view-maven2-maven-releases-browse","nx-repository-view-maven2-maven-releases-read","nx-repository-view-maven2-maven-releases-add","nx-repository-view-maven2-maven-releases-edit","nx-repository-view-docker-bankapp-docker-browse","nx-repository-view-docker-bankapp-docker-read","nx-repository-view-docker-bankapp-docker-add","nx-repository-view-docker-bankapp-docker-edit"],"roles":[]}'
ensure_role bankapp-docker-pull '{"id":"bankapp-docker-pull","name":"bankapp-docker-pull","description":"Read-only access to BankApp Docker images.","privileges":["nx-repository-view-docker-bankapp-docker-browse","nx-repository-view-docker-bankapp-docker-read"],"roles":[]}'

# 8. Service users.
ensure_user jenkins "$JENKINS_PW" bankapp-jenkins
ensure_user docker-pull "$PULL_PW" bankapp-docker-pull

# 9. Login test for both users against the Docker registry (expects HTTP 200).
for user in jenkins docker-pull; do
  if [ "$user" = "jenkins" ]; then password="$JENKINS_PW"; else password="$PULL_PW"; fi
  code="000"
  for attempt in $(seq 1 12); do
    code="$(curl_as "$user" "$password" "$REGISTRY/v2/")"
    [ "$code" = "200" ] && break
    sleep 5
  done
  check "Login test $user" "$code" 200
done

unset ADMIN_PW JENKINS_PW PULL_PW password
log "=== Nexus setup finished ==="
SETUP
chmod 0700 /usr/local/bin/nexus-setup.sh

# Run the setup script on every boot, after Docker has started.
cat > /etc/systemd/system/nexus-setup.service <<'EOF'
[Unit]
Description=Configure Nexus repositories, users and security (idempotent)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/nexus-setup.sh
TimeoutStartSec=30min

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable nexus-setup.service
systemctl start --no-block nexus-setup.service