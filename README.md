# MySQL Replication Test Environment

A production-ready Docker-based MySQL replication setup with automated failover scripts. This project demonstrates master-slave replication with intelligent failover capabilities, automatic server-id conflict resolution, and error handling.

## 🎯 Features

- **Automated Replication Setup**: One-command slave addition to running masters
- **Intelligent Failover**: Seamless master-slave role switching
- **Auto-Healing**: Automatic detection and fix of common replication issues:
  - Server-id conflicts
  - User creation errors (MySQL 8.0+)
  - Duplicate key errors during failover
- **Multiple Backup Methods**: Lock, master-data, GTID, and no-lock options
- **Production-Ready**: Comprehensive error handling and status reporting

## 📋 Table of Contents

- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Quick Start](#quick-start)
- [Step-by-Step Reproduction](#step-by-step-reproduction)
- [Scripts Documentation](#scripts-documentation)
- [Troubleshooting](#troubleshooting)
- [Advanced Usage](#advanced-usage)

## 🏗️ Architecture

```
┌─────────────────┐         ┌─────────────────┐
│   MySQL1:3306   │────────▶│   MySQL2:3307   │
│    (Master)     │  Binlog │    (Slave)      │
│   Read/Write    │  Stream │   Read-Only     │
└─────────────────┘         └─────────────────┘
        │                           │
        └───────────────┬───────────┘
                        │
              ┌─────────▼─────────┐
              │  Failover Scripts │
              │  - add-slave.sh   │
              │  - manual-failover│
              └───────────────────┘
```

## 🔧 Prerequisites

- Docker & Docker Compose
- Bash (for running scripts)
- MySQL client tools (`mysql`, `mysqldump`, `mysqladmin`)

## 🚀 Quick Start

1. **Clone the repository**
```bash
git clone <repository-url>
cd replication-test
```

2. **Start the environment**
```bash
docker compose up -d
```

3. **Wait for MySQL to initialize** (about 10-15 seconds)
```bash
sleep 15
```

4. **Set up replication**
```bash
docker compose exec mysql1 bash -c "cd /app && ./add-slave.sh \
  --master root:asdf1234@mysql1:3306 \
  --slave root:asdf1234@mysql2:3306 \
  --method lock --f"
```

5. **Verify replication**
```bash
docker compose exec mysql2 mysql -uroot -pasdf1234 \
  -e "SHOW SLAVE STATUS\G" 2>/dev/null | grep -E "Running|Behind"
```

## 🧪 Step-by-Step Reproduction

### Test 1: Initial Setup and Replication

```bash
# 1. Start with a clean environment
docker compose down -v
docker compose up -d
sleep 15

# 2. Set up replication (mysql1 as master, mysql2 as slave)
docker compose exec mysql1 bash -c "cd /app && ./add-slave.sh \
  --master root:asdf1234@mysql1:3306 \
  --slave root:asdf1234@mysql2:3306 \
  --method lock --f"

# 3. Insert test data on master
docker compose exec mysql1 mysql -uroot -pasdf1234 testdb \
  -e "INSERT INTO test_data (sample_data) VALUES ('test1'), ('test2'), ('test3');"

# 4. Verify data replicated to slave
echo "=== MASTER (mysql1) ==="
docker compose exec mysql1 mysql -uroot -pasdf1234 testdb \
  -e "SELECT * FROM test_data;"

echo "=== SLAVE (mysql2) ==="
docker compose exec mysql2 mysql -uroot -pasdf1234 testdb \
  -e "SELECT * FROM test_data;"
```

**Expected Result**: All 3 records appear on both servers.

### Test 2: Failover to mysql2

```bash
# 1. Perform failover (promote mysql2 to master)
docker compose exec mysql1 bash -c "cd /app && ./manual-failover.sh \
  --server1 root:asdf1234@mysql1:3306 \
  --server2 root:asdf1234@mysql2:3306 --f"

# 2. Insert data on new master (mysql2)
docker compose exec mysql2 mysql -uroot -pasdf1234 testdb \
  -e "INSERT INTO test_data (sample_data) VALUES ('after_failover');"

# 3. Verify replication (mysql2 -> mysql1)
docker compose exec mysql1 mysql -uroot -pasdf1234 testdb \
  -e "SELECT * FROM test_data WHERE sample_data = 'after_failover';"
```

**Expected Result**: The new record appears on mysql1 (now the slave).

### Test 3: Failback to mysql1

```bash
# 1. Failback to original topology
docker compose exec mysql1 bash -c "cd /app && ./manual-failover.sh \
  --server1 root:asdf1234@mysql1:3306 \
  --server2 root:asdf1234@mysql2:3306 --f"

# 2. Insert data on master (mysql1)
docker compose exec mysql1 mysql -uroot -pasdf1234 testdb \
  -e "INSERT INTO test_data (sample_data) VALUES ('failback_test');"

# 3. Verify replication (mysql1 -> mysql2)
docker compose exec mysql2 mysql -uroot -pasdf1234 testdb \
  -e "SELECT * FROM test_data WHERE sample_data = 'failback_test';"
```

**Expected Result**: Replication works in both directions.

### Test 4: Verify Replication Health

```bash
# Check slave status
docker compose exec mysql2 mysql -uroot -pasdf1234 \
  -e "SHOW SLAVE STATUS\G" 2>/dev/null | \
  grep -E "(Master_Host|Slave_IO_Running|Slave_SQL_Running|Seconds_Behind|Last_Error)"
```

**Expected Output**:
```
Master_Host: mysql1
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Seconds_Behind_Master: 0
Last_Error: 
```

## 📚 Scripts Documentation

### `add-slave.sh`

Sets up a new slave for an existing master with zero or minimal downtime.

**Usage:**
```bash
./add-slave.sh --master user:pass@host:port --slave user:pass@host:port [OPTIONS]
```

**Options:**
- `--method METHOD`: Backup method
  - `lock`: FLUSH TABLES WITH READ LOCK (brief write block, most consistent)
  - `master-data`: mysqldump --master-data (very brief lock)
  - `gtid`: GTID-based (no lock, requires GTID enabled)
  - `nolock`: No locking (may be inconsistent)
- `--repl-user USER`: Replication username (default: replicator)
- `--repl-pass PASS`: Replication password (default: asdf1234)
- `--f`: Force mode, skip confirmation

**Examples:**
```bash
# Standard setup with lock method
./add-slave.sh --master root:pass@mysql1:3306 \
               --slave root:pass@mysql2:3306 \
               --method lock

# GTID-based (zero downtime)
./add-slave.sh --master root:pass@mysql1:3306 \
               --slave root:pass@mysql2:3306 \
               --method gtid --f
```

**Features:**
- ✅ Automatic server-id conflict detection and resolution
- ✅ Dumps master data and restores on slave
- ✅ Configures replication with correct binlog position
- ✅ Sets slave to read-only mode
- ✅ Verifies replication is running

### `manual-failover.sh`

Performs manual failover between two MySQL servers, swapping master/slave roles.

**Usage:**
```bash
./manual-failover.sh --server1 user:pass@host:port --server2 user:pass@host:port [OPTIONS]
```

**Options:**
- `--f`: Force mode, skip confirmation
- `-h, --help`: Show help message

**Examples:**
```bash
# Interactive failover
./manual-failover.sh --server1 root:pass@mysql1:3306 \
                     --server2 root:pass@mysql2:3306

# Automatic failover (for scripts)
./manual-failover.sh --server1 root:pass@mysql1:3306 \
                     --server2 root:pass@mysql2:3306 --f
```

**Features:**
- ✅ Automatic topology detection
- ✅ Intelligent role swapping (promotes slave, demotes master)
- ✅ Server-id conflict resolution
- ✅ Automatic duplicate key error handling
- ✅ Real-time replication status display
- ✅ Handles both servers alive or one server down scenarios

## 🔍 Troubleshooting

### Server-ID Conflicts

**Symptom**: 
```
ERROR: source and replica have equal MySQL server ids
```

**Solution**: The scripts automatically detect and fix this. If you need to manually set:
```sql
SET GLOBAL server_id = 1;  -- On master
SET GLOBAL server_id = 2;  -- On slave
```

### Replication Not Starting

**Check slave status:**
```bash
docker compose exec mysql2 mysql -uroot -pasdf1234 \
  -e "SHOW SLAVE STATUS\G"
```

**Look for:**
- `Slave_IO_Running: No` or `Slave_SQL_Running: No`
- `Last_IO_Error` or `Last_SQL_Error` for details

**Common fixes:**
```sql
-- Skip one transaction (for duplicate key errors)
STOP SLAVE;
SET GLOBAL sql_slave_skip_counter = 1;
START SLAVE;

-- Or reset and reconfigure
STOP SLAVE;
RESET SLAVE ALL;
-- Then run add-slave.sh again
```

### Duplicate Key Errors (Error 1062)

The failover script automatically handles these, but if you need to manually fix:

```sql
-- On slave
STOP SLAVE;
SET GLOBAL sql_slave_skip_counter = 1;
START SLAVE;
SHOW SLAVE STATUS\G
```

### Connection Issues

**Verify containers are running:**
```bash
docker compose ps
```

**Check MySQL is ready:**
```bash
docker compose exec mysql1 mysqladmin ping -uroot -pasdf1234
docker compose exec mysql2 mysqladmin ping -uroot -pasdf1234
```

**Check network connectivity:**
```bash
docker compose exec mysql1 ping -c 3 mysql2
docker compose exec mysql2 ping -c 3 mysql1
```

## 🚀 Advanced Usage

### Custom Replication User

```bash
./add-slave.sh \
  --master root:pass@mysql1:3306 \
  --slave root:pass@mysql2:3306 \
  --repl-user custom_repl \
  --repl-pass secure_password \
  --f
```

### GTID-Based Replication

For zero-downtime setup (requires GTID enabled):

```bash
./add-slave.sh \
  --master root:pass@mysql1:3306 \
  --slave root:pass@mysql2:3306 \
  --method gtid \
  --f
```

### Monitoring Replication Lag

```bash
# Continuous monitoring
watch -n 1 'docker compose exec mysql2 mysql -uroot -pasdf1234 \
  -e "SHOW SLAVE STATUS\G" 2>/dev/null | \
  grep -E "(Running|Behind)"'
```

### Emergency Failover

If the master crashes:

```bash
# The script detects the master is down and promotes the slave
./manual-failover.sh \
  --server1 root:pass@<dead_master>:3306 \
  --server2 root:pass@<live_slave>:3306 \
  --f
```

## 📁 Project Structure

```
.
├── compose.yaml              # Docker Compose configuration
├── .env                      # Environment variables
├── schema.sql                # Initial database schema
├── mysql1.cnf                # MySQL 1 configuration (optional)
├── mysql2.cnf                # MySQL 2 configuration (optional)
├── add-slave.sh              # Slave addition script
├── manual-failover.sh        # Failover automation script
├── GENERIC-FAILOVER-README.md # Generic failover documentation
└── README.md                 # This file
```

## 🔒 Security Considerations

**For Production Use:**

1. **Change default passwords** in `.env` file
2. **Use SSL/TLS** for replication connections
3. **Restrict network access** using firewalls
4. **Use strong replication credentials**
5. **Enable audit logging** for compliance
6. **Regular backups** independent of replication

Example secure setup:
```bash
# Generate strong password
REPL_PASS=$(openssl rand -base64 32)

./add-slave.sh \
  --master root:${STRONG_PASS}@mysql1:3306 \
  --slave root:${STRONG_PASS}@mysql2:3306 \
  --repl-user replicator \
  --repl-pass ${REPL_PASS} \
  --f
```

## 📊 Performance Tuning

### For High-Volume Environments

Add to `mysql.cnf`:
```ini
[mysqld]
# Replication performance
slave_parallel_workers = 4
slave_parallel_type = LOGICAL_CLOCK
slave_preserve_commit_order = 1

# Binary log performance
binlog_group_commit_sync_delay = 1000
binlog_group_commit_sync_no_delay_count = 100

# Network tuning
max_allowed_packet = 64M
slave_net_timeout = 30
```

## 🧪 Testing Checklist

- [ ] Initial replication setup works
- [ ] Data replicates master → slave
- [ ] Failover to slave succeeds
- [ ] Data replicates in new direction
- [ ] Failback to original master works
- [ ] Server-id conflicts are auto-resolved
- [ ] Duplicate key errors are handled
- [ ] Replication lag is minimal (< 1s)
- [ ] Both servers can be masters
- [ ] Failed server rejoins as slave

## 🤝 Contributing

Contributions are welcome! Please:

1. Fork the repository
2. Create a feature branch
3. Test your changes thoroughly
4. Submit a pull request

## 📝 License

This project is provided as-is for educational and production use.

## 🙏 Acknowledgments

- MySQL Replication Documentation
- Docker Community
- Shell Scripting Best Practices

## 📞 Support

For issues, questions, or contributions:
- Open an issue on GitHub
- Check the [Troubleshooting](#troubleshooting) section
- Review MySQL replication logs: `docker compose logs mysql1 mysql2`

---

**Made with ❤️ for reliable MySQL replication**
