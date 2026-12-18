#!/usr/bin/env bash
# Offline only: curl, sudo and the external programs below are all local fixtures.
set -eo pipefail
trap 'printf "FAIL  tests/bench.sh:%s\n" "$LINENO" >&2' ERR
cd "$(dirname "$0")/.."
# shellcheck source=xops.sh
source ./xops.sh
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
reject() {
    if "$@" > "$T/log" 2>&1; then echo "Unexpected success: $*" >&2; exit 1; fi
}
uname() {
    case $1 in
        -s) echo Linux ;;
        -m) echo "${machine:-x86_64}" ;;
        *) command uname "$@" ;;
    esac
}
df() { printf 'test 0 0 %s 0 /tmp\n' "${available:-4000000}"; }
sudo() { [[ $1 == -- && $2 == bash ]] || return 99; shift; "$@"; }
curl() {
    local url=${!#} dest header
    while [[ $# -gt 1 && $1 != --output ]]; do shift; done
    [[ $1 == --output ]] || return 98
    dest=$2
    printf '%s\n' "$url" > "$T/url"
    case $url in
        https://geekbench-cdn.b-cdn.net/*) printf 'invalid archive' > "$dest"; return ;;
        https://run.NodeQuality.com) header='#!/bin/bash' ;;
        https://tcpquality.ibsgss.uk/run) header='#!/usr/bin/env bash' ;;
        *) return 97 ;;
    esac
    printf '%s\n' "${dest%/*}" > "$T/workdir"
    case ${response:-ok} in
        empty) : > "$dest" ;;
        html) printf '<html>Unavailable</html>\n' > "$dest" ;;
        broken) printf '%s\necho RAN\nif\n' "$header" > "$dest" ;;
        partial) printf '%s\necho RAN\n' "$header" > "$dest"; return 22 ;;
        *)
            printf '%s\n' "$header" > "$dest"
            cat >> "$dest" <<'STUB'
read -r choice
echo "RAN:$choice"
exit "${fixture_status:-0}"
STUB
            ;;
    esac
}

main gb <<< 0 > "$T/menu"
for major in 5 6 7; do
    grep -q "GB$major .*Geekbench $major\." "$T/menu"
    reject main "gb$major" <<< n
done
reject gb_package 9 x86_64
reject gb_package 7 riscv64
available=500000 reject main gb7 <<< y
grep -q '1536 MiB' "$T/log"
reject main nq <<< n
reject main tq <<< ''
reject quality_test unknown <<< y
[[ ! -e $T/url ]]
printf 'PASS  benchmark menu, cancellation and disk space guard\n'

tar() { touch "$T/extracted"; }
for major in 5 6 7; do
    [[ $(gb_package "$major" amd64) == "$(gb_package "$major" x86_64)" ]]
    [[ $(gb_package "$major" arm64) == "$(gb_package "$major" aarch64)" ]]
    for machine in x86_64 aarch64; do
        platform=Linux
        if [[ $machine == aarch64 ]]; then platform=LinuxARMPreview; fi
        read -r version arch size space digest <<< "$(gb_package "$major" "$machine")"
        [[ $version == "$major".* && $arch == "$platform" && $digest =~ ^[0-9a-f]{64}$ && $size -lt $space ]]
        reject main "gb$major" <<< y
        [[ $(<"$T/url") == "https://geekbench-cdn.b-cdn.net/Geekbench-$version-$platform.tar.gz" ]]
        grep -q 'SHA-256 校验失败' "$T/log"
        [[ ! -e $T/extracted ]]
    done
done
printf 'PASS  all six Geekbench packages and digest rejection before extraction\n'

# Use a harmless executable to check menu routing and the selected binary name.
(
    sha256sum() { grep -Eq '^[0-9a-f]{64}  gb.tar.gz$'; }
    tar() {
        local folder
        folder=$(<"$T/url")
        folder=${folder##*/}
        folder=${folder%.tar.gz}
        mkdir "$folder"
        cat > "$folder/geekbench$expected" <<'STUB'
#!/bin/bash
echo "RAN:$0"
STUB
        chmod +x "$folder/geekbench$expected"
    }
    for expected in 5 6 7; do
        main bench <<< $'2\n'"$((expected - 4))"$'\ny\n\n0\n0' > "$T/log" 2>&1 || { cat "$T/log"; exit 1; }
        grep -q "RAN:./geekbench$expected" "$T/log"
    done
)
printf 'PASS  GB submenu launches the selected version\n'

for response in empty html broken partial; do
    reject main nq <<< y
    if grep -q 'RAN' "$T/log" || [[ -e $(<"$T/workdir") ]]; then cat "$T/log"; exit 1; fi
done
unset response
main bench <<< $'5\ny\nfast\n\n0' > "$T/log" 2>&1
grep -q 'RAN:fast' "$T/log"
[[ $(<"$T/url") == https://run.NodeQuality.com && ! -e $(<"$T/workdir") ]]
main bench <<< $'6\nY\nchoice\n\n0' > "$T/log" 2>&1
grep -q 'RAN:choice' "$T/log"
[[ $(<"$T/url") == https://tcpquality.ibsgss.uk/run && ! -e $(<"$T/workdir") ]]
status=0
fixture_status=17 main tq <<< $'y\nfail' > "$T/log" 2>&1 || status=$?
[[ $status == 17 && ! -e $(<"$T/workdir") ]]
printf 'PASS  NQ/TQ endpoints, interactive input, failed downloads, exit status and cleanup\n'
