#!/usr/bin/env bash
# XOps — XiaoWork 的单文件 Linux 运维工具

VERSION=0.2.0
LOCK_CONFIRM_SECONDS=120
SSH_DIR=/etc/ssh/sshd_config.d
SSH_MAIN=/etc/ssh/sshd_config
SSH_DAEMON=/usr/sbin/sshd
GB5_VERSION=5.5.1
GB6_VERSION=6.7.3
GB7_VERSION=7.1.2

# 交互界面也支持无颜色终端和重定向。
blue='' green='' yellow='' reset=''
if [[ -t 1 && ${TERM:-} != dumb && -z ${NO_COLOR+x} ]]; then
    blue=$'\033[1;36m' green=$'\033[1;32m' yellow=$'\033[1;33m' reset=$'\033[0m'
fi
heading() { printf '\n%s  %s%s\n\n' "$blue" "$1" "$reset"; }
ok()      { printf '%s✓%s %s\n' "$green" "$reset" "$*"; }
warn()    { printf '%s!%s %s\n' "$yellow" "$reset" "$*" >&2; }
fail()    { warn "$@"; return 1; }
need() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null || { fail "缺少命令：$cmd，请先安装对应工具。"; return 1; }
    done
}
confirm() {
    local reply
    printf '%s [y/N] ' "$1"
    IFS= read -r reply && [[ $reply == [Yy] || $reply == yes ]]
}

# ── 当前账户的密钥 ──────────────────────────────────────────────────────
key_dir() {
    if [[ -z ${HOME:-} || $HOME != /* || ! -d $HOME || ! -O $HOME ]]; then
        fail 'HOME 不属于当前用户，请以目标登录用户运行。'; return 1
    fi
    if [[ -L $HOME/.ssh || ( -e $HOME/.ssh && ( ! -d $HOME/.ssh || ! -O $HOME/.ssh ) ) ]]; then
        fail "$HOME/.ssh 不是当前账户的普通目录，已停止。"; return 1
    fi
    mkdir -p -- "$HOME/.ssh" && chmod 700 -- "$HOME/.ssh"
}

generate_key() (
    umask 077
    local file="$HOME/.ssh/xops_ed25519"
    need ssh-keygen || return 1
    key_dir || return 1
    if [[ -e $file || -L $file || -e $file.pub || -L $file.pub ]]; then
        fail "已存在 $file 或对应公钥，不覆盖。可用 cat \"$file.pub\" 查看公钥。"; return 1
    fi
    printf '在这台机器生成密钥。建议输入密钥口令（与服务器密码无关）。\n'
    ssh-keygen -q -t ed25519 -a 64 -C "xops-$(id -un)" -f "$file" || return 1
    ok "私钥：$file（仅自己保存，不要粘贴给任何人）"
    printf '可添加到服务器的公钥：\n'
    cat -- "$file.pub"
)

show_keys() {
    local auth="$HOME/.ssh/authorized_keys"
    need ssh-keygen || return 1
    printf '用户：%s  ·  %s\n' "$(id -un)" "$auth"
    if [[ ! -s $auth ]]; then printf '尚未添加公钥。\n'; return 0; fi
    ssh-keygen -l -E sha256 -f "$auth"
}

# 只接受一行普通公钥；不允许命令、选项或其他 authorized_keys 指令。
key_info() {
    local line=$1 type blob summary
    [[ $line != *$'\n'* && $line != *$'\r'* && ${#line} -le 8192 ]] || return 1
    read -r type blob _ <<< "$line"
    case $type in
        ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|ssh-rsa|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
        *) return 1 ;;
    esac
    [[ $blob =~ ^[A-Za-z0-9+/]+=*$ ]] || return 1
    summary=$(printf '%s %s\n' "$type" "$blob" | ssh-keygen -l -E sha256 -f - 2>/dev/null) || return 1
    if [[ $type == ssh-rsa && ${summary%% *} -lt 2048 ]]; then return 1; fi
    printf '%s\n' "$summary" | awk '{print $2}'
}

add_key() (
    umask 077
    local auth="$HOME/.ssh/authorized_keys" line fp existing
    need ssh-keygen flock || return 1
    if [[ -n ${1:-} ]]; then
        [[ -f $1 && -r $1 ]] || { fail '无法读取公钥文件。'; return 1; }
        line=$(cat -- "$1") || return 1
    else
        printf '粘贴一整行 SSH 公钥（.pub），不要粘贴私钥：\n> '
        IFS= read -r line || return 1
    fi
    line=${line%$'\r'}
    fp=$(key_info "$line") || { fail '公钥无效。请使用一行不带选项的 OpenSSH 公钥，RSA 至少 2048 位。'; return 1; }
    printf '授权用户：%s\n公钥指纹：%s\n' "$(id -un)" "$fp"
    confirm '核对无误，允许这把密钥登录当前账户？' || { warn '已取消。'; return 1; }
    key_dir || return 1
    if [[ -L $auth || ( -e $auth && ( ! -f $auth || ! -O $auth || $(stat -c %h -- "$auth") != 1 ) ) ]]; then
        fail 'authorized_keys 不是本人所有的独立普通文件，拒绝写入。'; return 1
    fi
    exec 9>>"$auth" || return 1
    flock -w 5 9 || { fail '公钥文件正忙，请稍后重试。'; return 1; }
    chmod 600 -- "$auth" || return 1
    if [[ -s $auth ]]; then
        existing=$(ssh-keygen -l -E sha256 -f "$auth" 2>/dev/null) || existing=''
        if awk -v fp="$fp" '$2==fp {found=1} END {exit !found}' <<< "$existing"; then
            ok '该公钥已授权，保留原有注释和限制。'; return 0
        fi
        if [[ -n $(tail -c 1 -- "$auth") ]]; then printf '\n' >&9 || return 1; fi
    fi
    printf '%s\n' "$line" >&9 || return 1
    ok '已追加公钥，未删除任何旧密钥。请从另一终端测试登录。'
)

# ── OpenSSH 全局策略 ────────────────────────────────────────────────────
sshd_config() { "$SSH_DAEMON" "$@" -f "$SSH_MAIN"; }
ssh_service() {
    local service
    for service in ssh.service sshd.service; do
        if systemctl is-active --quiet "$service"; then printf '%s\n' "$service"; return 0; fi
    done
    fail '找不到正在运行的 ssh/sshd 服务。此功能需要 systemd。'
}
ssh_status() {
    local settings
    settings=$(sshd_config -T) || return 1
    printf '全局配置（不含特定用户的 Match 覆盖）\n'
    awk '
        function state(value) {return value=="yes" ? "已开启 (yes)" : value=="no" ? "已关闭 (no)" : value}
        $1=="port"                       {print "  监听端口        " $2}
        $1=="pubkeyauthentication"       {print "  公钥登录        " state($2)}
        $1=="passwordauthentication"     {print "  密码登录        " state($2)}
        $1=="kbdinteractiveauthentication" || $1=="challengeresponseauthentication" {print "  键盘交互        " state($2)}
        $1=="permitrootlogin"            {print "  root 策略       " $2}
        $1=="authenticationmethods"      {print "  认证组合        " substr($0, index($0,$2))}
        $1=="authorizedkeysfile"         {print "  授权文件        " substr($0, index($0,$2))}
    ' <<< "$settings"
}

# 仅自动处理标准的单层 Include；复杂规则交由管理员逐条审核。
plain_config() {
    local file
    [[ -d $SSH_DIR && ! -L $SSH_DIR ]] || { fail "缺少标准配置目录 $SSH_DIR。"; return 1; }
    for file in "$SSH_MAIN" "$SSH_DIR"/*.conf; do
        [[ -e $file ]] || continue
        if ! awk -v main="$SSH_MAIN" -v path="$SSH_DIR/*.conf" '
            {sub(/#.*/, ""); gsub(/[=\t]/, " "); gsub(/"/, "")}
            tolower($1)=="match" {exit 1}
            tolower($1)=="include" && (FILENAME!=main || NF!=2 || $2!=path) {exit 1}
        ' "$file"; then
            fail "检测到 Match、嵌套或非标准 Include，未自动修改：$file"; return 1
        fi
    done
}

# 以本次操作之后的可信 sshd 日志为准，不能仅凭 authorized_keys 非空就禁用密码。
verify_login() {
    local account=$1 cursor fp
    need journalctl || return 1
    cursor=$(LC_ALL=C journalctl --no-pager -n 1 --show-cursor -o cat | sed -n 's/^-- cursor: //p' | tail -n 1)
    [[ -n $cursor ]] || { fail '无法定位系统日志，保留原有登录方式。'; return 1; }
    printf '\n保持本窗口打开。现在从另一终端以 %s 建立一次新的密钥连接。\n' "$account"
    printf '示例（替换端口、私钥路径和主机）：\n  ssh -S none -o PreferredAuthentications=publickey -o IdentitiesOnly=yes -i ~/.ssh/xops_ed25519 -p 22 %s@HOST\n' "$account"
    printf '成功进入新终端后，在这里按回车核验；输入其他内容取消：'
    local reply
    IFS= read -r reply && [[ -z $reply ]] || return 1
    fp=$(LC_ALL=C journalctl --no-pager --after-cursor="$cursor" -o cat _UID=0 _COMM=sshd _COMM=sshd-session _COMM=sshd-auth |
        awk -v user="$account" '$1=="Accepted" && $2=="publickey" && $3=="for" && $4==user && $5=="from" {key=$NF} END {print key}') || return 1
    [[ -n $fp ]] || { fail "没有核验到 $account 的新公钥登录。请检查 SSH 日志或重试，未更改配置。"; return 1; }
    ok "已核验 $account 的公钥登录：$fp"
}

policy_text() {
    printf '# Managed by XOps — %s\n' "$1"
    case $1 in
        enable) printf 'PubkeyAuthentication yes\n' ;;
        lock)   printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' ;;
    esac
}

check_policy() {
    local settings
    sshd_config -t || return 1
    settings=$(sshd_config -T) || return 1
    grep -qx 'pubkeyauthentication yes' <<< "$settings" || return 1
    if [[ $1 == lock ]]; then
        grep -qx 'passwordauthentication no' <<< "$settings" &&
        grep -Eq '^(kbdinteractiveauthentication|challengeresponseauthentication) no$' <<< "$settings"
    fi
}

# 所有重试共用同一截止时间；空输入不代表同意。
confirm_lock() {
    local deadline=$((SECONDS + LOCK_CONFIRM_SECONDS)) remaining reply
    printf '已临时关闭 SSH 密码登录和键盘交互。保留本窗口，再用密钥新建一次连接。\n'
    while :; do
        remaining=$((deadline - SECONDS))
        (( remaining > 0 )) || break
        printf '新连接成功后，输入 Y 保存，N 撤销（不分大小写，剩余 %d 秒）：' "$remaining"
        IFS= read -r -t "$remaining" reply || break
        (( SECONDS < deadline )) || break
        if [[ $reply =~ ^[[:space:]]*[Yy][[:space:]]*$ ]]; then return 0; fi
        if [[ $reply =~ ^[[:space:]]*[Nn][[:space:]]*$ ]]; then warn '已取消保存。'; return 1; fi
        warn '输入无效，请输入 Y 或 N 后回车。'
    done
    printf '\n'
    fail '确认超时或输入中断，未保存。'
}

# 定时器独立于终端。仅当临时文件和生效文件仍是同一 inode 时才能撤回。
# 定时器和保存操作竞争删除同一个临时硬链接，只有一方能成功。
schedule_revert() {
    local work=$1 unit=$2 target=$3 service=$4
    cat > "$work/expire" <<'EXPIRE' || return 1
#!/bin/bash
staged=${0%/*}/policy
[[ $staged -ef $1 ]] && rm -- "$staged" || exit 0
rm -- "$1" && /usr/sbin/sshd -t -f "$3" && systemctl reload "$2" || exit 1
rm -- "$0" && rmdir -- "${0%/*}"
EXPIRE
    systemd-run --quiet --unit="$unit" --on-active=180s --timer-property=AccuracySec=1s \
        /bin/bash "$work/expire" "$target" "$service" "$SSH_MAIN"
}

# 子 shell 将锁和信号处理限定在单次事务内。任何检查失败均在退出时恢复。
apply_policy() (
    local op=$1 service=$2 target=$3 work unit=''
    work=$(mktemp -d "$SSH_DIR/.xops.XXXXXXXX") || return 1
    # shellcheck disable=SC2317,SC2329  # 由 EXIT trap 调用。
    finish_change() {
        local changed=0
        trap - EXIT INT TERM HUP
        if [[ -f $work/prior ]]; then
            mv -nT -- "$work/prior" "$target" && [[ ! -e $work/prior ]] && changed=1
        elif [[ $work/policy -ef $target ]]; then
            rm -- "$target" && changed=1
        fi
        if (( changed )); then
            if sshd_config -t && systemctl reload "$service"; then
                warn '已恢复修改前的 SSH 配置。'
                if [[ $op == lock ]]; then ssh_status || warn '无法读取恢复后的配置，请检查 SSH 服务。'; fi
            else
                warn '恢复时重载失败！请勿断开现有会话，请在控制台检查 sshd -t。'
            fi
        fi
        if [[ -n $unit ]]; then systemctl stop "$unit.timer" >/dev/null 2>&1 || :; fi
        rm -f -- "$work/expire" "$work/policy"
        if [[ -d $work ]]; then rmdir -- "$work" || warn "请检查保留目录：$work"; fi
    }
    trap finish_change EXIT
    trap 'exit 1' INT TERM HUP
    if [[ $op == restore ]]; then
        mv -T -- "$target" "$work/prior" || return 1
    else
        policy_text "$op" > "$work/policy" || return 1
        if [[ $op == lock ]]; then
            unit="xops-rollback-${work##*.}"
            schedule_revert "$work" "$unit" "$target" "$service" || { fail '无法安排自动撤回，未禁用密码。'; return 1; }
        fi
        ln -T -- "$work/policy" "$target" || return 1
    fi
    if ! check_policy "$op"; then
        fail '配置校验未通过。请检查 Include 位置或更早的冲突配置。'; return 1
    fi
    systemctl reload "$service" || { fail 'SSH 重载失败。'; return 1; }
    if [[ $op == lock ]]; then
        confirm_lock || return 1
        [[ $work/policy -ef $target ]] || { fail '临时策略已过期。'; return 1; }
        check_policy lock || { fail '保存前复查未通过，未保存。'; return 1; }
    fi
    if [[ $op == restore ]]; then rm -- "$work/prior" || return 1
    else rm -- "$work/policy" || return 1; fi
    if [[ $op == lock ]]; then
        ok '已保存：SSH 密码登录和键盘交互已关闭，公钥登录已开启。'
    else
        ok 'SSH 策略已生效。'
    fi
    ssh_status
)

ssh_policy() (
    local op=$1 account=${SUDO_USER:-$(id -un)} service target settings
    need systemctl flock "$SSH_DAEMON" || return 1
    exec 8>/run/xops-ssh.lock || return 1
    flock -n 8 || { fail '另一个 XOps 正在操作 SSH 策略。'; return 1; }
    service=$(ssh_service) || return 1
    sshd_config -t || return 1
    settings=$(sshd_config -T) || return 1
    target="$SSH_DIR/00-xops-password.conf"
    if [[ $op == restore ]]; then
        if [[ ! -f $target || -L $target ]] || ! cmp -s -- "$target" <(policy_text lock); then
            fail '未发现可撤销的 XOps 禁用策略，或文件已被其他人修改。'; return 1
        fi
        confirm '只撤销 XOps 的禁用策略，回到系统原有密码设置？' || return 1
    else
        plain_config || return 1
        if [[ $op == enable ]]; then
            if grep -qx 'pubkeyauthentication yes' <<< "$settings"; then ok '公钥登录已开启，无需修改。'; return 0; fi
            target="$SSH_DIR/00-xops-pubkey.conf"
            confirm '为所有 SSH 用户开启公钥认证，保留其他登录策略？' || return 1
        elif [[ $op == lock ]]; then
            need systemd-run || return 1
            if ! grep -qx 'pubkeyauthentication yes' <<< "$settings"; then fail '请先开启公钥登录。'; return 1; fi
            if ! grep -Eq '^authenticationmethods (any|publickey)$' <<< "$settings"; then
                fail '发现组合认证，自动禁用密码可能破坏多因素认证。'; return 1
            fi
            if grep -qx 'passwordauthentication no' <<< "$settings" && grep -qx 'kbdinteractiveauthentication no' <<< "$settings"; then
                ok '密码和键盘交互均已关闭。'; return 0
            fi
            warn '这会关闭全机所有 SSH 用户的密码与键盘交互认证（含部分 OTP），不会改变 sudo 密码。'
            confirm '其他用户都已准备好密钥，并且你有服务商控制台等救援方式？' || return 1
            verify_login "$account" || return 1
        else
            return 1
        fi
        if [[ -e $target || -L $target ]]; then fail "文件已存在，不覆盖：$target"; return 1; fi
    fi
    apply_policy "$op" "$service" "$target"
)

admin() {
    if (( EUID != 0 )); then
        need sudo || return 1
        printf '需要管理员权限：仅使用 sudo 处理本次 SSH 配置操作。\n'
        sudo -- /bin/bash -- "${BASH_SOURCE[0]}" "$1"
    elif [[ $1 == status ]]; then
        ssh_status
    else
        ssh_policy "$1"
    fi
}

# ── 系统与性能 ──────────────────────────────────────────────────────────
system_info() {
    local os cpu virt
    os=$(awk -F= '/^PRETTY_NAME=/{sub(/^[^=]*=/, ""); gsub(/"/, ""); print; exit}' /etc/os-release 2>/dev/null)
    cpu=$(awk -F ': *' '/^(model name|Hardware|Processor)[[:space:]]*:/{print $2; exit}' /proc/cpuinfo 2>/dev/null)
    virt=$(systemd-detect-virt 2>/dev/null) || :
    printf '  主机    %s\n  系统    %s\n  内核    %s · %s\n' "$(uname -n)" "${os:-Linux}" "$(uname -r)" "$(uname -m)"
    printf '  环境    %s\n  CPU     %s · %s 逻辑核\n' "${virt:-未知}" "${cpu:-$(uname -m)}" "$(nproc)"
    awk '/MemTotal:/{total=$2} /MemAvailable:/{avail=$2} /SwapTotal:/{swap=$2}
        END{printf "  内存    %.2f GiB 可用 / %.2f GiB 总计 · Swap %.2f GiB\n", avail/1048576,total/1048576,swap/1048576}' /proc/meminfo
    awk '{printf "  负载    %s / %s / %s（1、5、15 分钟）\n",$1,$2,$3}' /proc/loadavg
    awk '{printf "  运行    %d 天 %d 小时 %d 分钟\n", $1/86400,$1%86400/3600,$1%3600/60}' /proc/uptime
    printf '\n  文件系统\n'
    df -hPT -x tmpfs -x devtmpfs -x squashfs -x efivarfs
}

cpu_test() {
    local result
    need openssl || return 1
    printf '单线程 SHA-256 · 16 KiB 数据块 · 测试约 3 秒…\n'
    result=$(LC_ALL=C openssl speed -elapsed -mr -seconds 3 -bytes 16384 -evp sha256 2>&1) || {
        fail "OpenSSL 测试失败：$result"; return 1
    }
    if ! LC_ALL=C awk -F: '$1=="+F" && $4+0>0 {
            printf "  吞吐量   %.2f MiB/s（仅反映哈希性能）\n", $4/1048576; found=1
        } END {exit !found}' <<< "$result"; then
        fail "无法解析 OpenSSL 输出：$result"; return 1
    fi
}

disk_test() (
    local dir=${1:-.} free_space file
    need dd df mktemp || return 1
    [[ -d $dir && -w $dir ]] || { fail "目录不存在或不可写：$dir"; return 1; }
    free_space=$(df -Pk -- "$dir" | awk 'END{print $4}') || return 1
    if [[ ! $free_space =~ ^[0-9]+$ || $free_space -lt 524288 ]]; then
        fail '至少需要 512 MiB 可用空间。'; return 1
    fi
    printf '测试目录：%s\n' "$(cd -- "$dir" && pwd -P)"
    confirm '临时写入并读取 256 MiB 数据，可能影响线上 I/O，继续？' || return 1
    file=$(mktemp -- "$dir/.xops.XXXXXXXX") || return 1
    trap 'rm -f -- "$file"' EXIT
    trap 'exit 1' INT TERM HUP
    printf '顺序写入（Direct I/O + fdatasync）\n'
    LC_ALL=C dd if=/dev/zero of="$file" bs=4M count=64 oflag=direct conv=fdatasync || {
        fail '写入失败，文件系统可能不支持 Direct I/O。'; return 1
    }
    printf '顺序读取（Direct I/O）\n'
    LC_ALL=C dd if="$file" of=/dev/null bs=4M count=64 iflag=direct || { fail '直接读取失败。'; return 1; }
)

# SHA-256 固定到已核对的官方发行包，下载或校验失败时绝不解压执行。
gb_package() {
    local version arch size space digest
    case $1 in
        5) version=$GB5_VERSION; space=384 ;;
        6) version=$GB6_VERSION; space=768 ;;
        7) version=$GB7_VERSION; space=1536 ;;
        *) fail "不支持 Geekbench $1。"; return 1 ;;
    esac
    case $2 in
        x86_64|amd64)  arch=Linux ;;
        aarch64|arm64) arch=LinuxARMPreview ;;
        *) fail "不支持 $2，Geekbench $1 目前支持 x86_64 和 ARM64。"; return 1 ;;
    esac
    # size 为下载量，space 包含压缩包与解压空间，单位均为 MiB。
    case "$1:$arch" in
        5:Linux)           size=89;  digest=32037e55c3dc8f360fe16b7fbb188d31387ea75980e48d8cf028330e3239c404 ;;
        5:LinuxARMPreview) size=106; digest=9eb3ca9ec32abf0ebe1c64002b19108bfea53c411c6b556b0c2689514b8cbd6f ;;
        6:Linux)           size=218; digest=9b50bfa3e99007f3ebb1fa3e58732204b88834f24af528ab69c363052b5f4b52 ;;
        6:LinuxARMPreview) size=183; digest=b4fc07767290e4a57392ae31211a6bfb888e8f78a90bc289d1dfca366c7e140b ;;
        7:Linux)           size=462; digest=95bf6b6daaa69114fec0f512220e2465600151bd75af799a6548dcf427247c5f ;;
        7:LinuxARMPreview) size=400; digest=fb3a63ed06e22361d130de68b7783c29657d0753f826e402c3f3253a5690ad22 ;;
        *) return 1 ;;
    esac
    printf '%s %s %s %s %s\n' "$version" "$arch" "$size" "$space" "$digest"
}

geekbench() (
    local major=$1 spec version arch size space digest name dir url free_space
    spec=$(gb_package "$major" "$(uname -m)") || return 1
    read -r version arch size space digest <<< "$spec"
    name="Geekbench-$version-$arch"
    url="https://geekbench-cdn.b-cdn.net/$name.tar.gz"
    need curl tar sha256sum mktemp df || return 1
    if (( EUID == 0 )); then need runuser || return 1; id nobody >/dev/null || return 1; fi
    printf 'Geekbench %s · %s · 下载约 %s MiB，CPU 将高负载运行数分钟。\n' "$version" "$arch" "$size"
    free_space=$(df -Pk /tmp | awk 'END{print $4}') || return 1
    if [[ ! $free_space =~ ^[0-9]+$ ]] || (( free_space < space * 1024 )); then
        fail "请为 /tmp 预留至少 $space MiB 空间，未下载跑分程序。"; return 1
    fi
    if [[ $major == 7 ]]; then warn 'GB7 的 Linux 版要求至少 4 GB 内存。'; fi
    warn '试用版会将机器信息和跑分上传到 Geekbench Browser，结果可能公开。请遵守软件许可。'
    confirm '同意上传并开始跑分？' || return 1
    dir=$(mktemp -d /tmp/.xops.XXXXXXXX) || return 1
    trap 'rm -rf -- "$dir"' EXIT
    trap 'exit 1' INT TERM HUP
    cd -- "$dir" || return 1
    curl -q -fSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 15 --max-time 600 \
         --output gb.tar.gz "$url" || { fail '官方安装包下载失败。'; return 1; }
    printf '%s  gb.tar.gz\n' "$digest" | sha256sum -c - || { fail 'SHA-256 校验失败，已停止。'; return 1; }
    tar --no-same-owner -xzf gb.tar.gz || return 1
    mkdir home || return 1
    ok '校验通过。完成后打开输出中的 Geekbench Browser 链接查看单核与多核成绩。'
    if (( EUID == 0 )); then
        chmod 711 "$dir" && chmod 755 "$name" && chmod a+rX "$name"/* && chown nobody home || return 1
        cd -- "$name" || return 1
        runuser -u nobody -- env -i PATH=/usr/bin:/bin HOME="$dir/home" TMPDIR="$dir/home" "./geekbench$major"
    else
        cd -- "$name" || return 1
        HOME="$dir/home" TMPDIR="$dir/home" "./geekbench$major"
    fi || { fail '跑分失败，请检查 /tmp 是否允许执行、系统依赖和网络。'; return 1; }
)

# 入口会继续下载组件。仅允许这两个固定来源，保留原脚本的交互输入。
quality_test() (
    local name url dir first status
    local -a runner=(bash)
    case $1 in
        nq) name='NQ · NodeQuality 节点综合测试'; url='https://run.NodeQuality.com' ;;
        tq) name='TQ · TcpQuality 网络质量测试'; url='https://tcpquality.ibsgss.uk/run' ;;
        *) fail '未知的第三方测试。'; return 1 ;;
    esac
    need curl bash mktemp || return 1
    if (( EUID != 0 )); then
        need sudo || return 1
        runner=(sudo -- bash)
    fi
    printf '%s\n来源：%s\n' "$name" "$url"
    warn '将以 root 权限运行第三方脚本（普通用户使用 sudo），还会下载组件，可能消耗大量流量。'
    if [[ $1 == nq ]]; then
        warn 'NQ 会上传测试报告，可能包含 IP 地址和硬件信息。'
    else
        warn 'TQ 会连接外部测速节点，部分测试可能上传或分享结果。'
    fi
    confirm '信任该来源并开始测试？' || { warn '已取消，未下载。'; return 1; }
    dir=$(mktemp -d /tmp/.xops.XXXXXXXX) || return 1
    # 第三方工具可能在此挂载文件系统。只删入口文件，绝不递归删除残留目录。
    trap 'rm -f -- "$dir/run.sh"; rmdir -- "$dir" 2>/dev/null || warn "测试目录仍有内容，请检查：$dir"' EXIT
    trap 'exit 1' INT TERM HUP
    curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 15 --max-time 90 \
        --max-filesize 1048576 --output "$dir/run.sh" "$url" || { fail '测试脚本下载失败，未执行。'; return 1; }
    if ! IFS= read -r first < "$dir/run.sh" || [[ $first != '#!/bin/bash' && $first != '#!/usr/bin/env bash' ]] ||
       ! bash -n -- "$dir/run.sh" 2>/dev/null; then
        fail '返回的内容不是有效的 Bash 入口脚本，未执行。'; return 1
    fi
    (cd -- "$dir" && "${runner[@]}" -- ./run.sh) || {
        status=$?; warn "$name 未正常完成（退出码 $status）。"; return "$status"
    }
)

# ── 菜单与命令行入口 ────────────────────────────────────────────────────
usage() {
    cat <<HELP
XOps $VERSION · XiaoWork Linux 运维工具
用法：bash xops.sh [命令]
  ssh                 SSH 登录管理菜单
  keygen              生成当前用户的 Ed25519 密钥对（不自动授权）
  add-key [公钥文件]  粘贴或读取公钥，授权当前用户
  keys                查看已授权的公钥指纹
  status              读取 SSH 全局配置
  enable              开启公钥认证
  lock                验证新公钥连接，禁用密码与键盘交互
  restore             撤销 XOps 的密码禁用策略
  bench               性能测试菜单
  info                系统概况与磁盘占用
  gb                  GB 系列版本选择菜单
  gb5 / gb6 / gb7     Geekbench 5 / 6 / 7 CPU 跑分
  cpu                 OpenSSL 单线程快速测试
  disk [目录]         256 MiB 顺序读写（默认当前目录）
  nq                  NodeQuality 节点综合测试（第三方）
  tq                  TcpQuality 网络质量测试（第三方）
  -h, --help          显示帮助
  -v, --version       显示版本
HELP
}

menu() {
    local page=$1 opt action dir
    while :; do
        action=''
        case $page in
            main)
                heading "XOps  v$VERSION   /   $(uname -n) · $(uname -m)"
                printf '  1  SSH 登录管理       公钥 · 授权 · 禁用密码\n  2  机器性能测试       系统 · GB 系列 · CPU · 磁盘 · NQ · TQ\n\n  0  退出\n' ;;
            ssh)
                heading "01  /  SSH 登录管理   ·   本机用户 $(id -un)"
                printf '  1  查看 SSH 全局策略\n  2  查看本账户的公钥指纹\n  3  粘贴并添加公钥\n  4  生成 Ed25519 密钥对，可选授权\n\n  5  开启公钥登录\n  6  验证密钥并禁用密码登录\n  7  撤销密码禁用策略\n\n  0  返回\n' ;;
            bench)
                heading '02  /  机器性能测试'
                printf '  1  系统概况与磁盘占用\n  2  GB 系列          Geekbench 5 / 6 / 7\n  3  CPU 快测         SHA-256\n  4  磁盘读写         256 MiB\n\n'
                printf '  5  NQ 综合测试      NodeQuality · 硬件 / IP / 网络\n  6  TQ 网络测试      TcpQuality · TCP 质量\n\n  0  返回\n' ;;
            gb)
                heading '02  /  GB 系列   ·   CPU 单核 / 多核'
                printf '  1  GB5    Geekbench %s\n  2  GB6    Geekbench %s\n  3  GB7    Geekbench %s\n\n  0  返回\n' \
                    "$GB5_VERSION" "$GB6_VERSION" "$GB7_VERSION" ;;
        esac
        printf '\n  请选择 › '
        IFS= read -r opt || return 0
        case "$page:$opt" in
            *:0|*:q|*:Q) return 0 ;;
            main:1) menu ssh; continue ;;
            main:2) menu bench; continue ;;
            ssh:1) action=status ;;
            ssh:2) action=keys ;;
            ssh:3) action=add-key ;;
            ssh:4)
                warn '建议在自己的电脑上生成，只将公钥传给服务器。若在服务器生成，必须另行安全取回私钥。'
                if confirm '仍要在本机生成？' && generate_key && confirm '同时把新公钥添加到本账户？'; then
                    add_key "$HOME/.ssh/xops_ed25519.pub"
                fi ;;
            ssh:5) action=enable ;;
            ssh:6) action=lock ;;
            ssh:7) action=restore ;;
            bench:1) action=info ;;
            bench:2) menu gb; continue ;;
            bench:3) action=cpu ;;
            bench:4)
                printf '测试目录 [当前目录]：'
                IFS= read -r dir || return 0
                disk_test "${dir:-.}" ;;
            bench:5) action=nq ;;
            bench:6) action=tq ;;
            gb:1|gb:5) action=gb5 ;;
            gb:2|gb:6) action=gb6 ;;
            gb:3|gb:7) action=gb7 ;;
            *) warn '请输入菜单中的数字。'; continue ;;
        esac
        if [[ -n $action ]]; then main "$action"; fi
        printf '\n  按回车继续…'
        IFS= read -r opt || return 0
    done
}

main() {
    case ${1:-} in
        -h|--help|help) usage; return ;;
        -v|--version) printf 'XOps %s\n' "$VERSION"; return ;;
        keygen) generate_key; return ;;
    esac
    [[ $(uname -s) == Linux ]] || { fail '除 keygen 外，请在 Linux 服务器上运行。'; return 1; }
    case ${1:-} in
        '') menu main ;;
        ssh|bench|gb) menu "$1" ;;
        keys) show_keys ;;
        add-key) add_key "${2:-}" ;;
        status|enable|lock|restore) admin "$1" ;;
        info) system_info ;;
        cpu) cpu_test ;;
        disk) disk_test "${2:-.}" ;;
        gb5|gb6|gb7) geekbench "${1#gb}" ;;
        nq|tq) quality_test "$1" ;;
        *) fail "未知命令：$1。请用 --help 查看用法。"; return 2 ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -o pipefail
    main "$@"
fi
