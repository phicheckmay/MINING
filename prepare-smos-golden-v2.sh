#!/usr/bin/env bash
# SMOS 615 clone identity preparation, v2.0.
# Preserves /mnt/user/config.txt (including USER_EMAIL), SMOS app config,
# hostname management, driver, cache, API, network MAC and disk/boot IDs.
# --prepare installs an inactive shutdown hook and a conditional first-boot service.
# --seal-and-poweroff explicitly arms the hook and requests normal poweroff.
# Do NOT boot the sealed source before imaging it.
set -euo pipefail
umask 022
STATE=/var/lib/smos-golden-v2
BIN=/usr/local/sbin/smos-golden-v2
UNIT=/etc/systemd/system
FIRST=smos-golden-firstboot.service
SEAL=smos-golden-seal.service
CONFIG=/mnt/user/config.txt
DROP=/etc/systemd/network/10-netplan-eth0.network.d/99-clone-dhcp-mac.conf
die() { echo "ERROR: $*" >&2; exit 1; }
[[ ${EUID} == 0 ]] || die "Run with sudo."
[[ $# -eq 1 ]] || die "Use --prepare, --status, --seal-and-poweroff or --disarm."

show_status() {
    echo "=== GOLDEN V2 STATUS ==="
    hostname
    sha256sum /etc/machine-id
    echo "Config checksum (email/config values not displayed):"
    sha256sum "$CONFIG"
    echo "SSH host public-key fingerprints:"
    for p in /etc/ssh/ssh_host_*_key.pub; do
        [[ -f "$p" ]] || continue
        ssh-keygen -lf "$p"
    done
    for mark in armed pending sealed complete identity-warning; do
        if [[ -e "$STATE/$mark" ]]; then echo "$mark: YES"; else echo "$mark: no"; fi
    done
    if [[ -f "$STATE/config.sha256" ]]; then
        if sha256sum --status -c "$STATE/config.sha256"; then
            echo "Original SMOS config: unchanged"
        else
            echo "Original SMOS config: differs (SMOS may have updated it)"
        fi
    fi
    networkctl status eth0 --no-pager | grep -Ei 'HW Address|DHCP4 Client ID' || true
}

preflight() {
    for c in systemctl findmnt networkctl ssh-keygen sha256sum nvidia-smi sync; do
        command -v "$c" >/dev/null || die "Missing $c"
    done
    [[ -f "$CONFIG" ]] || die "Missing $CONFIG (SMOS config partition must be mounted)."
    mountpoint -q /mnt/user || die "/mnt/user is not a mountpoint."
    grep -Eq '^[[:space:]]*USER_EMAIL[[:space:]]*=' "$CONFIG" || die "USER_EMAIL setting not found."
    [[ -f /etc/machine-id && ! -L /etc/machine-id && -s /etc/machine-id ]] || die "Unexpected machine-id file."
    ! mountpoint -q /etc/machine-id || die "machine-id is a temporary mount, not a committed file."
    [[ "$(readlink -f /var/lib/dbus/machine-id)" == /etc/machine-id ]] || die "D-Bus machine-id is not the expected symlink."
    [[ "$(findmnt -n -o FSTYPE -T /etc/machine-id)" == ext4 ]] || die "Expected ext4 system partition."
    findmnt -n -o OPTIONS -T /etc/machine-id | grep -Eq '(^|,)rw(,|$)' || die "System partition is read-only."
    [[ "$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | sort -u)" == 615.71.09 ]] || die "Expected NVIDIA 615.71.09."
    [[ -f /opt/smos-custom-api/router.sh ]] || die "Custom API router missing."
    [[ -d /opt/smos-custom-miner-cache ]] || die "Persistent miner cache missing."
    [[ -f "$DROP" ]] && grep -Eq '^[[:space:]]*ClientIdentifier[[:space:]]*=[[:space:]]*mac[[:space:]]*$' "$DROP" || die "DHCP MAC fix missing; install it first."
    systemctl is-active --quiet systemd-networkd || die "Expected active systemd-networkd."
    systemctl is-active --quiet systemd-random-seed.service || die "Random-seed service is not active; cannot ensure shutdown order."
    [[ "$(systemctl show -p LoadState --value ssh.service)" == loaded ]] || die "Expected ssh.service."
    [[ -x /usr/sbin/sshd ]] || die "OpenSSH server missing."
    /usr/sbin/sshd -t || die "Current SSH configuration is not valid."
    local k
    while IFS= read -r k; do
        case "$k" in
            /etc/ssh/ssh_host_rsa_key|/etc/ssh/ssh_host_ecdsa_key|/etc/ssh/ssh_host_ed25519_key) ;;
            *) die "Nonstandard SSH host-key path, review manually: $k" ;;
        esac
    done < <(/usr/sbin/sshd -T | awk '$1=="hostkey" {print $2}')
    [[ ! -L "$STATE" ]] || die "State directory is a symlink."
}
case "$1" in
--status) show_status; exit ;;
--disarm)
    rm -f -- "$STATE/armed"
    systemctl stop "$SEAL"
    echo "Shutdown seal disarmed. Does not undo a completed seal."
    exit ;;
--prepare)
    preflight
    [[ ! -e "$STATE/pending" && ! -e "$STATE/armed" ]] || die "A seal is already pending/armed."
    install -d -m 0700 -o root -g root "$STATE"
    install -d -m 0755 -o root -g root "$BIN"
    install -d -m 0755 "$UNIT/ssh.service.d"
    # No destructive action occurs during --prepare.
    cat > "$BIN/firstboot" <<'FIRSTBOOT'
#!/usr/bin/env bash
set -euo pipefail
umask 077
S=/var/lib/smos-golden-v2
[[ -f "$S/pending" ]] || exit 0
# systemd established the new machine-id before regular services started.
[[ -s /etc/machine-id ]] || { echo "Missing machine-id; use local console for recovery." >&2; exit 1; }
if sha256sum --status -c "$S/pending"; then
    echo "Machine-id still matches source. Seal was incomplete or boot overrides identity." >&2
    echo "SSH keys are still regenerated; see smos-golden status before cloning further." >&2
    touch "$S/identity-warning"
else
    rm -f "$S/identity-warning"
fi
# Restrict removal to OpenSSH host key files, not authorized_keys or client keys.
rm -f -- /etc/ssh/ssh_host_rsa_key{,.pub} /etc/ssh/ssh_host_ecdsa_key{,.pub} /etc/ssh/ssh_host_ed25519_key{,.pub} /etc/ssh/ssh_host_dsa_key{,.pub}
ssh-keygen -A
install -d -m 0755 /run/sshd
/usr/sbin/sshd -t
[[ -s /etc/ssh/ssh_host_ed25519_key.pub ]] || { echo "No ED25519 host key generated." >&2; exit 1; }
date -u +%FT%TZ > "$S/complete"
rm -f -- "$S/pending" "$S/armed"
sync
echo "SMOS clone first-boot SSH identity ready."
FIRSTBOOT
    cat > "$BIN/seal-at-stop" <<'SEALSTOP'
#!/usr/bin/env bash
set -euo pipefail
umask 077
S=/var/lib/smos-golden-v2
[[ -f "$S/armed" ]] || exit 0
[[ -f /etc/machine-id && ! -L /etc/machine-id ]] || exit 1
# Pending is written first so even an interrupted seal can regenerate host keys.
cp -- "$S/armed" "$S/pending"
rm -f -- "$S/complete" "$S/sealed" "$S/identity-warning"
# This runs AFTER the random-seed service and SSH stop, BEFORE unmount.
# Keep the machine-id file present and empty to avoid systemd first-boot setup.
truncate -s 0 /etc/machine-id
rm -f -- /var/lib/systemd/random-seed
rm -f -- /etc/ssh/ssh_host_rsa_key{,.pub} /etc/ssh/ssh_host_ecdsa_key{,.pub} /etc/ssh/ssh_host_ed25519_key{,.pub} /etc/ssh/ssh_host_dsa_key{,.pub}
rm -f -- "$S/armed"
date -u +%FT%TZ > "$S/sealed"
sync
echo "Golden disk sealed: keep powered off until imaging."
SEALSTOP
    chmod 0755 "$BIN/firstboot" "$BIN/seal-at-stop"
    cat > "$UNIT/$FIRST" <<'FIRSTUNIT'
[Unit]
Description=Regenerate SSH host identity once on a sealed SMOS clone
ConditionPathExists=/var/lib/smos-golden-v2/pending
After=local-fs.target systemd-random-seed.service
Before=ssh.service ssh.socket rc-local.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/smos-golden-v2/firstboot
TimeoutStartSec=120

[Install]
WantedBy=multi-user.target
FIRSTUNIT
    cat > "$UNIT/ssh.service.d/90-smos-golden-firstboot.conf" <<'SSHDROP'
[Unit]
Requires=smos-golden-firstboot.service
After=smos-golden-firstboot.service
SSHDROP
    cat > "$UNIT/$SEAL" <<'SEALUNIT'
[Unit]
Description=Seal SMOS disk identities at normal shutdown (explicitly armed only)
DefaultDependencies=no
RequiresMountsFor=/etc/machine-id /etc/ssh /var/lib/smos-golden-v2 /usr/local/sbin/smos-golden-v2
After=local-fs.target
Before=systemd-random-seed.service ssh.service ssh.socket rc-local.service shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=/usr/local/sbin/smos-golden-v2/seal-at-stop
TimeoutStopSec=120
SEALUNIT
    bash -n "$BIN/firstboot"
    bash -n "$BIN/seal-at-stop"
    systemctl daemon-reload
    systemctl enable "$FIRST"
    # The seal unit is deliberately NOT enabled. Only explicit invocation arms it.
    sha256sum "$CONFIG" > "$STATE/config.sha256"
    echo "GOLDEN PREPARED. No IDs/keys removed; no restart or shutdown."
    echo "SMOS config (including USER_EMAIL) kept unchanged."
    echo "When ready: pause mining, then use --seal-and-poweroff."
    ;;
--seal-and-poweroff)
    preflight
    [[ -x "$BIN/firstboot" && -x "$BIN/seal-at-stop" ]] || die "Run --prepare first."
    systemctl is-enabled --quiet "$FIRST" || die "First-boot service is not enabled."
    [[ ! -e "$STATE/pending" && ! -e "$STATE/armed" ]] || die "A previous seal is pending or armed."
    sha256sum --status -c "$STATE/config.sha256" || die "SMOS config changed since preparation. Run --prepare again before sealing."
    # Start armed shutdown hook only on the chosen master.
    sha256sum /etc/machine-id > "$STATE/armed"
    if ! systemctl start "$SEAL"; then
        rm -f "$STATE/armed"
        die "Could not start seal service; no poweroff requested."
    fi
    sync
    echo "ARMED: normal poweroff requested. Do NOT boot source again before imaging."
    if ! systemctl poweroff; then
        rm -f "$STATE/armed"
        systemctl stop "$SEAL" || true
        die "Poweroff request failed; seal disarmed."
    fi
    ;;
*) die "Unknown option: $1" ;;
esac
