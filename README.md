# Database Health Monitor for *arr Services

Automated SQLite database health monitoring and restoration service for Sonarr, Radarr, Lidarr, Bazarr, etc.

## Features

- **Automated Health Checks**: Runs `PRAGMA integrity_check` every 5 minutes
- **Auto-Restore**: Automatically restores from the most recent backup when corruption is detected
- **Safety Backups**: Creates a timestamped backup of corrupted databases before restoration
- **Smart Backup Selection**: Checks scheduled → manual → auto backups in order
- **Retry Logic**: Attempts restoration up to 3 times before giving up
- **Notifications**: Optional webhook support for Discord/Slack/etc.
- **Lightweight**: Alpine-based image (~10MB)

## Quick Start

### 1. Build the Docker Image

```bash
cd /mnt/c/Projects/Hybrid-Web/Hybrid-Swarm/colonial_plundarrr/db-health-monitor
docker build -t loopey/arr-db-monitor:latest .
```

### 2. Deploy the Monitor Containers (on Swarm Manager)

These run as standalone containers, not as Swarm services, so they can access NFS mounts reliably:

```bash
cd /mnt/c/Projects/Hybrid-Web/Hybrid-Swarm/colonial_plundarrr/db-health-monitor
docker-compose -f monitor-compose.yaml up -d
```

### 3. Verify Deployment

```bash
docker ps | grep monitor
docker logs -f sonarr-db-monitor
```

## Configuration

### Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `DB_PATH` | `/config/sonarr.db` | Path to the SQLite database file |
| `BACKUP_DIR` | `/config/Backups/scheduled` | Base path to backup directory |
| `SERVICE_NAME` | `sonarr` | Service name for logging |
| `MAX_RETRIES` | `3` | Number of restore attempts before giving up |
| `WEBHOOK_URL` | _(empty)_ | Discord/Slack webhook URL for notifications |

### Adding Notifications

To receive Discord notifications on corruption/restore events:

1. Create a webhook in your Discord server (Server Settings → Integrations → Webhooks)
2. Update the `monitor-compose.yaml` with your webhook URL:

```yaml
environment:
  - WEBHOOK_URL=https://discord.com/api/webhooks/YOUR_WEBHOOK_HERE
```

3. Redeploy: `docker-compose -f monitor-compose.yaml up -d`

## How It Works

1. **Health Check**: Every 5 minutes, runs `PRAGMA integrity_check` on the database
2. **Detection**: If corruption is detected (not "ok" or SQLite error), triggers restore
3. **Backup Search**: Finds the most recent backup from scheduled/manual/auto folders
4. **Verification**: Verifies backup integrity before proceeding
5. **Safety Backup**: Copies corrupted DB to `*.corrupted.TIMESTAMP` file
6. **Restoration**: Extracts and restores database from backup
7. **Verification**: Confirms restored database passes integrity check
8. **Notification**: Sends webhook notification of success/failure

## Manual Restoration (Current Sonarr Issue)

Your Sonarr database is currently corrupted. Here's how to restore manually:

### Option 1: Manual Restore (Immediate Fix)

```bash
# 1. Stop Sonarr
docker service scale colonial_plundarrr_sonarr=0

# 2. Backup corrupted database
ssh loopey@192.168.50.15
cd /mnt/cylon.overlord/Containers/sonarr/config
cp sonarr.db sonarr.db.corrupted.$(date +%Y%m%d_%H%M%S)

# 3. Extract most recent backup (Dec 25, 2025)
cd /tmp
unzip /mnt/cylon.overlord/Containers/sonarr/config/Backups/scheduled/sonarr_backup_v4.0.16.2944_2025.12.25_14.34.23.zip

# 4. Replace database
cp sonarr.db /mnt/cylon.overlord/Containers/sonarr/config/sonarr.db
chmod 644 /mnt/cylon.overlord/Containers/sonarr/config/sonarr.db

# 5. Restart Sonarr
docker service scale colonial_plundarrr_sonarr=1

# 6. Monitor logs
docker service logs -f colonial_plundarrr_sonarr
```

### Option 2: Automated Restore (Deploy Monitor First)

```bash
# 1. Build and deploy the monitor
cd /mnt/c/Projects/Hybrid-Web/Hybrid-Swarm/colonial_plundarrr/db-health-monitor
docker build -t loopey/arr-db-monitor:latest .
docker-compose -f monitor-compose.yaml up -d

# 2. Trigger health check (or wait 5 minutes)
docker logs -f sonarr-db-monitor

# Monitor will automatically detect corruption and restore
```

## Monitoring & Logs

```bash
# View all monitor containers
docker ps | grep monitor

# Check Sonarr monitor logs
docker logs -f sonarr-db-monitor --tail 50

# Check all monitors
for service in sonarr radarr lidarr bazarr; do
  echo "=== ${service} ==="
  docker logs ${service}-db-monitor --tail 10
done
```

## Maintenance

### Preventing Database Corruption

Common causes of SQLite corruption in *arr apps:

1. **Network Storage**: NFS can cause issues during writes
   - **Solution**: Use local storage for databases, or enable sync writes
   - **Migration**: Move `sonarr.db` to local volume, symlink config

2. **Power Loss**: Improper shutdowns during writes
   - **Solution**: UPS + graceful shutdown scripts

3. **Disk Issues**: Failing storage hardware
   - **Solution**: Check SMART status, replace if needed

4. **Lock Timeouts**: SQLite busy errors (as seen in logs)
   - **Solution**: Enable WAL mode in Sonarr settings

### Enable WAL Mode (Recommended)

WAL (Write-Ahead Logging) mode significantly reduces corruption risk:

1. Stop Sonarr: `docker service scale colonial_plundarrr_sonarr=0`
2. Enable WAL:
   ```bash
   sqlite3 /mnt/cylon.overlord/Containers/sonarr/config/sonarr.db "PRAGMA journal_mode=WAL;"
   ```
3. Restart: `docker service scale colonial_plundarrr_sonarr=1`

## Troubleshooting

### Monitor not detecting database

Check volume mounts:
```bash
docker exec $(docker ps -q -f name=sonarr-db-monitor) ls -la /config/sonarr.db
```

### Restore failing

Check backup accessibility:
```bash
docker exec $(docker ps -q -f name=sonarr-db-monitor) ls -la /config/Backups/scheduled/
```

### Service not starting

Check container status:
```bash
docker ps -a | grep monitor
docker logs sonarr-db-monitor
```

## Integration with Existing Swarm Stack

The monitors run as standalone containers (not Swarm services) on the Swarm manager node:

- **Why standalone?**: More reliable NFS mount access, simpler file operations, no orchestration overhead
- **No conflicts**: Monitors only read databases during health checks
- **Independent lifecycle**: Can restart monitors without affecting *arr services
- **Minimal overhead**: ~5MB RAM per monitor, negligible CPU usage
- **Runs on**: Swarm-Manager (192.168.50.15) with direct NFS access

## Future Enhancements

- [ ] Prometheus metrics export
- [ ] Grafana dashboard for visualization
- [ ] Email notification support
- [ ] Slack/Teams webhooks
- [ ] Database optimization (VACUUM, REINDEX) automation
- [ ] Historical corruption tracking
- [ ] Backup validation scheduling

## License

Use freely in your homelab. No warranty implied—test thoroughly before production use.
