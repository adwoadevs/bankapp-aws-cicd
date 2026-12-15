# Ansible playbooks

The playbooks build the BankApp Docker image and deploy it to the stage and
prod Docker hosts. They run on the Ansible server, which is in a private
subnet. Jenkins starts them through AWS SSM Run Command
(`ci/run-on-ansible.sh` in the app repo), so Jenkins has no SSH keys. Before
each run, the Ansible server pulls the latest playbooks from `main`.

| Playbook | What it does |
|---|---|
| `build-image.yml` | Downloads the jar from Nexus, builds the image, scans it with Trivy (fails on fixable CRITICAL findings) and pushes it to the Nexus registry. |
| `deploy-app.yml` | Creates the database users (imports `db-users.yml`), then pulls the image and runs the container on the stage or prod host, and waits until `/actuator/health` reports `UP`. |
| `db-users.yml` | Creates or updates the two MySQL users: `bankapp_app` (read and write data) and `bankapp_migrate` (used by Flyway to create and change tables). |

## Inventory and access

The inventory is `/etc/ansible/hosts` on the Ansible server. Terraform fills
in the host addresses when the server is created. It has a `stage` group, a
`prod` group and a `docker_hosts` group containing both.

Ansible logs in to the Docker hosts with an ed25519 SSH key that is created
on the Ansible server and never leaves it. Only the public key is shared,
through Parameter Store. Password login is disabled on all servers.

## Secrets

No passwords are stored in this repo or in the playbooks. Tasks read them
from AWS Secrets Manager at run time and use `no_log`, so they are never
printed. Each Docker host's IAM role can read only its own environment's
database passwords.

## Normal deployment

Deployments go through the Jenkins pipeline. A new version is deployed to
stage automatically; prod needs a manual approval in Jenkins. Every version
is a fixed number (for example 1.0.7). Nexus does not allow a version to be
overwritten, and the tag `latest` is not used.

To run a deployment by hand, connect to the Ansible server with Session
Manager and run:

```bash
sudo -iu ec2-user
cd ~/bankapp-aws-cicd && git pull --ff-only
ansible-playbook ansible/deploy-app.yml -e target=stage -e app_version=1.0.7
```

## Rollback

Every released version stays in Nexus, so rolling back means deploying the
previous version again. Nothing is rebuilt.

1. Find the last good version: Nexus > Browse > `bankapp-docker` > `bankapp`,
   or the last successful prod build in Jenkins.
2. Connect to the Ansible server with Session Manager and run:

   ```bash
   sudo -iu ec2-user
   cd ~/bankapp-aws-cicd && git pull --ff-only
   ansible-playbook ansible/deploy-app.yml -e target=prod -e app_version=<previous version>
   ```

3. The playbook replaces the container and waits until the app reports
   healthy. Check it from outside:

   ```bash
   curl -fsS https://bankapp.elidevops.xyz/actuator/health
   ```

4. Record the rollback and its reason, and fix the problem through a new
   version in the pipeline.

**Database changes.** Rolling back the app does not undo database changes.
Flyway migrations only move forward, so the previous version must still
work with the current tables. If a migration damaged data, restore the RDS
database to a point in time before the deployment (RDS keeps automated
backups for 7 days), then deploy the previous version.