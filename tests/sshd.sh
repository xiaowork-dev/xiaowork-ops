#!/usr/bin/env bash
# Integration test: a disposable, loopback-only sshd on a GitHub-hosted VM.
set -eo pipefail
[[ $EUID == 0 && ${RUNNER_ENVIRONMENT:-} == github-hosted && -n ${SUDO_USER:-} ]] || {
    echo 'Only run on a disposable GitHub-hosted runner via sudo.' >&2; exit 1
}
cd "$(dirname "$0")/.."
# shellcheck source=xops.sh
source ./xops.sh
T=$(mktemp -d)
cleanup() {
    if [[ -n ${server:-} ]]; then kill "$server" 2>/dev/null || :; fi
    rm -rf -- "$T"
}
trap cleanup EXIT
SSH_DIR="$T/drop-ins" SSH_MAIN="$T/sshd_config"
mkdir -p "$SSH_DIR" /run/sshd
chmod 755 "$T"
port=$((30000 + RANDOM % 15000))
ssh-keygen -q -N '' -t ed25519 -f "$T/host"
ssh-keygen -q -N '' -t ed25519 -f "$T/client"
printf '[127.0.0.1]:%s %s\n' "$port" "$(cat "$T/host.pub")" > "$T/known_hosts"
cat > "$SSH_MAIN" <<CONF
Include $SSH_DIR/*.conf
Port $port
ListenAddress 127.0.0.1
HostKey $T/host
PidFile $T/sshd.pid
AllowUsers $SUDO_USER
PermitRootLogin no
UsePAM yes
AuthorizedKeysFile $T/client.pub
StrictModes no
PubkeyAuthentication no
PasswordAuthentication yes
KbdInteractiveAuthentication no
CONF
sshd_config -t
"$SSH_DAEMON" -D -f "$SSH_MAIN" &
server=$!
sleep 1
kill -0 "$server"
# Never reload the VM's system sshd; signal only our test instance.
ssh_service() { echo xops-fixture.service; }
systemctl() {
    if [[ $1 == reload && $2 == xops-fixture.service ]]; then kill -HUP "$server"
    elif [[ $1 == stop && $2 == xops-rollback-*.timer ]]; then command systemctl "$@"
    else echo "Unexpected systemctl request: $*" >&2; return 1; fi
}
login() {
    ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \
        -o UserKnownHostsFile="$T/known_hosts" -o StrictHostKeyChecking=yes -i "$T/client" \
        -p "$port" "$SUDO_USER@127.0.0.1" true
}
ssh_policy enable <<< y
sleep 1
login
# Failed verification must leave password login unchanged.
if ssh_policy lock <<< $'y\n'; then exit 1; fi
[[ ! -e $SSH_DIR/00-xops-password.conf ]]
# Verify the fresh login and reconnect under the temporary policy each time.
lock_input() {
    printf 'y\n'; sleep 1; login; sleep 1; printf '\n'
    sleep 1; login && printf '%s\n' "$1"
}
if ssh_policy lock < <(lock_input N) > "$T/cancel" 2>&1; then exit 1; fi
cat "$T/cancel"
grep -q '已恢复修改前的 SSH 配置' "$T/cancel"
[[ ! -e $SSH_DIR/00-xops-password.conf ]]
settings=$(sshd_config -T)
grep -qx 'passwordauthentication yes' <<< "$settings"
printf 'PASS  real OpenSSH: N cancelled the temporary lock and restored the policy\n'
ssh_policy lock < <(lock_input y)
check_policy lock
sleep 1
login
ssh_policy restore <<< y
settings=$(sshd_config -T)
grep -qx 'passwordauthentication yes' <<< "$settings"
[[ ! -e $SSH_DIR/00-xops-password.conf ]]
[[ -z $(find "$SSH_DIR" -name '.xops.*' -print) ]]
printf 'PASS  real OpenSSH: enable, new key-only login, lock, login and restore\n'

# Replay the exact scheduled command immediately using the fixture's sshd.
# The normal lock above also exercises real systemd timer creation/cancellation.
(
    declare -a pending
    systemd-run() {
        [[ $3 == --on-active=180s ]] || return 1
        while [[ $1 == --* ]]; do shift; done
        pending=("$@")
    }
    export server
    export -f systemctl
    work=$(mktemp -d "$SSH_DIR/.xops.XXXXXXXX")
    target="$SSH_DIR/00-xops-password.conf"
    policy_text lock > "$work/policy"
    schedule_revert "$work" test "$target" xops-fixture.service
    ln -T "$work/policy" "$target"
    check_policy lock
    systemctl reload xops-fixture.service
    sleep 1
    "${pending[@]}"
    [[ ! -e $target && ! -d $work ]]
    settings=$(sshd_config -T)
    grep -qx 'passwordauthentication yes' <<< "$settings"
    printf 'PASS  independent rollback command restored the previous policy\n'
)
