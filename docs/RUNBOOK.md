# Runbook

What to do when an alert fires, plus the routine tasks. Every command runs on the server as an admin user unless it says otherwise.

First stop for any alert:

```bash
sudo healthcheck.sh            # one line per check, non-zero exit if anything is wrong
systemctl --failed             # failed units
journalctl -p err -S -1h       # errors in the last hour
```

## Alerts

### TargetDown

Prometheus cannot scrape a target for 2 minutes. Critical alerts silence the warnings for the same instance, so this may be the only alert you see.

| job | Check | Usual fix |
| --- | --- | --- |
| node | `systemctl status node_exporter` | `sudo systemctl restart node_exporter` |
| ops-status | `systemctl status ops-status`, `journalctl -u ops-status -n 50` | Fix the error in the log, then `sudo systemctl restart ops-status` |
| prometheus, alertmanager | `docker compose -f /opt/monitoring/compose.yml ps` | `sudo docker compose -f /opt/monitoring/compose.yml up -d` |

If every target is down at once, the server itself is probably down: check the instance in the AWS console.

### DiskAlmostFull / DiskFillsWithin24h

```bash
df -h
sudo du -xh --max-depth=2 / 2>/dev/null | sort -h | tail -20
sudo journalctl --disk-usage
sudo docker system df
```

Common causes and fixes:

- Journal too large: `sudo journalctl --vacuum-size=200M`
- Old backups: lower `backup_keep` and rerun the playbook, or delete the oldest archives in `/var/backups/lab`
- Unused images: `sudo docker image prune`
- Prometheus data: lower `monitoring_retention`

If the disk is genuinely too small, raise `root_volume_gb` in Terraform, apply, then `sudo growpart /dev/nvme0n1 1 && sudo resize2fs /dev/nvme0n1p1`.

### MemoryLow / HighLoad

```bash
top -o %MEM        # or -o %CPU
systemd-cgtop      # usage per service
```

ops-status is capped at 128 MB by its unit (`MemoryMax`), so a leak there gets the process killed and restarted, not the server. If Prometheus or Grafana is the cause, the instance is likely too small: move to a bigger `instance_type`.

### SystemdUnitFailed

```bash
systemctl --failed
systemctl status <unit>
journalctl -u <unit> -n 100
```

Fix the cause, then `sudo systemctl reset-failed <unit>` and start it again. A failed `healthcheck.service` means a check failed: run `sudo healthcheck.sh` to see which.

### AppHighErrorRate

More than 5% of ops-status requests answer with a 5xx for 5 minutes.

```bash
journalctl -u ops-status -n 100
sudo tail -50 /var/log/nginx/error.log
curl -s http://127.0.0.1:8080/health
```

A 502 from nginx means the app is down (see TargetDown). Roll back a bad deploy by checking out the previous commit and rerunning `make deploy`.

### BackupFailed

```bash
journalctl -u backup.service -n 50
sudo backup.sh -n -c /etc/backup.conf     # dry run: shows what it would do
```

Common causes: the destination disk is full (see DiskAlmostFull), a source path was removed, or the S3 upload failed (check the instance role and bucket). After fixing, run `sudo systemctl start backup.service` and confirm the alert clears.

### BackupStale

No successful backup for 26 hours, without a failure being recorded. Usually the timer is not running.

```bash
systemctl list-timers backup.timer
systemctl status backup.timer
```

`sudo systemctl enable --now backup.timer`, then run one backup by hand.

### HealthcheckFailing / HealthcheckNotRunning

Run `sudo healthcheck.sh` and follow the failed line. If the timer stopped: `sudo systemctl enable --now healthcheck.timer`.

## Restore from a backup

1. Pick an archive (names are `<hostname>-<UTC time>.tar.gz`, newest last) and check it is intact:

   ```bash
   ls -lh /var/backups/lab/
   A=$(sudo find /var/backups/lab -name '*.tar.gz' | sort | tail -1)   # or pick an older one
   cd /var/backups/lab && sudo sha256sum -c "$A.sha256"
   ```

2. List what is inside, then extract into a scratch directory (never straight over `/`):

   ```bash
   sudo tar -tzf "$A" | less
   sudo mkdir -p /root/restore && sudo tar -xzf "$A" -C /root/restore
   ```

3. Compare and copy back only what you need:

   ```bash
   sudo diff -ru /root/restore/etc/nginx /etc/nginx
   sudo cp -a /root/restore/etc/nginx/sites-available/ops-status.conf /etc/nginx/sites-available/
   sudo nginx -t && sudo systemctl reload nginx
   ```

4. Anything Ansible manages will be overwritten on the next run, so fix it in the repository too.

From S3 (if `backup_s3_uri` is set): `aws s3 cp s3://<bucket>/lab/<archive> .` plus its `.sha256`, then the same steps.

Test a restore every few months. A backup that was never restored is a guess.

## Add or remove an admin

Edit `hardening_admin_users` in `ansible/inventory/group_vars/all/main.yml`, then:

```bash
make deploy
```

`authorized_key` runs with `exclusive: true`, so removing a key from the list removes it from the server. To remove a user completely, also run `sudo userdel -r <name>` (the role does not delete accounts, so a typo cannot delete the wrong one).

## SSH lockout

From your laptop, with AWS credentials:

```bash
aws ssm start-session --target "$(terraform -chdir=terraform output -raw instance_id)"
```

Then check `sudo sshd -T | grep -E 'allowusers|passwordauth'`, `sudo ufw status` and `sudo fail2ban-client status sshd`. To unban your IP: `sudo fail2ban-client set sshd unbanip <ip>`.

## Patching and reboots

Security updates install daily. Check whether a reboot is waiting:

```bash
cat /var/run/reboot-required.pkgs 2>/dev/null || echo "no reboot needed"
sudo needrestart -r l          # services still running old libraries
```

Reboot in a quiet window with `sudo systemctl reboot`, or set `hardening_auto_reboot: true` to let unattended-upgrades reboot at `hardening_auto_reboot_time`.

## Rotate the Grafana admin password

Change it in the vault (`ansible-vault edit inventory/group_vars/all/vault.yml`), then on the server:

```bash
sudo docker exec monitoring-grafana-1 grafana cli admin reset-admin-password '<new password>'
```

The vault value only applies when Grafana first creates its database, so both steps are needed.
