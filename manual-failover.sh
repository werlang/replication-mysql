#!/bin/bash

# MySQL Manual Failover Script
# Works with any MySQL servers (Docker, remote hosts, etc.)
#
# Usage: ./manual-failover.sh [--f] --server1 user:password@host:port --server2 user:password@host:port
# Example: ./manual-failover.sh --server1 root:pass123@localhost:3306 --server2 root:pass456@192.168.1.10:3307 --f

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

# Function to show usage
show_usage() {
    echo "Usage: $0 [--f] --server1 host:port:user:password --server2 host:port:user:password"
    echo ""
    echo "Options:"
    echo "  --f                          Force mode, skip confirmation"
    echo "  --server1 user:pass@host:port   First MySQL server connection details"
    echo "  --server2 user:pass@host:port   Second MySQL server connection details"
    echo ""
    echo "Examples:"
    echo "  $0 --server1 root:pass1@localhost:3306 --server2 root:pass2@localhost:3307"
    echo "  $0 --f --server1 admin:secret@db1.example.com:3306 --server2 admin:secret@db2.example.com:3306"
    echo "  $0 --server1 root:password@mysql1:3306 --server2 root:password@mysql2:3306"
    echo ""
    echo "Note: When using 127.0.0.1 or localhost in Docker, ensure both containers can reach each other"
    echo "      Use container hostnames (e.g., mysql1, mysql2) for reliable replication setup"
    echo "      Replication user credentials are taken from first server's config"
    exit 1
}

# Parse command line arguments
FORCE_MODE=false
SERVER1_CONFIG=""
SERVER2_CONFIG=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --f)
            FORCE_MODE=true
            shift
            ;;
        --server1)
            SERVER1_CONFIG="$2"
            shift 2
            ;;
        --server2)
            SERVER2_CONFIG="$2"
            shift 2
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
if [ -z "$SERVER1_CONFIG" ] || [ -z "$SERVER2_CONFIG" ]; then
    print_error "Both --server1 and --server2 are required!"
    show_usage
fi

# Parse server1 config
IFS='@' read -r SERVER1_USER_PASS SERVER1_HOST_PORT <<< "$SERVER1_CONFIG"
IFS=':' read -r SERVER1_USER SERVER1_PASS <<< "$SERVER1_USER_PASS"
IFS=':' read -r SERVER1_HOST SERVER1_PORT <<< "$SERVER1_HOST_PORT"
if [ -z "$SERVER1_HOST" ] || [ -z "$SERVER1_PORT" ] || [ -z "$SERVER1_USER" ] || [ -z "$SERVER1_PASS" ]; then
    print_error "Invalid --server1 format! Expected: user:password@host:port"
    exit 1
fi

# Parse server2 config
IFS='@' read -r SERVER2_USER_PASS SERVER2_HOST_PORT <<< "$SERVER2_CONFIG"
IFS=':' read -r SERVER2_USER SERVER2_PASS <<< "$SERVER2_USER_PASS"
IFS=':' read -r SERVER2_HOST SERVER2_PORT <<< "$SERVER2_HOST_PORT"
if [ -z "$SERVER2_HOST" ] || [ -z "$SERVER2_PORT" ] || [ -z "$SERVER2_USER" ] || [ -z "$SERVER2_PASS" ]; then
    print_error "Invalid --server2 format! Expected: user:password@host:port"
    exit 1
fi

# Server identifiers for display
SERVER1="${SERVER1_HOST}:${SERVER1_PORT}"
SERVER2="${SERVER2_HOST}:${SERVER2_PORT}"

# Replication user - get from first server or use defaults
REPLICATION_USER="replicator"
REPLICATION_PASSWORD="asdf1234"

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
    
    mysqladmin ping -h"$host" -P"$port" -u"$user" -p"$pass" --silent 2>/dev/null >/dev/null
    return $?
}

# Function to get slave status from a server
get_slave_status() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    mysql -h"$host" -P"$port" -u"$user" -p"$pass" -e "SHOW SLAVE STATUS\G" 2>/dev/null
}

# Function to get the master host from slave status
get_master_host() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    get_slave_status "$host" "$port" "$user" "$pass" | grep "Master_Host:" | awk '{print $2}'
}

# Function to get the master port from slave status
get_master_port() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    get_slave_status "$host" "$port" "$user" "$pass" | grep "Master_Port:" | awk '{print $2}'
}

# Function to check if server is a slave
is_slave() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    local master_host=$(get_master_host "$host" "$port" "$user" "$pass")
    [ ! -z "$master_host" ]
}

# Function to get read_only status
is_read_only() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    local readonly=$(mysql -h"$host" -P"$port" -u"$user" -p"$pass" -e "SELECT @@read_only;" 2>/dev/null | tail -1)
    [ "$readonly" == "1" ]
}

# Function to get server_id
get_server_id() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    
    mysql -h"$host" -P"$port" -u"$user" -p"$pass" -e "SELECT @@server_id;" 2>/dev/null | tail -1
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

# Function to promote slave to master
promote_to_master() {
    local host=$1
    local port=$2
    local user=$3
    local pass=$4
    local server_name=$5
    
    print_info "Promoting $server_name to MASTER..."
    
    # Stop slave
    print_info "Stopping slave on $server_name..."
    mysql_exec "$host" "$port" "$user" "$pass" "STOP SLAVE;" || true
    
    # Reset slave configuration
    print_info "Resetting slave configuration on $server_name..."
    mysql_exec "$host" "$port" "$user" "$pass" "RESET SLAVE ALL;"
    
    # Disable read_only
    print_info "Making $server_name writable..."
    mysql_exec "$host" "$port" "$user" "$pass" "SET GLOBAL read_only=0; SET GLOBAL super_read_only=0;"
    
    # Ensure replicator user exists (in case this server becomes master)
    print_info "Ensuring replicator user exists on $server_name..."
    mysql_exec "$host" "$port" "$user" "$pass" "CREATE USER IF NOT EXISTS '${REPLICATION_USER}'@'%' IDENTIFIED WITH mysql_native_password BY '${REPLICATION_PASSWORD}';" || true
    mysql_exec "$host" "$port" "$user" "$pass" "GRANT REPLICATION SLAVE ON *.* TO '${REPLICATION_USER}'@'%';" || true
    mysql_exec "$host" "$port" "$user" "$pass" "FLUSH PRIVILEGES;"
    
    print_success "$server_name is now MASTER"
}

# Function to demote master to slave
demote_to_slave() {
    local old_master_host=$1
    local old_master_port=$2
    local old_master_user=$3
    local old_master_pass=$4
    local old_master_name=$5
    local new_master_host=$6
    local new_master_port=$7
    local new_master_user=$8
    local new_master_pass=$9
    local new_master_name=${10}
    
    print_info "Demoting $old_master_name to SLAVE of $new_master_name..."
    
    # Stop any existing slave processes
    mysql_exec "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" "STOP SLAVE;" || true
    
    # Reset slave configuration
    mysql_exec "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" "RESET SLAVE ALL;"
    
    # Get current master position from new master
    print_info "Getting binlog position from $new_master_name..."
    MASTER_LOG_FILE=$(mysql -h"$new_master_host" -P"$new_master_port" -u"$new_master_user" -p"$new_master_pass" -e "SHOW MASTER STATUS\G" 2>/dev/null | grep "File:" | awk '{print $2}')
    MASTER_LOG_POS=$(mysql -h"$new_master_host" -P"$new_master_port" -u"$new_master_user" -p"$new_master_pass" -e "SHOW MASTER STATUS\G" 2>/dev/null | grep "Position:" | awk '{print $2}')
    
    print_info "Master position: $MASTER_LOG_FILE @ $MASTER_LOG_POS"
    
    # Configure as slave
    print_info "Configuring $old_master_name as slave of $new_master_name..."
    mysql_exec "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" "CHANGE MASTER TO MASTER_HOST='$new_master_host', MASTER_PORT=$new_master_port, MASTER_USER='$REPLICATION_USER', MASTER_PASSWORD='$REPLICATION_PASSWORD', MASTER_LOG_FILE='$MASTER_LOG_FILE', MASTER_LOG_POS=$MASTER_LOG_POS;"
    mysql_exec "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" "START SLAVE;"
    
    # Set read_only
    print_info "Setting $old_master_name to read-only..."
    mysql_exec "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" "SET GLOBAL read_only=1; SET GLOBAL super_read_only=1;"
    
    # Verify slave is running
    sleep 2
    local io_running=$(get_slave_status "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" | grep "Slave_IO_Running:" | awk '{print $2}')
    local sql_running=$(get_slave_status "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" | grep "Slave_SQL_Running:" | awk '{print $2}')
    local last_errno=$(get_slave_status "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" | grep "Last_SQL_Errno:" | awk '{print $2}')
    
    # Handle duplicate key errors (1062) by skipping them
    if [ "$sql_running" != "Yes" ] && [ "$last_errno" == "1062" ]; then
        print_warning "Duplicate key error detected (error 1062) - this is expected after failover"
        print_info "Skipping duplicate transactions and resuming replication..."
        mysql_exec "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" "STOP SLAVE; SET GLOBAL sql_slave_skip_counter = 1; START SLAVE;"
        sleep 2
        io_running=$(get_slave_status "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" | grep "Slave_IO_Running:" | awk '{print $2}')
        sql_running=$(get_slave_status "$old_master_host" "$old_master_port" "$old_master_user" "$old_master_pass" | grep "Slave_SQL_Running:" | awk '{print $2}')
    fi
    
    if [ "$io_running" == "Yes" ] && [ "$sql_running" == "Yes" ]; then
        print_success "$old_master_name is now SLAVE of $new_master_name (replication running)"
    else
        print_error "Replication may have issues on $old_master_name"
        print_warning "IO Running: $io_running, SQL Running: $sql_running"
    fi
}

# Main script
echo ""
print_info "=== MySQL Manual Failover Script ==="
print_info "Server 1: $SERVER1"
print_info "Server 2: $SERVER2"
echo ""

# Determine current topology
print_info "Detecting current topology..."
echo ""

SERVER1_ALIVE=false
SERVER2_ALIVE=false
SERVER1_IS_SLAVE=false
SERVER2_IS_SLAVE=false
SERVER1_SERVER_ID=""
SERVER2_SERVER_ID=""

if is_mysql_alive "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS"; then
    SERVER1_ALIVE=true
    SERVER1_SERVER_ID=$(get_server_id "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS")
    if is_slave "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS"; then
        SERVER1_IS_SLAVE=true
    fi
fi

if is_mysql_alive "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS"; then
    SERVER2_ALIVE=true
    SERVER2_SERVER_ID=$(get_server_id "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS")
    if is_slave "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS"; then
        SERVER2_IS_SLAVE=true
    fi
fi

# Check for server_id conflicts
if $SERVER1_ALIVE && $SERVER2_ALIVE; then
    if [ "$SERVER1_SERVER_ID" == "$SERVER2_SERVER_ID" ]; then
        print_error "Server ID conflict detected!"
        print_error "Both servers have server_id=$SERVER1_SERVER_ID"
        print_info "Fixing server IDs automatically..."
        
        # Set unique server IDs (use port numbers or sequential IDs)
        print_info "Setting $SERVER1 server_id to 1..."
        set_server_id "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS" 1
        
        print_info "Setting $SERVER2 server_id to 2..."
        set_server_id "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS" 2
        
        print_success "Server IDs have been set to unique values"
        echo ""
    fi
fi

# Display current status
print_info "Current Status:"
if $SERVER1_ALIVE; then
    if $SERVER1_IS_SLAVE; then
        MASTER_OF_1=$(get_master_host "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS")
        MASTER_PORT_1=$(get_master_port "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS")
        echo "  $SERVER1: 🔵 SLAVE of ${MASTER_OF_1}:${MASTER_PORT_1}"
    else
        echo "  $SERVER1: 🟢 MASTER"
    fi
else
    echo "  $SERVER1: 🔴 Not responding"
fi

if $SERVER2_ALIVE; then
    if $SERVER2_IS_SLAVE; then
        MASTER_OF_2=$(get_master_host "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS")
        MASTER_PORT_2=$(get_master_port "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS")
        echo "  $SERVER2: 🔵 SLAVE of ${MASTER_OF_2}:${MASTER_PORT_2}"
    else
        echo "  $SERVER2: 🟢 MASTER"
    fi
else
    echo "  $SERVER2: 🔴 Not responding"
fi

echo ""

# Check that at least one server is alive
if ! $SERVER1_ALIVE && ! $SERVER2_ALIVE; then
    print_error "Neither server is responding!"
    print_info "At least one server must be accessible to perform failover."
    exit 1
fi

# Determine what to do
CURRENT_MASTER=""
CURRENT_SLAVE=""

if $SERVER1_ALIVE && ! $SERVER1_IS_SLAVE; then
    CURRENT_MASTER="$SERVER1"
fi

if $SERVER2_ALIVE && ! $SERVER2_IS_SLAVE; then
    CURRENT_MASTER="$SERVER2"
fi

if $SERVER1_ALIVE && $SERVER1_IS_SLAVE; then
    CURRENT_SLAVE="$SERVER1"
fi

if $SERVER2_ALIVE && $SERVER2_IS_SLAVE; then
    CURRENT_SLAVE="$SERVER2"
fi

# Validate topology
if [ -z "$CURRENT_SLAVE" ]; then
    if [ "$CURRENT_MASTER" == "$SERVER1" ] && $SERVER2_ALIVE; then
        print_warning "$SERVER2 is running but not configured as a slave. It may be down or misconfigured."
        CURRENT_SLAVE="$SERVER2"
    elif [ "$CURRENT_MASTER" == "$SERVER2" ] && $SERVER1_ALIVE; then
        print_warning "$SERVER1 is running but not configured as a slave. It may be down or misconfigured."
        CURRENT_SLAVE="$SERVER1"
    else
        # If no slave found, check if one server is alive and the other is down
        if $SERVER1_ALIVE && ! $SERVER2_ALIVE; then
            print_warning "$SERVER2 appears to be down. Will promote $SERVER1 to master."
            CURRENT_SLAVE="$SERVER1"
            CURRENT_MASTER=""  # No current master since it's down
        elif $SERVER2_ALIVE && ! $SERVER1_ALIVE; then
            print_warning "$SERVER1 appears to be down. Will promote $SERVER2 to master."
            CURRENT_SLAVE="$SERVER2"
            CURRENT_MASTER=""  # No current master since it's down
        else
            print_error "Cannot determine slave server!"
            exit 1
        fi
    fi
fi

if [ -z "$CURRENT_MASTER" ] && [ -z "$CURRENT_SLAVE" ]; then
    print_error "No master or slave found! Both servers might be down."
    exit 1
fi

# Determine new topology
if [ "$CURRENT_SLAVE" == "$SERVER1" ]; then
    NEW_MASTER="$SERVER1"
    NEW_MASTER_HOST="$SERVER1_HOST"
    NEW_MASTER_PORT="$SERVER1_PORT"
    NEW_MASTER_USER="$SERVER1_USER"
    NEW_MASTER_PASS="$SERVER1_PASS"
    OLD_MASTER="$SERVER2"
    OLD_MASTER_HOST="$SERVER2_HOST"
    OLD_MASTER_PORT="$SERVER2_PORT"
    OLD_MASTER_USER="$SERVER2_USER"
    OLD_MASTER_PASS="$SERVER2_PASS"
else
    NEW_MASTER="$SERVER2"
    NEW_MASTER_HOST="$SERVER2_HOST"
    NEW_MASTER_PORT="$SERVER2_PORT"
    NEW_MASTER_USER="$SERVER2_USER"
    NEW_MASTER_PASS="$SERVER2_PASS"
    OLD_MASTER="$SERVER1"
    OLD_MASTER_HOST="$SERVER1_HOST"
    OLD_MASTER_PORT="$SERVER1_PORT"
    OLD_MASTER_USER="$SERVER1_USER"
    OLD_MASTER_PASS="$SERVER1_PASS"
fi

# Confirm failover
echo ""
print_warning "FAILOVER PLAN:"
if [ -z "$CURRENT_MASTER" ]; then
    print_warning "  Current Master: DOWN or unavailable"
else
    echo "  Current Master: $CURRENT_MASTER"
fi
echo "  Current Slave:  $CURRENT_SLAVE"
echo ""
echo "  → Promote $NEW_MASTER to MASTER"
if is_mysql_alive "$OLD_MASTER_HOST" "$OLD_MASTER_PORT" "$OLD_MASTER_USER" "$OLD_MASTER_PASS"; then
    echo "  → Demote $OLD_MASTER to SLAVE"
else
    print_warning "  → $OLD_MASTER is not available (will be configured as slave when it comes back)"
fi
echo ""

if ! $FORCE_MODE; then
    read -p "Do you want to proceed with failover? (yes/no): " -r
    if [[ ! $REPLY =~ ^[Yy][Ee][Ss]$ ]]; then
        print_info "Failover cancelled."
        exit 0
    fi
else
    print_info "--f flag detected: proceeding without confirmation."
fi

echo ""
print_info "=== Starting Failover ==="
echo ""

# Step 1: Promote slave to master
promote_to_master "$NEW_MASTER_HOST" "$NEW_MASTER_PORT" "$NEW_MASTER_USER" "$NEW_MASTER_PASS" "$NEW_MASTER"

echo ""

# Step 2: Demote old master to slave (if available)
if is_mysql_alive "$OLD_MASTER_HOST" "$OLD_MASTER_PORT" "$OLD_MASTER_USER" "$OLD_MASTER_PASS"; then
    demote_to_slave "$OLD_MASTER_HOST" "$OLD_MASTER_PORT" "$OLD_MASTER_USER" "$OLD_MASTER_PASS" "$OLD_MASTER" \
                    "$NEW_MASTER_HOST" "$NEW_MASTER_PORT" "$NEW_MASTER_USER" "$NEW_MASTER_PASS" "$NEW_MASTER"
else
    print_warning "$OLD_MASTER is not available. Skipping demotion."
    print_info "When $OLD_MASTER comes back, run this script again to configure it as a slave."
fi

echo ""
print_success "=== Failover Complete ==="
echo ""

# Display final status
print_info "Final Topology:"
if is_mysql_alive "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS"; then
    if is_slave "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS"; then
        MASTER=$(get_master_host "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS")
        MASTER_PORT=$(get_master_port "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS")
        READONLY=$(is_read_only "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS" && echo "read-only" || echo "writable")
        echo "  $SERVER1: SLAVE of ${MASTER}:${MASTER_PORT} ($READONLY)"
        get_slave_status "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS" | grep -E "(Slave_IO_Running|Slave_SQL_Running)" | sed 's/^/    /'
    else
        READONLY=$(is_read_only "$SERVER1_HOST" "$SERVER1_PORT" "$SERVER1_USER" "$SERVER1_PASS" && echo "read-only" || echo "writable")
        echo "  $SERVER1: MASTER ($READONLY)"
    fi
else
    echo "  $SERVER1: DOWN or not responding"
fi

if is_mysql_alive "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS"; then
    if is_slave "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS"; then
        MASTER=$(get_master_host "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS")
        MASTER_PORT=$(get_master_port "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS")
        READONLY=$(is_read_only "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS" && echo "read-only" || echo "writable")
        echo "  $SERVER2: SLAVE of ${MASTER}:${MASTER_PORT} ($READONLY)"
        get_slave_status "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS" | grep -E "(Slave_IO_Running|Slave_SQL_Running)" | sed 's/^/    /'
    else
        READONLY=$(is_read_only "$SERVER2_HOST" "$SERVER2_PORT" "$SERVER2_USER" "$SERVER2_PASS" && echo "read-only" || echo "writable")
        echo "  $SERVER2: MASTER ($READONLY)"
    fi
else
    echo "  $SERVER2: DOWN or not responding"
fi

echo ""
print_success "You can now connect to $NEW_MASTER for writes!"
echo ""
