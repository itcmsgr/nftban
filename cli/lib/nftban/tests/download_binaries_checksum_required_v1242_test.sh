#!/usr/bin/env bash
# =============================================================================
# NFTBan - download-binaries.sh installs nothing that SHA256SUMS does not confirm
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="download_binaries_checksum_required_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="v1.242. Runs the real main flow of install/download-binaries.sh on the package route (DEB and RPM) and on the single-binary route. No SHA256SUMS, no line for exactly this file name, or a wrong hash = non-zero exit and nothing installed. A correct file is installed and the end text names what was checked. Every package name the script asks for is a name that release.yml publishes. The caller in install_prerequisites.sh stops when the script stops."
# meta:input="none"
# meta:output="PASS/FAIL lines; exit 1 on any FAIL"
# meta:depends="bash,sed,awk,sha256sum"
# meta:inventory.files=""
# meta:inventory.binaries="sha256sum"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="download_binaries_checksum_required_v1242_test"
# meta:ta.owner="core"
# meta:ta.module="packaging"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
# SAFE ON ANY HOST: PATH holds only links to read/copy tools and mocks of curl, uname, dpkg, rpm,
# apt-get, dnf and yum. The copy under test reads a fixture os-release and skips the root check;
# nothing else in it is changed. A package mock writes down what it was asked to install.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SRC="$REPO_ROOT/install/download-binaries.sh"
PASS=0; FAIL=0
ok(){ echo "  PASS $1"; PASS=$((PASS+1)); }
no(){ echo "  FAIL $1"; echo "       $2"; FAIL=$((FAIL+1)); }
has(){ case "$2" in *"$3"*) ok "$1";; *) no "$1" "missing: $3 | got: ${2: -300}";; esac; }
hasnt(){ case "$2" in *"$3"*) no "$1" "present: $3";; *) ok "$1";; esac; }

W="$(mktemp -d /tmp/nftban-dltest.XXXXXX)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/tools" "$W/deb" "$W/rpm" "$W/slsa" "$W/src/install" "$W/rel"
for t in bash env mktemp mkdir rm cp mv chmod cat awk sed grep basename dirname sha256sum; do
    p="$(type -P "$t")" || { echo "FATAL: $t missing"; exit 2; }
    ln -s "$p" "$W/tools/$t"
done
mock(){ printf '#!%s\n%s\n' "$BASH" "$2" > "$1"; chmod +x "$1"; }
mock "$W/tools/uname" 'echo "${FAKE_ARCH:-x86_64}"'
# curl: serves $REL/<file name>, else the exit code of a 404
mock "$W/tools/curl" 'o=""; u=""
while [ $# -gt 0 ]; do case "$1" in -o) o="$2"; shift;; http*) u="$1";; esac; shift; done
echo "${u##*/}" >> "$LOGS/asked"
case "$u" in https://github.com/itcmsgr/nftban/releases/download/v9.9.9/*) ;; *) exit 22;; esac
[ -f "$REL/${u##*/}" ] || exit 22
cat "$REL/${u##*/}" > "$o"'
INST='for a in "$@"; do case "$a" in */*) echo "${a##*/}" >> "$LOGS/installed";; esac; done; exit 0'
for m in dpkg apt-get; do mock "$W/deb/$m" "$INST"; done
for m in rpm dnf yum; do mock "$W/rpm/$m" "$INST"; done
mock "$W/slsa/slsa-verifier" 'echo "$2" >> "$LOGS/slsa"; exit "${SLSA_RC:-0}"'

SUT="$W/src/install/download-binaries.sh"
sed -e "s#/etc/os-release#$W/os-release#g" -e 's#\$EUID -ne 0#0 -ne 0#' "$SRC" > "$SUT"
if [[ "$(grep -c "$W/os-release" "$SUT")" -ge 2 ]] && grep -q '0 -ne 0' "$SUT"; then ok "copy under test uses the fixtures"
else no "copy under test uses the fixtures" "the script changed, update the sed lines"; fi

osr(){ printf 'ID=%s\nVERSION_ID="%s"\n' "$1" "$2" > "$W/os-release"; }
sums(){ ( cd "$W/rel" && sha256sum "$@" > SHA256SUMS ); }
release(){ rm -rf "$W/rel"; mkdir "$W/rel"; local f; for f in "$@"; do echo "content of $f" > "$W/rel/$f"; done; }
# run <deb|rpm|none> [VAR=value...]: OUT, RC, INSTALLED (package names and files in INSTALL_DIR)
run(){
    local kind="$1"; shift
    rm -rf "$W/logs" "$W/inst"; mkdir "$W/logs"
    OUT="$(env -i PATH="${XPATH:-}$W/$kind:$W/tools" HOME="$W" LOGS="$W/logs" REL="$W/rel" \
        INSTALL_DIR="$W/inst" DOWNLOAD_DIR="$W/dl" "$@" bash "$SUT" v9.9.9 2>&1)"; RC=$?
    INSTALLED="$(cat "$W/logs/installed" 2>/dev/null; ls "$W/inst" 2>/dev/null)"
}
refused(){
    if [[ $RC -ne 0 ]]; then ok "$1: exit code not 0"; else no "$1: exit code not 0" "rc=0"; fi
    if [[ -z "$INSTALLED" ]]; then ok "$1: nothing installed"; else no "$1: nothing installed" "$INSTALLED"; fi
    has "$1: says that nothing was installed" "$OUT" "Nothing was installed"
    hasnt "$1: no text about a completed verification" "$OUT" "verification complete"
}

BINS=(nftban-core-linux-amd64 nftband-linux-amd64)
for arm in deb rpm binary; do
    echo "[$arm route]"
    case "$arm" in
        deb)    osr debian 13; kind=deb;  files=(nftban-debian13-amd64.deb) ;;
        rpm)    osr rocky 9.5; kind=rpm;  files=(nftban-el9-x86_64.rpm) ;;
        binary) osr other 1;   kind=none; files=("${BINS[@]}") ;;
    esac
    last="${files[$((${#files[@]}-1))]}"
    rm -rf "$W/dl"
    release "${files[@]}"; sums "${files[@]}"; run "$kind"
    if [[ $RC -eq 0 && -n "$INSTALLED" ]]; then ok "$arm correct: installed"; else no "$arm correct: installed" "rc=$RC ${OUT: -300}"; fi
    has "$arm correct: names the file it checked" "$OUT" "Checked: SHA256 of ${files[*]} matches"
    has "$arm correct: says that this is not the origin" "$OUT" "not its origin"

    release "${files[@]}"; run "$kind"; refused "$arm no SHA256SUMS"

    mkdir -p "$W/dl"; ( cd "$W/rel" && sha256sum "${files[@]}" > "$W/dl/SHA256SUMS" ); run "$kind"
    refused "$arm only an older SHA256SUMS in the directory"

    release "${files[@]}" "$last.old" "x$last"; sums "${files[@]}" "$last.old" "x$last"
    sed -i -e "/  $last\$/d" "$W/rel/SHA256SUMS"
    cp "$W/rel/$last" "$W/rel/$last.old"; run "$kind"; refused "$arm only similar names in SHA256SUMS"

    # The similar name carries the right hash: only the exact name may count.
    ( cd "$W/rel" && sha256sum "$last" | sed "s/$last/$last.old/" >> SHA256SUMS && sed -i '/  x/d' SHA256SUMS )
    run "$kind"; refused "$arm right hash under another name"

    release "${files[@]}"; sums "${files[@]}"; echo changed >> "$W/rel/$last"; run "$kind"
    refused "$arm wrong hash"
    if [[ ! -e "$W/dl/$last" ]]; then ok "$arm wrong hash: the file is deleted"; else no "$arm wrong hash: the file is deleted" "$last"; fi

    run "$kind" SKIP_INSTALL=1
    if [[ $RC -ne 0 ]]; then ok "$arm wrong hash, download only: exit code not 0"; else no "$arm wrong hash, download only: exit code not 0" "rc=0"; fi
done

echo "[provenance]"
osr other 1; rm -rf "$W/dl"
release "${BINS[@]}" nftban-core-linux-amd64.intoto.jsonl; sums "${BINS[@]}"
XPATH="$W/slsa:" run none
if [[ $RC -eq 0 ]]; then ok "provenance for one binary, as published: installed"; else no "provenance for one binary, as published: installed" "rc=$RC ${OUT: -300}"; fi
has "the end text names only the binary with provenance" "$OUT" "Checked: SLSA provenance of nftban-core-linux-amd64."
XPATH="$W/slsa:" run none SLSA_RC=1; refused "provenance check fails"

echo "[names]"
while read -r id ver kind; do
    osr "$id" "$ver"; release none; run "$kind"
    name="$(head -1 "$W/logs/asked")"
    if grep -qF "\"$name\"" "$REPO_ROOT/.github/workflows/release.yml"; then ok "$id $ver: $name is published"
    else no "$id $ver: $name is published" "not in release.yml"; fi
done <<'EOF'
ubuntu 22.04 deb
ubuntu 24.04 deb
ubuntu 26.04 deb
debian 12 deb
debian 13 deb
rocky 9.5 rpm
almalinux 10.0 rpm
rhel 10.1 rpm
EOF

echo "[caller]"
# The real check_go_binaries of install_prerequisites.sh with the copy under test.
sed -n '/^check_go_binaries() {/,/^}/p' "$REPO_ROOT/install_prerequisites.sh" > "$W/caller.sh"
caller(){
    rm -rf "${W:?}/bin" "$W/logs"; mkdir "$W/logs"
    OUT="$(env -i PATH="$W/none:$W/tools" HOME="$W" LOGS="$W/logs" REL="$W/rel" bash -c '
        log(){ echo "$*"; }; ok(){ echo "OK $*"; }; warn(){ echo "$*"; }; error(){ echo "$*"; }
        SCRIPT_DIR="$1"; BIN_DIR="$2"; set -Eeuo pipefail
        sed "s/download_script\" 2>&1/download_script\" v9.9.9 2>\&1/" "$3" > "$3.run"; source "$3.run"
        check_go_binaries' _ "$W/src" "$W/bin" "$W/caller.sh" 2>&1)"; RC=$?
}
osr other 1; release "${BINS[@]}"; sums "${BINS[@]}"; caller
if [[ $RC -eq 0 && -f "$W/bin/nftban-core" ]]; then ok "caller correct: goes on"; else no "caller correct: goes on" "rc=$RC ${OUT: -300}"; fi
rm -f "$W/rel/SHA256SUMS"; caller
if [[ $RC -ne 0 ]]; then ok "caller, no SHA256SUMS: stops"; else no "caller, no SHA256SUMS: stops" "rc=0"; fi
left="$(ls "$W/bin" 2>/dev/null)"
if [[ -z "$left" ]]; then ok "caller, no SHA256SUMS: no binary is left"; else no "caller, no SHA256SUMS: no binary is left" "$left"; fi

echo "[arguments]"
rc=0; out="$(bash "$REPO_ROOT/install/download-binaries.sh" --help 2>&1)" || rc=$?
if [[ $rc -eq 0 && "$out" == *"Usage:"* ]]; then ok "--help shows the help"; else no "--help shows the help" "rc=$rc $out"; fi
rc=0; out="$(bash "$REPO_ROOT/install/download-binaries.sh" not-a-version 2>&1)" || rc=$?
if [[ $rc -eq 1 && "$out" == *"Invalid version tag format"* ]]; then ok "invalid version: refused with the reason"; else no "invalid version: refused with the reason" "rc=$rc $out"; fi

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
