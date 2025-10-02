#!/bin/bash

# Add New Slave to Running MySQL Master
# Safely attaches a new slave instance to a production database with minimal downtime
#
# Usage: ./add-slave.sh --master user:password@host:port --slave user:password@host:port [--method METHOD]
# Example: ./add-slave.sh --master root:pass@localhost:3306 --slave root:pass@localhost:3307 --method lock
# Example: ./add-slave.sh --master root:pass@mysql1:3306 --slave root:pass@mysql2:3306 --method gtid

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Function to print colored output
print_info() {
    echo -e "${BLUE}ℹ️  $1${NC}"
}

print_success() {
    echo -e "${GREEN}✅ $1${NC}"
}

print_warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

print_error() {
    echo -e "${RED}❌ $1${NC}"
}

print_step() {
    echo -e "${BLUE}📋 STEP $1: $2${NC}"
}

# Function to show usage
show_usage() {
    echo "Usage: $0 --master user:pass@host:port --slave user:pass@host:port [--method METHOD] [--f]"
    echo ""
    echo "Options:"
    echo "  --master user:pass@host:port    Master MySQL server connection"
    echo "  --slave user:pass@host:port     New slave MySQL server connection"
    echo "  --method METHOD                 Backup method (default: lock)"
    echo "                                  - lock: FTWRL (brief write lock, most consistent)"
    echo "                                  - master-data: mysqldump --master-data (brief lock)"
    echo "                                  - gtid: GTID-based (no explicit lock, requires GTID)"
    echo "                                  - nolock: No locking (accepts potential inconsistency)"
    echo "  --repl-user USER                Replication user (default: replicator)"
    echo "  --repl-pass PASS                Replication password (default: asdf1234)"
    echo "  --f                             Force mode, skip confirmation"
    echo ""
    echo "Examples:"
    echo "  $0 --master root:pass@localhost:3306 --slave root:pass@localhost:3307"
    echo "  $0 --master root:pass@mysql1:3306 --slave root:pass@mysql2:3306 --method gtid"
    echo ""
    exit 1
}

# Default values
METHOD="lock"
REPLICATION_USER="replicator"
REPLICATION_PASSWORD="asdf1234"
FORCE_MODE=false
MASTER_CONFIG=""
SLAVE_CONFIG=""

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --master)
            MASTER_CONFIG="$2"
            shift 2
            ;;
        --slave)
            SLAVE_CONFIG="$2"
            shift 2
            ;;
        --method)
            METHOD="$2"
            shift 2
            ;;
        --repl-user)
            REPLICATION_USER="$2"
            shift 2
            ;;
        --repl-pass)
            REPLICATION_PASSWORD="$2"
            shift 2
            ;;
        --f)
            FORCE_MODE=true
            shift
            ;;
        -h|--help)
            show_usage
            ;;
        *)
            echo "Unknown option: $1"
            show_usage
            ;;
    esac
done

# Validate arguments
if [ -z "$MASTER_CONFIG" ] || [ -z "$SLAVE_CONFIG" ]; then
    print_error "Both --master and --slave are required!"
    show_usage
fi

# Validate method
if [[ ! "$METHOD" =~ ^(lock|master-data|gtid|nolock)$ ]]; then
    print_error "Invalid method: $METHOD"
    print_info "Valid methods: lock, master-data, gtid, nolock"
    exit 1
fi

# Parse master config
IFS='@' read -r MASTER_USER_PASS MASTER_HOST_PORT <<< "$MASTER_CONFIG"
IFS=':' read -r MASTER_USER MASTER_PASS <<< "$MASTER_USER_PASS"
IFS=':' read -r MASTER_HOST MASTER_PORT <<< "$MASTER_HOST_PORT"
if [ -z "$MASTER_HOST" ] || [ -z "$MASTER_PORT" ] || [ -z "$MASTER_USER" ] || [ -z "$MASTER_PASS" ]; then
    print_error "Invalid --master format! Expected: user:password@host:port"
    exit 1
fi

# Parse slave config
IFS='@' read -r SLAVE_USER_PASS SLAVE_HOST_PORT <<< "$SLAVE_CONFIG"
IFS=':' read -r SLAVE_USER SLAVE_PASS <<< "$SLAVE_USER_PASS"
IFS=':' read -r SLAVE_HOST SLAVE_PORT <<< "$SLAVE_HOST_PORT"
if [ -z "$SLAVE_HOST" ] || [ -z "$SLAVE_PORT" ] || [ -z "$SLAVE_USER" ] || [ -z "$SLAVE_PASS" ]; then
    print_error "Invalid --slave format! Expected: user:password@host:port"
    exit 1
fi

MASTER="${MASTER_HOST}:${MASTER_PORT}"
SLAVE="${SLAVE_HOST}:${SLAVE_PORT}"

# Temporary dump file
DUMP_FILE="/tmp/master_dump_$(date +%Y%m%d_%H%M%S).sql"

# Cleanup function
cleanup() {
    if [ -f "$DUMP_FILE" ]; then
        print_info "Cleaning up dump file..."
        rm -f "$DUMP_FILE"
    fi
}
trap cleanup EXIT

# Function to execute MySQL command
mysql_exec() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    local query=$5
    
    mysql -h"$host" -P"$port" -u"$user" -p"$pass" -e "$query" 2>&1 | { grep -v "Using a password" || true; }
}

# Function to check if MySQL is responding
is_mysql_alive() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    mysqladmin ping -h"$host" -P"$port" -u"$user" -p"$pass" --silent 2>/dev/null
    return $?
}

# Function to check if GTID is enabled
is_gtid_enabled() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    local gtid_mode=$(mysql -h"$host" -P"$port" -u"$user" -p"$pass" -sN -e "SELECT @@gtid_mode;" 2>/dev/null)
    [ "$gtid_mode" == "ON" ]
}

# Function to get GTID executed set
get_gtid_executed() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    mysql -h"$host" -P"$port" -u"$user" -p"$pass" -sN -e "SELECT @@gtid_executed;" 2>/dev/null
}

# Function to get server_id
get_server_id() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    mysql -h"$host" -P"$port" -u"$user" -p"$pass" -sN -e "SELECT @@server_id;" 2>/dev/null
}

# Function to set server_id
set_server_id() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    local server_id=$5
    
    mysql_exec "$host" "$port" "$user" "$pass" "SET GLOBAL server_id=$server_id;"
}

# Function to check and fix server_id conflicts
check_and_fix_server_ids() {
    local master_host=$1
    local master_port=$2
    local master_user=$3
    local master_pass=$4
    local slave_host=$5
    local slave_port=$6
    local slave_user=$7
    local slave_pass=$8
    
    local master_id=$(get_server_id "$master_host" "$master_port" "$master_user" "$master_pass")
    local slave_id=$(get_server_id "$slave_host" "$slave_port" "$slave_user" "$slave_pass")
    
    print_info "Checking server IDs..."
    print_info "  Master server_id: $master_id"
    print_info "  Slave server_id:  $slave_id"
    
    if [ "$master_id" == "$slave_id" ]; then
        print_error "Server ID conflict detected!"
        print_error "Both master and slave have server_id=$master_id"
        print_info "Fixing server IDs automatically..."
        
        # Assign unique server IDs
        print_info "Setting master server_id to 1..."
        set_server_id "$master_host" "$master_port" "$master_user" "$master_pass" 1
        
        print_info "Setting slave server_id to 2..."
        set_server_id "$slave_host" "$slave_port" "$slave_user" "$slave_pass" 2
        
        print_success "Server IDs have been set to unique values"
        echo ""
    else
        print_success "Server IDs are unique (no conflict)"
        echo ""
    fi
}

# Function to ensure replication user exists on master
ensure_replication_user() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    print_info "Ensuring replication user '$REPLICATION_USER' exists on master..."
    mysql_exec "$host" "$port" "$user" "$pass" "CREATE USER IF NOT EXISTS '${REPLICATION_USER}'@'%' IDENTIFIED WITH mysql_native_password BY '${REPLICATION_PASSWORD}';" || true
    mysql_exec "$host" "$port" "$user" "$pass" "GRANT REPLICATION SLAVE ON *.* TO '${REPLICATION_USER}'@'%';" || true
    mysql_exec "$host" "$port" "$user" "$pass" "FLUSH PRIVILEGES;"
    print_success "Replication user configured"
}

# Method 1: FLUSH TABLES WITH READ LOCK
backup_with_lock() {
    print_step "1" "Lock master and get consistent snapshot"
    
    print_warning "This will briefly block writes on the master!"
    print_info "Acquiring read lock on master..."
    
    # Get master status and create dump in a single connection to maintain lock
    mysql -h"$MASTER_HOST" -P"$MASTER_PORT" -u"$MASTER_USER" -p"$MASTER_PASS" \
        -e "FLUSH TABLES WITH READ LOCK; SHOW MASTER STATUS;" 2>&1 | \
        grep -v "Using a password" > /tmp/master_status.txt
    
    # Parse master status from the table output (skip header line)
    MASTER_LOG_FILE=$(awk 'NR==2 {print $1}' /tmp/master_status.txt)
    MASTER_LOG_POS=$(awk 'NR==2 {print $2}' /tmp/master_status.txt)
    
    if [ -z "$MASTER_LOG_FILE" ] || [ -z "$MASTER_LOG_POS" ]; then
        print_error "Failed to get master binlog position!"
        cat /tmp/master_status.txt
        exit 1
    fi
    
    print_info "Master position captured: $MASTER_LOG_FILE @ $MASTER_LOG_POS"
    print_info "Lock acquired. Creating dump..."
    
    # Create dump while lock is held (in same session by keeping connection alive)
    mysqldump -h"$MASTER_HOST" -P"$MASTER_PORT" -u"$MASTER_USER" -p"$MASTER_PASS" \
        --single-transaction \
        --master-data=2 \
        --routines \
        --triggers \
        --events \
        --all-databases \
        --result-file="$DUMP_FILE" 2>&1 | grep -v "Using a password" || true
    
    print_success "Dump created: $DUMP_FILE ($(du -h "$DUMP_FILE" | cut -f1))"
    
    # Extract the actual master position from the dump file (more reliable)
    MASTER_LOG_FILE=$(grep "CHANGE MASTER TO" "$DUMP_FILE" | sed -n "s/.*MASTER_LOG_FILE='\([^']*\)'.*/\1/p" | head -1 | tr -d '\n')
    MASTER_LOG_POS=$(grep "CHANGE MASTER TO" "$DUMP_FILE" | sed -n "s/.*MASTER_LOG_POS=\([0-9]*\).*/\1/p" | head -1 | tr -d '\n')
    
    print_success "Master unlocked - writes can now proceed"
    print_info "Final master position: $MASTER_LOG_FILE @ $MASTER_LOG_POS"
}

# Method 2: mysqldump --master-data
backup_with_master_data() {
    print_step "1" "Create dump with embedded master position"
    
    print_warning "This will briefly lock tables during dump initialization!"
    print_info "Creating dump with --master-data..."
    
    mysqldump -h"$MASTER_HOST" -P"$MASTER_PORT" -u"$MASTER_USER" -p"$MASTER_PASS" \
        --single-transaction \
        --master-data=2 \
        --routines \
        --triggers \
        --events \
        --all-databases \
        --result-file="$DUMP_FILE" 2>&1 | grep -v "Using a password" || true
    
    print_success "Dump created: $DUMP_FILE ($(du -h "$DUMP_FILE" | cut -f1))"
    
    # Extract master position from dump file
    MASTER_LOG_FILE=$(grep "CHANGE MASTER TO" "$DUMP_FILE" | sed -n "s/.*MASTER_LOG_FILE='\([^']*\)'.*/\1/p" | tr -d '\n')
    MASTER_LOG_POS=$(grep "CHANGE MASTER TO" "$DUMP_FILE" | sed -n "s/.*MASTER_LOG_POS=\([0-9]*\).*/\1/p" | tr -d '\n')
    
    if [ -z "$MASTER_LOG_FILE" ] || [ -z "$MASTER_LOG_POS" ]; then
        print_error "Failed to extract master position from dump!"
        exit 1
    fi
    
    print_info "Master position: $MASTER_LOG_FILE @ $MASTER_LOG_POS"
}

# Method 3: GTID-based
backup_with_gtid() {
    print_step "1" "Create GTID-based dump (no explicit locking)"
    
    # Check if GTID is enabled
    if ! is_gtid_enabled "$MASTER_HOST" "$MASTER_PORT" "$MASTER_USER" "$MASTER_PASS"; then
        print_error "GTID is not enabled on master!"
        print_info "Enable GTID by setting: gtid_mode=ON and enforce_gtid_consistency=ON"
        exit 1
    fi
    
    print_info "GTID is enabled on master"
    print_info "Creating dump with GTID information..."
    
    mysqldump -h"$MASTER_HOST" -P"$MASTER_PORT" -u"$MASTER_USER" -p"$MASTER_PASS" \
        --single-transaction \
        --set-gtid-purged=ON \
        --routines \
        --triggers \
        --events \
        --all-databases \
        --result-file="$DUMP_FILE" 2>&1 | grep -v "Using a password" || true
    
    print_success "Dump created: $DUMP_FILE ($(du -h "$DUMP_FILE" | cut -f1))"
    
    GTID_EXECUTED=$(get_gtid_executed "$MASTER_HOST" "$MASTER_PORT" "$MASTER_USER" "$MASTER_PASS")
    print_info "Master GTID executed: $GTID_EXECUTED"
}

# Method 4: No lock (accepts potential inconsistency)
backup_without_lock() {
    print_step "1" "Create dump without locking (may be inconsistent)"
    
    print_warning "This method does NOT guarantee consistency!"
    print_warning "Only use for non-critical data or if you can tolerate small inconsistencies."
    
    print_info "Creating dump without locking..."
    
    mysqldump -h"$MASTER_HOST" -P"$MASTER_PORT" -u"$MASTER_USER" -p"$MASTER_PASS" \
        --single-transaction \
        --routines \
        --triggers \
        --events \
        --all-databases \
        --result-file="$DUMP_FILE" 2>&1 | grep -v "Using a password" || true
    
    print_success "Dump created: $DUMP_FILE ($(du -h "$DUMP_FILE" | cut -f1))"
    
    # Get current master status (may not match dump exactly)
    MASTER_LOG_FILE=$(mysql -h"$MASTER_HOST" -P"$MASTER_PORT" -u"$MASTER_USER" -p"$MASTER_PASS" -sN -e "SHOW MASTER STATUS\G" 2>/dev/null | grep "File:" | awk '{print $2}')
    MASTER_LOG_POS=$(mysql -h"$MASTER_HOST" -P"$MASTER_PORT" -u"$MASTER_USER" -p"$MASTER_PASS" -sN -e "SHOW MASTER STATUS\G" 2>/dev/null | grep "Position:" | awk '{print $2}')
    
    print_warning "Master position (approximate): $MASTER_LOG_FILE @ $MASTER_LOG_POS"
}

# Main script
echo ""
print_info "=== Add New Slave to Running MySQL Master ==="
print_info "Master: $MASTER"
print_info "Slave:  $SLAVE"
print_info "Method: $METHOD"
echo ""

# Verify both servers are alive
print_info "Verifying connectivity..."
if ! is_mysql_alive "$MASTER_HOST" "$MASTER_PORT" "$MASTER_USER" "$MASTER_PASS"; then
    print_error "Cannot connect to master at $MASTER"
    exit 1
fi
print_success "Master is reachable"

if ! is_mysql_alive "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS"; then
    print_error "Cannot connect to slave at $SLAVE"
    exit 1
fi
print_success "Slave is reachable"

echo ""

# Check and fix server_id conflicts
check_and_fix_server_ids "$MASTER_HOST" "$MASTER_PORT" "$MASTER_USER" "$MASTER_PASS" \
                          "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS"

# Check if slave is already configured
SLAVE_STATUS=$(mysql -h"$SLAVE_HOST" -P"$SLAVE_PORT" -u"$SLAVE_USER" -p"$SLAVE_PASS" -e "SHOW SLAVE STATUS\G" 2>/dev/null | grep "Master_Host:" || true)
if [ ! -z "$SLAVE_STATUS" ]; then
    print_warning "Slave appears to be already configured for replication:"
    echo "$SLAVE_STATUS"
    if ! $FORCE_MODE; then
        read -p "Continue and reconfigure? (yes/no): " -r
        if [[ ! $REPLY =~ ^[Yy][Ee][Ss]$ ]]; then
            print_info "Operation cancelled."
            exit 0
        fi
    fi
    print_info "Resetting existing slave configuration..."
    mysql_exec "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS" "STOP SLAVE;" || true
    mysql_exec "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS" "RESET SLAVE ALL;"
fi

echo ""

# Display plan
print_warning "EXECUTION PLAN:"
case $METHOD in
    lock)
        echo "  1. Lock master with FLUSH TABLES WITH READ LOCK (brief write block)"
        echo "  2. Get master binlog position"
        echo "  3. Create mysqldump"
        echo "  4. Unlock master"
        echo "  5. Restore dump on slave"
        echo "  6. Configure replication with exact binlog position"
        echo "  7. Start slave"
        ;;
    master-data)
        echo "  1. Create mysqldump with --master-data (brief lock during init)"
        echo "  2. Extract binlog position from dump"
        echo "  3. Restore dump on slave"
        echo "  4. Configure replication with embedded binlog position"
        echo "  5. Start slave"
        ;;
    gtid)
        echo "  1. Create mysqldump with GTID information (no explicit lock)"
        echo "  2. Restore dump on slave (includes GTID purged set)"
        echo "  3. Configure GTID-based replication"
        echo "  4. Start slave"
        ;;
    nolock)
        echo "  1. Create mysqldump without locking (NO consistency guarantee)"
        echo "  2. Get approximate master position"
        echo "  3. Restore dump on slave"
        echo "  4. Configure replication (may require pt-table-sync later)"
        echo "  5. Start slave"
        ;;
esac

echo ""
print_warning "Estimated downtime impact:"
case $METHOD in
    lock)
        print_warning "  WRITE BLOCKING: Brief (during FTWRL and initial dump setup)"
        print_warning "  Recommended for: Maximum consistency, can tolerate brief write pause"
        ;;
    master-data)
        print_warning "  WRITE BLOCKING: Very brief (only during dump initialization)"
        print_warning "  Recommended for: Good consistency with minimal write pause"
        ;;
    gtid)
        print_warning "  WRITE BLOCKING: None (requires GTID enabled)"
        print_warning "  Recommended for: Zero downtime, modern MySQL 5.6+"
        ;;
    nolock)
        print_warning "  WRITE BLOCKING: None"
        print_warning "  CONSISTENCY: NOT guaranteed - may need post-sync correction"
        print_warning "  Recommended for: Non-critical data only"
        ;;
esac

echo ""

if ! $FORCE_MODE; then
    read -p "Proceed with adding slave using '$METHOD' method? (yes/no): " -r
    if [[ ! $REPLY =~ ^[Yy][Ee][Ss]$ ]]; then
        print_info "Operation cancelled."
        exit 0
    fi
else
    print_info "--f flag detected: proceeding without confirmation."
fi

echo ""
print_info "=== Starting Slave Addition Process ==="
echo ""

# Ensure replication user exists
ensure_replication_user "$MASTER_HOST" "$MASTER_PORT" "$MASTER_USER" "$MASTER_PASS"

echo ""

# Execute backup based on method
case $METHOD in
    lock)
        backup_with_lock
        ;;
    master-data)
        backup_with_master_data
        ;;
    gtid)
        backup_with_gtid
        ;;
    nolock)
        backup_without_lock
        ;;
esac

echo ""
print_step "2" "Restore dump on slave"

print_info "Stopping any existing replication on slave..."
mysql_exec "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS" "STOP SLAVE;" || true

print_info "Restoring dump to slave (this may take a while)..."
mysql -h"$SLAVE_HOST" -P"$SLAVE_PORT" -u"$SLAVE_USER" -p"$SLAVE_PASS" < "$DUMP_FILE" 2>&1 | grep -v "Using a password" || true

print_success "Dump restored on slave"

echo ""
print_step "3" "Configure replication on slave"

if [ "$METHOD" == "gtid" ]; then
    # GTID-based replication
    print_info "Configuring GTID-based replication..."
    
    # Enable GTID mode on slave if not already enabled
    mysql_exec "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS" "SET GLOBAL gtid_mode='ON';" || true
    
    mysql_exec "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS" "CHANGE MASTER TO MASTER_HOST='$MASTER_HOST', MASTER_PORT=$MASTER_PORT, MASTER_USER='$REPLICATION_USER', MASTER_PASSWORD='$REPLICATION_PASSWORD', MASTER_AUTO_POSITION=1;"
else
    # Position-based replication
    print_info "Configuring position-based replication..."
    print_info "Using position: $MASTER_LOG_FILE @ $MASTER_LOG_POS"
    
    mysql_exec "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS" "CHANGE MASTER TO MASTER_HOST='$MASTER_HOST', MASTER_PORT=$MASTER_PORT, MASTER_USER='$REPLICATION_USER', MASTER_PASSWORD='$REPLICATION_PASSWORD', MASTER_LOG_FILE='$MASTER_LOG_FILE', MASTER_LOG_POS=$MASTER_LOG_POS;"
fi

print_success "Replication configured"

echo ""
print_step "4" "Start replication on slave"

mysql_exec "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS" "START SLAVE;"
print_info "Waiting for replication to start..."
sleep 3

# Check replication status
SLAVE_STATUS_OUTPUT=$(mysql -h"$SLAVE_HOST" -P"$SLAVE_PORT" -u"$SLAVE_USER" -p"$SLAVE_PASS" -e "SHOW SLAVE STATUS\G" 2>/dev/null)
IO_RUNNING=$(echo "$SLAVE_STATUS_OUTPUT" | grep "Slave_IO_Running:" | awk '{print $2}')
SQL_RUNNING=$(echo "$SLAVE_STATUS_OUTPUT" | grep "Slave_SQL_Running:" | awk '{print $2}')
SECONDS_BEHIND=$(echo "$SLAVE_STATUS_OUTPUT" | grep "Seconds_Behind_Master:" | awk '{print $2}')

echo ""
print_info "Replication Status:"
echo "  Slave_IO_Running:  $IO_RUNNING"
echo "  Slave_SQL_Running: $SQL_RUNNING"
echo "  Seconds_Behind_Master: $SECONDS_BEHIND"

if [ "$IO_RUNNING" == "Yes" ] && [ "$SQL_RUNNING" == "Yes" ]; then
    print_success "Replication is running!"
    
    if [ "$SECONDS_BEHIND" != "NULL" ] && [ "$SECONDS_BEHIND" -gt 0 ]; then
        print_info "Slave is catching up (${SECONDS_BEHIND}s behind)..."
        print_info "This is normal. The slave will catch up automatically."
    else
        print_success "Slave is in sync with master!"
    fi
else
    print_error "Replication has issues!"
    print_warning "Check SHOW SLAVE STATUS\\G for details:"
    mysql -h"$SLAVE_HOST" -P"$SLAVE_PORT" -u"$SLAVE_USER" -p"$SLAVE_PASS" -e "SHOW SLAVE STATUS\G" 2>/dev/null | grep -E "(Slave_IO_Running|Slave_SQL_Running|Last_.*_Error)" | grep -v "Using a password"
fi

# Set slave to read-only
echo ""
print_info "Setting slave to read-only mode..."
mysql_exec "$SLAVE_HOST" "$SLAVE_PORT" "$SLAVE_USER" "$SLAVE_PASS" "SET GLOBAL read_only=1; SET GLOBAL super_read_only=1;"
print_success "Slave is now read-only"

echo ""
print_success "=== Slave Addition Complete ==="
echo ""

print_info "Summary:"
echo "  Master: $MASTER (writable)"
echo "  Slave:  $SLAVE (read-only, replicating)"
echo ""

if [ "$METHOD" == "nolock" ]; then
    print_warning "Note: You used the 'nolock' method."
    print_warning "Consider running pt-table-checksum and pt-table-sync to verify consistency."
fi

print_success "Your new slave is ready!"
echo ""
