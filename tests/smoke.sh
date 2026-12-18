#!/usr/bin/env bash
# No root, no external network and no real SSH configuration.
set -eo pipefail
trap 'printf "FAIL  tests/smoke.sh:%s\n" "$LINENO" >&2' ERR
cd "$(dirname "$0")/.."
# shellcheck source=xops.sh
source ./xops.sh
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export HOME="$T"
reject() {
    if "$@" >/dev/null 2>&1; then printf 'Unexpected success: %s\n' "$1" >&2; exit 1; fi
}
# Git Bash has no flock; the Linux job exercises the real lock.
if ! command -v flock >/dev/null; then flock() { :; }; fi

bash -n xops.sh
bash xops.sh --help | grep -q gb5
menu main <<< $'1\n0\n2\n0\n0' > "$T/menu"
grep -q 'Ed25519' "$T/menu"
grep -q 'Geekbench 5' "$T/menu"
reject main unknown

# Supply an empty passphrase only for the ephemeral test key.
ssh-keygen() { command ssh-keygen -N '' "$@"; }
generate_key > "$T/output"
unset -f ssh-keygen
reject generate_key
! grep -q 'BEGIN OPENSSH PRIVATE KEY' "$T/output" || exit 1
pub="$T/.ssh/xops_ed25519.pub"
auth="$T/.ssh/authorized_keys"
key=$(cat "$pub")
fp=$(key_info "$key")
[[ $fp == SHA256:* ]]
reject key_info 'ssh-ed25519 INVALID'
reject key_info "restrict $key"
reject key_info "$(cat "$T/.ssh/xops_ed25519")"
reject key_info "$key"$'\n'"$key"
reject add_key "$pub" <<< n
[[ ! -e $auth ]]
printf '# existing comment' > "$auth"
add_key "$pub" <<< y >/dev/null
add_key <<< "$key another-comment"$'\ny' >/dev/null
[[ $(wc -l < "$auth") -eq 2 ]]
show_keys | grep -Fq "$fp"
printf 'restrict %s\n' "$key" > "$auth"
add_key "$pub" <<< y >/dev/null
[[ $(wc -l < "$auth") -eq 1 ]]
if [[ $(uname -s) == Linux ]]; then
    [[ $(stat -c %a "$auth") == 600 && $(stat -c %a "$T/.ssh") == 700 ]]
    mv "$auth" "$T/original"
    ln -s "$T/original" "$auth"
    reject add_key "$pub" <<< y
fi
printf 'PASS  menu, key generation, validation and deduplication\n'

SSH_DIR="$T/drop-ins" SSH_MAIN="$T/sshd_config"
mkdir "$SSH_DIR"
printf 'Include %s/*.conf\n' "$SSH_DIR" > "$SSH_MAIN"
plain_config
printf 'Match User test\n  PasswordAuthentication yes\n' > "$SSH_DIR/test.conf"
reject plain_config
printf 'Include /other/*.conf\n' > "$SSH_DIR/test.conf"
reject plain_config
printf 'PasswordAuthentication yes\n' > "$SSH_DIR/test.conf"
# Test journal filtering without logging in or reading any real journal.
journalctl() {
    if [[ $* == *--show-cursor* ]]; then printf '%s\n' '-- cursor: sample'
    elif [[ $* == *--after-cursor=sample* ]]; then printf '%s\n' "$event"; else return 1; fi
}
event='Accepted password for alice from 127.0.0.1 port 22 ssh2'
reject verify_login alice <<< ''
event='Accepted publickey for bob from 127.0.0.1 port 22 ssh2: ED25519 SHA256:example'
reject verify_login alice <<< ''
verify_login bob <<< '' >/dev/null
printf 'PASS  SSH configuration and fresh login guards\n'

# Use fake service management only inside this test shell.
target="$SSH_DIR/00-xops-password.conf"
sshd_config() {
    # The mock runs inside the EXIT trap too: return the simulated sshd status,
    # not the status of the cancellation that triggered the trap.
    if [[ $1 == -t ]]; then return "${bad_config:-0}"; fi
    printf 'pubkeyauthentication yes\n'
    if [[ -f $target && ${ignored:-0} == 0 ]]; then
        printf 'passwordauthentication no\nkbdinteractiveauthentication no\n'
    else
        printf 'passwordauthentication yes\nkbdinteractiveauthentication yes\n'
    fi
}
systemd-run() { [[ ${no_timer:-0} == 0 ]]; }
systemctl() {
    if [[ $1 == reload && ${drift:-0} == 1 ]]; then ignored=1; fi
    [[ $1 != reload || ${bad_reload:-0} == 0 ]]
}
# Exercise real temporary-file transactions, including rollback paths.
for fault in bad_config ignored no_timer bad_reload drift; do
    printf -v "$fault" 1
    reject apply_policy lock fixture "$target" <<< y
    [[ ! -e $target ]] || { echo "Policy left behind after $fault" >&2; exit 1; }
    unset "$fault"
done
printf 'PASS  SSH configuration, timer, reload and pre-save failure handling\n'
# Only a single Y/y commits. N/n cancels immediately, even with a queued yes.
for reply in n N; do
    if apply_policy lock fixture "$target" <<< "$reply"$'\ny' > "$T/undo" 2>&1; then
        cat "$T/undo" >&2; exit 1
    fi
    grep -q '密码登录 .*已开启 (yes)' "$T/undo" || { cat "$T/undo" >&2; exit 1; }
    [[ ! -e $target ]]
done
reject apply_policy lock fixture "$target" </dev/null
reject apply_policy lock fixture "$target" <<< $'\nkeep\nyes'
[[ ! -e $target ]]
[[ $LOCK_CONFIRM_SECONDS == 120 ]]
# Advance the clock between reads without writing to a closed timeout pipe.
(
    read() { builtin read "$@" || return 1; SECONDS=$((SECONDS + 65)); }
    if confirm_lock <<< $'typo\ny' > "$T/deadline" 2>&1; then exit 1; fi
    grep -q '剩余 5[0-9] 秒' "$T/deadline" || { cat "$T/deadline" >&2; exit 1; }
)
# Also exercise a real timed read and the EXIT rollback with an idle terminal.
LOCK_CONFIRM_SECONDS=1 reject apply_policy lock fixture "$target" < <(sleep 2)
[[ ! -e $target ]]
printf 'PASS  cancel, disconnect and non-renewable timeout\n'
apply_policy lock fixture "$target" <<< Y > "$T/saved"
grep -q '密码登录 .*已关闭 (no)' "$T/saved" || { cat "$T/saved" >&2; exit 1; }
apply_policy restore fixture "$target" >/dev/null
apply_policy lock fixture "$target" <<< $'keep\n\n y \r' > "$T/retry" 2>&1 || { cat "$T/retry" >&2; exit 1; }
[[ $(grep -c '输入无效' "$T/retry") -eq 2 ]] || { cat "$T/retry" >&2; exit 1; }
grep -q '已保存：SSH 密码登录和键盘交互已关闭' "$T/retry"
printf 'PASS  Y/y confirmation, N/n rollback, retry, fixed deadline and final status\n'
cmp -s "$target" <(policy_text lock)
bad_reload=1 reject apply_policy restore fixture "$target"
cmp -s "$target" <(policy_text lock)
apply_policy restore fixture "$target" >/dev/null
[[ ! -e $target && -z $(find "$SSH_DIR" -name '.xops.*' -print) ]]
printf 'PASS  SSH transaction, timeout/cancel, validation and reload failures\n'

[[ $(gb_package x86_64) =~ ^Linux\ [0-9a-f]{64}$ ]]
[[ $(gb_package aarch64) =~ ^LinuxARMPreview\ [0-9a-f]{64}$ ]]
reject gb_package unsupported
if [[ $(uname -s) == Linux ]]; then
    # Network disabled: a fake download must never pass the digest gate.
    curl() { printf 'invalid' > gb.tar.gz; }
    tar() { touch "$T/extracted"; }
    reject geekbench <<< y
    [[ ! -e $T/extracted ]]
    reject disk_test "$T" <<< n
    bash xops.sh info > "$T/info"
    grep -q CPU "$T/info"
    bash xops.sh cpu > "$T/cpu"
    grep -q 'MiB/s' "$T/cpu"
    bash xops.sh disk "$T" <<< y > "$T/disk" 2>&1 || { cat "$T/disk"; exit 1; }
    [[ -z $(find "$T" -name '.xops.*' -print) ]]
    printf 'PASS  CPU output and temporary disk read/write cleanup\n'
fi
printf 'PASS  benchmark selection and safe defaults\n'
