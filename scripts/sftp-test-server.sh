#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# A throwaway sshd for the SFTP integration tests: only on 127.0.0.1, on a high port, run as
# the current user, with keys made on start (none is kept in the repository) and no password.
#
#   scripts/sftp-test-server.sh start   # prints the variables the tests read
#   scripts/sftp-test-server.sh rekey   # gives the server a new key (prints its fingerprint)
#   scripts/sftp-test-server.sh stop    # stops it and deletes everything it made
set -euo pipefail
DIR="${TMPDIR:-/tmp}/myexplorer-sftp-test"
PORT="${SFTP_TEST_PORT:-22722}"

case "${1:-}" in
start)
    [ -f "$DIR/sshd.pid" ] && kill -0 "$(cat "$DIR/sshd.pid")" 2>/dev/null && { echo "already running" >&2; exit 1; }
    rm -rf "${DIR:?}"; mkdir -p "$DIR/root"; chmod 700 "$DIR"
    ssh-keygen -q -t ed25519 -N "" -C host -f "$DIR/host_key"
    ssh-keygen -q -t ed25519 -N "" -C client -f "$DIR/client_key"
    ssh-keygen -q -t ed25519 -N "" -C other -f "$DIR/other_key"
    cp "$DIR/client_key.pub" "$DIR/authorized_keys"
    cat > "$DIR/sshd_config" <<CONF
ListenAddress 127.0.0.1
Port $PORT
HostKey $DIR/host_key
PidFile $DIR/sshd.pid
AuthorizedKeysFile $DIR/authorized_keys
AllowUsers $(id -un)
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
PermitRootLogin no
AllowTcpForwarding no
X11Forwarding no
# The tests refuse sign-ins on purpose: no penalty for them, and no dropped connections.
PerSourcePenalties no
MaxStartups 100
Subsystem sftp /usr/libexec/sftp-server
CONF
    # A second one with OpenSSH's defaults, which drop a source that gave up before signing in.
    grep -v -E "^(PerSourcePenalties|MaxStartups|Port|PidFile) " "$DIR/sshd_config" > "$DIR/strict_config"
    printf 'Port %s\nPidFile %s\n' "$((PORT + 1))" "$DIR/strict.pid" >> "$DIR/strict_config"
    /usr/sbin/sshd -f "$DIR/sshd_config" -E "$DIR/sshd.log"
    /usr/sbin/sshd -f "$DIR/strict_config" -E "$DIR/strict.log"
    for _ in $(seq 50); do [ -f "$DIR/sshd.pid" ] && [ -f "$DIR/strict.pid" ] && break; sleep 0.1; done
    [ -f "$DIR/sshd.pid" ] && [ -f "$DIR/strict.pid" ] || { cat "$DIR"/*.log >&2; exit 1; }
    echo "export SFTP_TEST_HOST=127.0.0.1 SFTP_TEST_PORT=$PORT SFTP_TEST_USER=$(id -un)"
    echo "export SFTP_TEST_KEY='$DIR/client_key' SFTP_TEST_OTHER_KEY='$DIR/other_key' SFTP_TEST_ROOT='$DIR/root'"
    echo "export SFTP_TEST_PID_FILE='$DIR/sshd.pid' SFTP_TEST_STRICT_PORT=$((PORT + 1))"
    echo "export SFTP_TEST_HOST_FINGERPRINT='$(ssh-keygen -l -E sha256 -f "$DIR/host_key.pub" | awk '{print $2}')'"
    ;;
rekey)
    # The server's key replaced, as after a reinstall: the listener re-reads it on SIGHUP.
    rm -f "$DIR/host_key" "$DIR/host_key.pub"
    ssh-keygen -q -t ed25519 -N "" -C host -f "$DIR/host_key"
    kill -HUP "$(cat "$DIR/sshd.pid")"
    sleep 1
    ssh-keygen -l -E sha256 -f "$DIR/host_key.pub" | awk '{print $2}'
    ;;
pause)
    # The server goes away (the listener and every connection), keys and files kept.
    pid="$(cat "$DIR/sshd.pid")"
    for c in $(pgrep -P "$pid"); do kill $(pgrep -P "$c") "$c" 2>/dev/null || true; done
    kill "$pid"
    for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    ;;
resume)
    rm -f "$DIR/sshd.pid"
    /usr/sbin/sshd -f "$DIR/sshd_config" -E "$DIR/sshd.log"
    for _ in $(seq 50); do [ -f "$DIR/sshd.pid" ] && break; sleep 0.1; done
    [ -f "$DIR/sshd.pid" ]
    ;;
stop)
    for pid in sshd strict; do [ -f "$DIR/$pid.pid" ] && kill "$(cat "$DIR/$pid.pid")" 2>/dev/null || true; done
    rm -rf "${DIR:?}"
    ;;
*) echo "usage: $0 start|rekey|pause|resume|stop" >&2; exit 2 ;;
esac
