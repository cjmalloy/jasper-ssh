#!/usr/bin/env bash
set -euo pipefail

info() { printf '\033[0;34m[INFO]\033[0m %s\n' "$*"; }
pass() {
    printf '\033[0;32m[PASS]\033[0m %s\n' "$*"
    summary+=("[PASS] $*")
}
fail() {
    printf '\033[0;31m[FAIL]\033[0m %s\n' "$*" >&2
    summary+=("[FAIL] $*")
    exit 1
}
wait_for_file() {
    local path=$1
    local attempt
    for ((attempt = 0; attempt < 10; attempt++)); do
        [ -e "$path" ] && return 0
        sleep 1
    done
    return 1
}
wait_for_exit() {
    local pid=$1
    local attempts=${2:-10}
    local attempt

    for ((attempt = 0; attempt < attempts; attempt++)); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 1
    done
    return 1
}

key_dir=/workspace/ssh_config
state_dir=/workspace/test_state
expected_token=test-token
expected_authorization=$(printf '%s %s' Bearer "$expected_token")
alice_pid=
alice_second_pid=
bob_pid=
charlie_pid=
restart_bob_pid=
unauthorized_pid=
drain_new_pid=
summary=()
summary_start_delimiter="=== TEST SUMMARY START ==="
summary_end_delimiter="=== TEST SUMMARY END ==="

cleanup() {
    [ -z "$alice_pid" ] || kill "$alice_pid" 2>/dev/null || true
    [ -z "$alice_second_pid" ] || kill "$alice_second_pid" 2>/dev/null || true
    [ -z "$bob_pid" ] || kill "$bob_pid" 2>/dev/null || true
    [ -z "$charlie_pid" ] || kill "$charlie_pid" 2>/dev/null || true
    [ -z "$restart_bob_pid" ] || kill "$restart_bob_pid" 2>/dev/null || true
    [ -z "$unauthorized_pid" ] || kill "$unauthorized_pid" 2>/dev/null || true
    [ -z "$drain_new_pid" ] || kill "$drain_new_pid" 2>/dev/null || true
}

finish() {
    cleanup
    printf '\n%s\n' "$summary_start_delimiter"
    printf '%s\n' "${summary[@]}"
    printf '%s\n' "$summary_end_delimiter"
}
trap finish EXIT

ssh_options=(
    -o BatchMode=yes
    -o ConnectTimeout=5
    -o ExitOnForwardFailure=yes
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o LogLevel=ERROR
)

assert_header() {
    local response=$1
    local name=$2
    local value=$3

    printf '%s\n' "$response" | grep -Fqx -- "$name: $value" ||
        fail "$name header was not set to $value"
}

assert_proxy_headers() {
    local port=$1
    local user_tag=$2
    local origin=${3:-@test-origin}
    local response

    response=$(curl --fail --silent --max-time 2 "http://localhost:$port/")
    assert_header "$response" Authorization "$expected_authorization"
    assert_header "$response" Local-Origin "$origin"
    assert_header "$response" Read-Access test-read
    assert_header "$response" Tag-Read-Access test-tag-read
    assert_header "$response" Tag-Write-Access test-tag-write
    assert_header "$response" User-Role test-role
    assert_header "$response" User-Tag "$user_tag"
    assert_header "$response" Write-Access test-write
}

[ -e "$state_dir/config-tested" ] ||
    fail "Missing configuration checks did not complete"
[ ! -e "$state_dir/config-error" ] ||
    fail "$(cat "$state_dir/config-error")"
pass "Missing required configuration produces clear startup failures"

info "Opening tunnels for test users"
ssh "${ssh_options[@]}" -i "$key_dir/alice" -N \
    -L 19001:localhost:38022 alice@target-server &
alice_pid=$!
ssh "${ssh_options[@]}" -i "$key_dir/alice_second" -N \
    -L 19004:localhost:38022 alice@target-server &
alice_second_pid=$!
ssh "${ssh_options[@]}" -i "$key_dir/bob" -N \
    -L 19002:localhost:38023 bob@target-server &
bob_pid=$!
ssh "${ssh_options[@]}" -i "$key_dir/charlie" -N \
    -L 19003:localhost:38024 custom-origin_charlie@target-server &
charlie_pid=$!
ssh "${ssh_options[@]}" -i "$key_dir/bob" -N \
    -L 19102:localhost:38023 bob@target-server-restart &
restart_bob_pid=$!
for port in 19001 19002 19003 19004 19102; do
    for _ in {1..10}; do
        curl --fail --silent --max-time 2 "http://localhost:$port/" >/dev/null && break
        sleep 1
    done
    curl --fail --silent --max-time 2 "http://localhost:$port/" >/dev/null ||
        fail "Tunnel on port $port did not proxy the backend"
done
pass "All users and multiple keys for one user can proxy requests"

assert_proxy_headers 19001 alice
assert_proxy_headers 19002 bob
assert_proxy_headers 19003 charlie "@custom-origin"
pass "Proxy requests include configured and key-comment override headers"

websocket_response=$(
    curl --fail --silent --max-time 2 \
        -H "Connection: Upgrade" -H "Upgrade: websocket" \
        http://localhost:19001/
)
assert_header "$websocket_response" Connection upgrade
assert_header "$websocket_response" Upgrade websocket
pass "WebSocket upgrade headers pass through the proxy"

assert_storage_access() {
    local host=${1:-target-server-restart}
    local download=/tmp/backup.zip
    local output

    rm -f "$download"
    sftp "${ssh_options[@]}" -i "$key_dir/bob" -b - "bob@$host" \
        <<< "get backup.zip $download" >/dev/null 2>&1 ||
        fail "Bob could not download from storage over SFTP"
    cmp -s "$download" /workspace/storage/backup.zip ||
        fail "The SFTP download did not match the storage file"
    output=$(sftp "${ssh_options[@]}" -i "$key_dir/bob" -b - \
        "bob@$host" <<< "put $download uploaded.zip" 2>&1) &&
        fail "Bob could upload to read-only storage over SFTP"
    [ ! -e /workspace/storage/uploaded.zip ] ||
        fail "An SFTP upload was written to storage"
    printf '%s\n' "$output" | grep -Fq "Permission denied" ||
        fail "The SFTP upload failed for an unexpected reason: $output"
    sftp "${ssh_options[@]}" -i "$key_dir/bob" -b - "bob@$host" \
        <<< "ls -1" 2>/dev/null | grep -Fqx "backup.zip" ||
        fail "Bob could not list storage over SFTP"
    sftp "${ssh_options[@]}" -i "$key_dir/bob" -b - "bob@$host" \
        <<< "rm backup.zip" >/dev/null 2>&1 &&
        fail "Bob could delete from read-only storage over SFTP"
    [ -e /workspace/storage/backup.zip ] ||
        fail "An SFTP delete removed a file from storage"
    sftp "${ssh_options[@]}" -i "$key_dir/bob" -b - "bob@$host" \
        <<< "mkdir created" >/dev/null 2>&1 &&
        fail "Bob could create a directory in read-only storage over SFTP"
    [ ! -e /workspace/storage/created ] ||
        fail "An SFTP mkdir was written to storage"
    sftp "${ssh_options[@]}" -i "$key_dir/alice" -b - \
        "alice@$host" <<< "ls" >/dev/null 2>&1 &&
        fail "Alice could connect over SFTP without storage access"
    return 0
}

assert_storage_access
pass "Users in STORAGE_ACCESS can only download storage files over SFTP"

assert_storage_access target-server
pass "Storage mounted directly into the chroot works without extra privileges"

info "Reordering authorized keys"
awk '{ keys[NR] = $0 } END { for (line = NR; line > 0; line--) print keys[line] }' \
    "$key_dir/authorized_keys" > "$key_dir/authorized_keys.new"
mv "$key_dir/authorized_keys.new" "$key_dir/authorized_keys"
sleep 3

for pid in "$alice_pid" "$alice_second_pid" "$bob_pid" "$charlie_pid" \
    "$restart_bob_pid"; do
    kill -0 "$pid" 2>/dev/null ||
        fail "Reordering authorized keys closed an existing connection"
done
for port in 19001 19002 19003 19004; do
    curl --fail --silent --max-time 2 "http://localhost:$port/" >/dev/null ||
        fail "Reordering authorized keys stopped an existing tunnel"
done
pass "Reordering authorized keys does not revoke any users"

pass "Semantic key comparison ignores key reordering"

info "Trying to forward alice to bob's upstream port"
ssh "${ssh_options[@]}" -i "$key_dir/alice" -N \
    -L 19005:localhost:38023 alice@target-server &
unauthorized_pid=$!
sleep 1
if curl --fail --silent --max-time 2 http://localhost:19005/ >/dev/null; then
    fail "Alice could forward to bob's unauthorized port"
fi
kill "$unauthorized_pid" 2>/dev/null || true
wait "$unauthorized_pid" 2>/dev/null || true
unauthorized_pid=
pass "SSH rejects forwarding to unauthorized ports"

info "Removing one of alice's authorized keys"
grep -Fvx -- "$(cat "$key_dir/alice_second.pub")" \
    "$key_dir/authorized_keys" > "$key_dir/authorized_keys.new"
mv "$key_dir/authorized_keys.new" "$key_dir/authorized_keys"

rm -f "$state_dir/healthy"
wait_for_file "$state_dir/healthy" ||
    fail "Drain-mode health check did not complete after a key was removed"
wait_for_exit "$alice_pid" 10 ||
    fail "Alice's first connection remained open after her second key was removed"
wait_for_exit "$alice_second_pid" 10 ||
    fail "Alice's second connection remained open after its key was removed"
alice_pid=
alice_second_pid=
rm -f "$state_dir/healthy"
wait_for_file "$state_dir/healthy" ||
    fail "Drain-mode health check did not complete after applying revocations"
pass "The health check closes every session for a user with a revoked key"

wait_for_exit "$restart_bob_pid" 10 ||
    fail "Restart mode did not exit the server after a key change"
restart_bob_pid=
for _ in {1..20}; do
    ssh "${ssh_options[@]}" -i "$key_dir/bob" -N \
        -L 19102:localhost:38023 bob@target-server-restart &
    restart_bob_pid=$!
    sleep 1
    if curl --fail --silent --max-time 2 http://localhost:19102/ >/dev/null; then
        break
    fi
    kill "$restart_bob_pid" 2>/dev/null || true
    wait "$restart_bob_pid" 2>/dev/null || true
    restart_bob_pid=
done
curl --fail --silent --max-time 2 http://localhost:19102/ >/dev/null ||
    fail "Docker Compose did not restart the exited server"
pass "Restart mode exits the server and Docker Compose restarts it"

assert_storage_access
[ -e /workspace/storage/backup.zip ] ||
    fail "Restart cleanup removed files from storage"
pass "Storage access is torn down and restored across restarts"

kill -0 "$bob_pid" 2>/dev/null ||
    fail "Removing alice's key also closed bob's connection"
kill -0 "$charlie_pid" 2>/dev/null ||
    fail "Removing alice's key also closed charlie's connection"
curl --fail --silent --max-time 2 http://localhost:19002/ >/dev/null ||
    fail "Bob's tunnel stopped proxying after alice's key was removed"
pass "Other users remain connected while shutdown is pending"

[ ! -e "$state_dir/unhealthy" ] ||
    fail "Drain mode became unhealthy after an authorized-key change"
pass "Drain mode remains healthy after applying per-user revocations"

info "Starting the Kubernetes preStop drain hook"
touch "$state_dir/start-shutdown"
wait_for_file "$state_dir/shutdown-started" ||
    fail "The shutdown hook did not start"

ssh "${ssh_options[@]}" -i "$key_dir/bob" -N \
    -L 19006:localhost:38023 bob@target-server &
drain_new_pid=$!
wait_for_exit "$drain_new_pid" 5 ||
    fail "The shutdown hook allowed a new SSH connection"
drain_new_pid=
pass "The shutdown hook immediately prevents new SSH connections"

kill -0 "$bob_pid" 2>/dev/null ||
    fail "The shutdown hook closed an established SSH connection"
kill -0 "$charlie_pid" 2>/dev/null ||
    fail "The shutdown hook closed Charlie's established SSH connection"
curl --fail --silent --max-time 2 http://localhost:19002/ >/dev/null ||
    fail "The established tunnel stopped while the shutdown hook waited"
[ ! -e "$state_dir/shutdown-complete" ] ||
    fail "The shutdown hook exited while an SSH connection remained"
pass "The shutdown hook waits while established SSH connections remain"

info "Removing charlie's key after shutdown started"
grep -Fvx -- "$(cat "$key_dir/charlie.pub")" \
    "$key_dir/authorized_keys" > "$key_dir/authorized_keys.new"
mv "$key_dir/authorized_keys.new" "$key_dir/authorized_keys"
wait_for_exit "$charlie_pid" 15 ||
    fail "Shutdown did not close Charlie's connection after her key was removed"
charlie_pid=
kill -0 "$bob_pid" 2>/dev/null ||
    fail "Charlie's key removal also closed bob's connection"
[ ! -e "$state_dir/shutdown-complete" ] ||
    fail "The shutdown hook exited while Bob's connection remained"
pass "The shutdown hook applies authorized-key updates while draining"

touch "$state_dir/signal-shutdown"
wait_for_file "$state_dir/shutdown-signaled" ||
    fail "The shutdown hook was not sent SIGTERM"
sleep 2
kill -0 "$bob_pid" 2>/dev/null ||
    fail "SIGTERM interrupted an established SSH connection"
[ ! -e "$state_dir/shutdown-complete" ] ||
    fail "SIGTERM caused the shutdown hook to exit before draining"
pass "The shutdown hook handles SIGTERM without interrupting the drain"

cleanup
alice_pid=
alice_second_pid=
bob_pid=
charlie_pid=

wait_for_file "$state_dir/shutdown-complete" ||
    fail "The shutdown hook did not exit after SSH connections drained"
pass "The shutdown hook exits successfully after all SSH connections close"
