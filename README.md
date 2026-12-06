# linux-ops-lab

[![CI](https://github.com/Danielshd/linux-ops-lab/actions/workflows/ci.yml/badge.svg)](https://github.com/Danielshd/linux-ops-lab/actions/workflows/ci.yml)

One Ubuntu 24.04 server, built and run the way a small ops team would: provisioned with Terraform, hardened and configured with Ansible, monitored with Prometheus, Grafana and Alertmanager, and backed up by a script that tells monitoring when it last succeeded.

Every piece is tested in CI: ShellCheck and bats for the scripts, Molecule for each Ansible role and for the whole playbook, promtool unit tests for the alert rules, and Checkov for the Terraform.

## Architecture

```mermaid
flowchart LR
    admin([Admin laptop]) -- "SSH :22 (admin CIDRs only)" --> sg
    user([Internet]) -- "HTTP :80" --> sg

    subgraph aws [AWS default VPC]
      sg[Security group] --> ufw
      subgraph host [Ubuntu 24.04 server]
        ufw[ufw + fail2ban] --> nginx[nginx :80]
        nginx --> app[ops-status :8080<br/>sandboxed systemd unit]
        ne[node_exporter :9100] --> prom
        app -- /metrics --> prom[Prometheus :9090]
        prom --> am[Alertmanager :9093]
        grafana[Grafana :3000] --> prom
        timer[backup.timer] --> backup[backup.sh]
        backup -- textfile metric --> ne
        backup --> archives[(/var/backups/lab)]
      end
    end

    am -- alerts --> slack([Slack])
    backup -. optional .-> s3[(S3)]
    admin -. "ssh -L tunnel" .-> grafana
```

Only nginx (80) and SSH (22) are reachable from outside. Prometheus, Alertmanager, Grafana, node_exporter and the app listen on `127.0.0.1` and are reached through an SSH tunnel.

## What it covers

| Area | Where | What to look at |
| --- | --- | --- |
| Linux hardening | [`ansible/roles/hardening`](ansible/roles/hardening) | Key-only SSH for named admins, ufw default deny, fail2ban, unattended security upgrades, sysctl network hardening |
| systemd | [`ansible/roles/app/templates/ops-status.service.j2`](ansible/roles/app/templates/ops-status.service.j2) | `DynamicUser`, `ProtectSystem=strict`, syscall filter, memory limit; timers instead of cron |
| Web server | [`ansible/roles/app/templates/nginx-site.conf.j2`](ansible/roles/app/templates/nginx-site.conf.j2) | Reverse proxy, rate limiting, security headers, config tested before reload |
| Monitoring | [`ansible/roles/monitoring`](ansible/roles/monitoring) | Prometheus, Alertmanager and Grafana with Docker Compose; provisioned dashboard |
| Alerting | [`alerts.yml`](ansible/roles/monitoring/files/prometheus/rules/alerts.yml) + [tests](tests/prometheus/alerts_test.yml) | 11 rules, including disk fill prediction and "backup is stale"; unit tested with promtool |
| Bash | [`scripts/`](scripts) | Backup with rotation, checksums, locking and metrics; healthcheck with exit codes |
| Infrastructure as code | [`terraform/`](terraform) | Remote state in S3 with lock files, IMDSv2, encrypted disk, SSH limited to admin CIDRs |
| Testing | [`.github/workflows/ci.yml`](.github/workflows/ci.yml) | Molecule per role plus an end-to-end run of the full playbook |

## Repository layout

```text
terraform/
  bootstrap-state/     S3 bucket for remote state (applied once)
  main.tf              security group, instance role, EC2 instance
ansible/
  site.yml             the full playbook
  roles/
    hardening/         users, SSH, ufw, fail2ban, unattended-upgrades, sysctl
    app/               ops-status service + nginx
    node_exporter/     host metrics, checksum-verified install
    backup/            backup and healthcheck scripts on systemd timers
    monitoring/        Prometheus, Alertmanager, Grafana (Docker Compose)
  molecule/default/    end-to-end test of site.yml
scripts/               backup.sh, healthcheck.sh
tests/                 bats, Python and promtool tests
docs/RUNBOOK.md        what to do when an alert fires
```

## Quick start

You need: an AWS account, Terraform 1.10+, Python 3.13+ (for Ansible) and an SSH key.

**1. Remote state (once)**

```bash
cd terraform/bootstrap-state
terraform init && terraform apply
cd .. && cp backend.hcl.example backend.hcl   # put the bucket name from the output in it
```

**2. The server**

```bash
cp terraform.tfvars.example terraform.tfvars  # your public key and your IP as x.x.x.x/32
make tf-init tf-plan tf-apply
terraform -chdir=terraform output ansible_inventory
```

**3. Configure it**

```bash
pip install -r requirements-dev.txt
cd ansible
ansible-galaxy collection install -r requirements.yml
cp inventory/hosts.example.yml inventory/hosts.yml     # paste the IP from the Terraform output
cp inventory/group_vars/all/vault.yml.example inventory/group_vars/all/vault.yml
ansible-vault encrypt inventory/group_vars/all/vault.yml
```

Edit `inventory/group_vars/all/main.yml`: your admin user and key, and your IP in `hardening_ssh_allowed_cidrs`. Then:

```bash
make check     # dry run with diff
make deploy
```

The first run connects as the image's `ubuntu` user. After it, SSH only accepts the users in `hardening_admin_users`, so change `ansible_user` in `hosts.yml` to your admin user.

**4. Open the dashboards**

```bash
make tunnel HOST=<server-ip>
```

Then browse to Grafana on `http://localhost:3000` (user `admin`, the password from your vault), Prometheus on `:9090` and Alertmanager on `:9093`.

## Security decisions

- **SSH:** keys only, no root, `AllowUsers` lists the admins by name. The drop-in is named `10-hardening.conf` because sshd keeps the first value it reads and Ubuntu's cloud-init writes `50-` and `60-` files.
- **No lockout:** the hardening role refuses to run without at least one admin user with a key, and the firewall rules are added before ufw is enabled. If SSH still breaks, the instance role allows SSM Session Manager as a break-glass path.
- **Two firewalls:** the AWS security group and ufw both limit SSH to the admin CIDRs, so a mistake in one is caught by the other.
- **Docker and ufw:** Docker writes its own iptables rules for published ports, which bypass ufw. The monitoring containers use `network_mode: host` and bind to `127.0.0.1`, so nothing is published and ufw stays in charge.
- **Least privilege for services:** the app runs as a throwaway `DynamicUser` with a read-only filesystem and no capabilities; node_exporter has its own system user; containers drop all capabilities.
- **Supply chain:** node_exporter is checked against the release's `sha256sums.txt`, container images and GitHub Actions are pinned, and Dependabot proposes updates.
- **Secrets:** the Grafana password and Slack webhook live in an Ansible Vault file that is never committed. On the server they are in root-only files, not in the compose file.

## Testing

| Check | Tool | Runs in CI |
| --- | --- | --- |
| Shell scripts | ShellCheck, bats (21 tests) | yes |
| ops-status | Python unittest | yes |
| Ansible style | yamllint, ansible-lint (production profile) | yes |
| Each role | Molecule: converge, idempotence, verify | yes, one job per role |
| Whole playbook | Molecule: site.yml on one container, then checks Prometheus scrapes everything, backups reach monitoring and no alert fires | yes |
| Alert rules | promtool check + unit tests | yes |
| Terraform | fmt, validate, Checkov (hard fail, every skip has a reason) | yes |

Run them locally with `make lint`, `make test` and `make molecule` (needs Docker).

## Operations

[docs/RUNBOOK.md](docs/RUNBOOK.md) covers every alert, restoring from a backup, adding an admin and recovering from an SSH lockout.

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `Permission denied (publickey)` after the first run | Still connecting as `ubuntu` | Set `ansible_user` to your admin user |
| SSH times out | Your IP changed | Update `admin_cidrs` (Terraform) and `hardening_ssh_allowed_cidrs` (Ansible), or use SSM |
| `sshd -t` fails during the playbook | Invalid sshd option | The change is not applied (template `validate`); fix the template and rerun |
| Grafana login fails with the vault password | Password changed after first start | Grafana stores it in its database; reset with `docker exec monitoring-grafana-1 grafana cli admin reset-admin-password <new>` |
| Prometheus did not pick up a rule change | Reload failed | `curl -X POST http://127.0.0.1:9090/-/reload` and check `docker logs monitoring-prometheus-1` |
| `BackupStale` fires right after a rebuild | No backup has run yet | `sudo systemctl start backup.service` |

## Cost and teardown

A `t3.small` with a 20 GB disk costs about $17 a month in us-east-1. Remove it with:

```bash
terraform -chdir=terraform destroy
```

The state bucket has `prevent_destroy`; remove that line first if you want to delete it too.

## Next steps

- HTTPS with Let's Encrypt (certbot) and a 443 rule
- Logs in Loki with Promtail, next to the metrics
- A Lynis or CIS benchmark scan in CI against the Molecule container
- A Packer image with the hardening baked in, so new servers start hardened
- More than one host: inventory groups and a Prometheus that discovers targets from EC2 tags
