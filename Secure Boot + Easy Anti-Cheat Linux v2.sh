#!/usr/bin/env bash

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

detect_system_lang() {
    local sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    sys_lang="${sys_lang//\"/}"
    sys_lang="${sys_lang//\'/}"
    if [[ "$sys_lang" == pl* ]]; then
        echo "pl"
    else
        echo "en"
    fi
}
SCRIPT_LANG="$(detect_system_lang)"

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; RST=$'\e[0m'
_pick_msg() { [[ "$SCRIPT_LANG" == "pl" ]] && echo "$1" || echo "$2"; }
info() { local m; m="$(_pick_msg "$1" "$2")"; echo "${GRN}[+]${RST} $m"; }
warn() { local m; m="$(_pick_msg "$1" "$2")"; echo "${YLW}[!]${RST} $m"; }
die()  { local m; m="$(_pick_msg "$1" "$2")"; echo "${RED}[x]${RST} $m" >&2; exit 1; }

SUDO_KEEPALIVE_PID=""
DO_REBOOT=0
REBOOT_TO_FIRMWARE=0

cleanup_on_exit() {
    local exit_code=$?
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [[ "$exit_code" -eq 0 && "${DO_REBOOT:-0}" == "1" ]]; then
        if [[ "${REBOOT_TO_FIRMWARE:-0}" == "1" ]]; then
            sudo systemctl reboot --firmware-setup || sudo systemctl reboot
        else
            sudo systemctl reboot
        fi
    else
        sudo -k 2>/dev/null || true
    fi
}
trap cleanup_on_exit EXIT

MODE=""
WITH_EAC=""
REMOVE_EAC=0
ENROLL_MOK="auto"
SKIP_REFRESH=0
NO_FIRMWARE_SETUP=0
MOK_IMPORTED=0
MOK_REMOVAL_QUEUED=0

SYSCONFIG_BL="/etc/sysconfig/bootloader"
KERNEL_CMDLINE="/etc/kernel/cmdline"
KERNEL_CMDLINE_BAK="/etc/kernel/cmdline.eac.bak"

EAC_ARGS=(
    "lockdown=integrity"
    "iommu.passthrough=0"
    "module.sig_enforce=1"
    "sysctl.kernel.kexec_load_disabled=1"
)

usage() {
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        cat <<EOF
Użycie: $0 [opcje]
  --mode=grub2-bls|grub2-efi|systemd-boot   wymuś menedżer rozruchu (domyślnie autodetekcja)
  --eac                                     konfiguruj Secure Boot + Easy Anti-Cheat Linux v2 (bez pytania)
  --no-eac                                  konfiguruj tylko Secure Boot (bez pytania)
  --remove-eac                              usuń parametry jądra EAC z konfiguracji rozruchu
  --enroll-mok                              wymuś podpisanie DKMS i import klucza MOK (tylko bez EAC)
  --no-mok                                  pomiń podpisywanie DKMS i import klucza MOK
  --skip-refresh                            pomiń zypper refresh
  --no-firmware-setup                       zamiast restartu do UEFI wykonaj zwykły restart
  -h, --help                                pomoc
EOF
    else
        cat <<EOF
Usage: $0 [options]
  --mode=grub2-bls|grub2-efi|systemd-boot   force boot manager (autodetected by default)
  --eac                                     configure Secure Boot + Easy Anti-Cheat Linux v2 (skip prompt)
  --no-eac                                  configure Secure Boot only (skip prompt)
  --remove-eac                              remove EAC kernel parameters from boot configuration
  --enroll-mok                              force DKMS signing and MOK key import (Secure Boot only)
  --no-mok                                  skip DKMS signing and MOK key import
  --skip-refresh                            skip zypper refresh
  --no-firmware-setup                       perform a regular reboot instead of rebooting into UEFI
  -h, --help                                help
EOF
    fi
}

for arg in "$@"; do
    case "$arg" in
        --mode=*) MODE="${arg#--mode=}" ;;
        --eac) WITH_EAC=1 ;;
        --no-eac) WITH_EAC=0 ;;
        --remove-eac) REMOVE_EAC=1 ;;
        --enroll-mok) ENROLL_MOK="yes" ;;
        --no-mok) ENROLL_MOK="no" ;;
        --skip-refresh) SKIP_REFRESH=1 ;;
        --no-firmware-setup) NO_FIRMWARE_SETUP=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "Nieznana opcja: $arg" "Unknown option: $arg" ;;
    esac
done

case "$MODE" in
    ""|grub2-bls|grub2-efi|systemd-boot) ;;
    *) die "Nieprawidłowy tryb: $MODE" "Invalid mode: $MODE" ;;
esac

[[ $EUID -ne 0 ]] || die "Nie uruchamiaj skryptu jako root. Uruchom jako zwykły użytkownik z sudo." \
                         "Do not run this script as root. Run it as a regular user with sudo."
command -v sudo >/dev/null 2>&1 || die "Brak polecenia sudo." "sudo command not found."
[[ -d /sys/firmware/efi ]] || die "System nie jest uruchomiony w trybie UEFI." "The system is not booted in UEFI mode."
command -v zypper >/dev/null 2>&1 || die "To nie jest openSUSE (brak polecenia zypper)." "This is not openSUSE (zypper not found)."

if [[ "$(uname -m)" != "x86_64" ]]; then
    die "Ten skrypt obsługuje wyłącznie architekturę x86_64." \
        "This script supports x86_64 architecture only."
fi

if [[ -r /etc/os-release ]] && ! grep -qiE 'opensuse|suse' /etc/os-release; then
    warn "Nie wykryto openSUSE w /etc/os-release - kontynuuję na własną odpowiedzialność." \
         "openSUSE was not detected in /etc/os-release - continuing at your own risk."
fi

if grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
    EAC_ARGS+=("intel_iommu=on")
fi

detect_board_vendor() {
    local v=""
    if [[ -r /sys/devices/virtual/dmi/id/board_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/board_vendor 2>/dev/null || true)"
    fi
    if [[ -z "$v" && -r /sys/devices/virtual/dmi/id/sys_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/sys_vendor 2>/dev/null || true)"
    fi
    echo "$v"
}

is_steam_deck() {
    local p=""
    if [[ -r /sys/devices/virtual/dmi/id/product_name ]]; then
        p="$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || true)"
    fi
    grep -qiE '^(Jupiter|Galileo|Steam Deck)$' <<< "$p"
}

if is_steam_deck; then
    die "Steam Deck nie ma standardowego przełącznika Secure Boot w UEFI - przerywam ze względów bezpieczeństwa." \
        "Steam Deck has no standard Secure Boot toggle in UEFI - aborting for safety."
fi

BOARD_VENDOR="$(detect_board_vendor)"
IS_ASUS=0
IS_GIGABYTE=0
IS_MSI=0
if grep -qiE 'asus|asustek' <<< "$BOARD_VENDOR"; then
    IS_ASUS=1
elif grep -qi 'gigabyte' <<< "$BOARD_VENDOR"; then
    IS_GIGABYTE=1
elif grep -qiE 'msi|micro-star' <<< "$BOARD_VENDOR"; then
    IS_MSI=1
fi

ask_yes_no() {
    local prompt_pl="$1" prompt_en="$2" choice=""
    echo -en "${BLU}==> $(_pick_msg "$prompt_pl" "$prompt_en")${RST}"
    if [[ -r /dev/tty ]]; then
        read -r choice < /dev/tty || return 1
    else
        read -r choice || return 1
    fi
    case "$choice" in
        [YyTt]*) return 0 ;;
        *) return 1 ;;
    esac
}

ask_eac_mode() {
    local choice=""
    while true; do
        if [[ "$SCRIPT_LANG" == "pl" ]]; then
            echo "${BLU}==> Wybierz tryb konfiguracji dla openSUSE Tumbleweed:${RST}"
            echo "  1) Tylko Secure Boot (openSUSE shim + podpisane jądro + MOK/DKMS)"
            echo "  2) Secure Boot + Easy Anti-Cheat (Linux v2 - bez lokalnych kluczy MOK)"
            echo -en "${BLU}==> Wybór [1/2]: ${RST}"
        else
            echo "${BLU}==> Choose openSUSE Tumbleweed setup mode:${RST}"
            echo "  1) Secure Boot only (openSUSE shim + signed kernel + MOK/DKMS)"
            echo "  2) Secure Boot + Easy Anti-Cheat (Linux v2 - no local MOK keys)"
            echo -en "${BLU}==> Choice [1/2]: ${RST}"
        fi
        if [[ -r /dev/tty ]]; then
            read -r choice < /dev/tty || die "Przerwano wybór trybu." "Mode selection aborted."
        else
            read -r choice || die "Przerwano wybór trybu." "Mode selection aborted."
        fi
        case "$choice" in
            1)
                WITH_EAC=0
                info "Wybrano: tylko Secure Boot." "Selected: Secure Boot only."
                return 0
                ;;
            2)
                WITH_EAC=1
                info "Wybrano: Secure Boot + Easy Anti-Cheat (Linux v2)." \
                     "Selected: Secure Boot + Easy Anti-Cheat (Linux v2)."
                return 0
                ;;
            *)
                warn "Wpisz 1 lub 2." "Enter 1 or 2."
                ;;
        esac
    done
}

print_uefi_enable_hints() {
    if [[ $IS_ASUS -eq 1 ]]; then
        warn "ASUS: Boot -> Secure Boot -> OS Type: Windows UEFI Mode oraz Secure Boot Mode: Standard (przywróć fabryczne klucze Microsoft, jeśli były czyszczone)." \
             "ASUS: Boot -> Secure Boot -> OS Type: Windows UEFI Mode and Secure Boot Mode: Standard (restore factory Microsoft keys if cleared)."
    elif [[ $IS_MSI -eq 1 ]]; then
        warn "MSI: Secure Boot Mode: Standard (fabryczne klucze Microsoft) i włącz Secure Boot." \
             "MSI: Secure Boot Mode: Standard (factory Microsoft keys) and enable Secure Boot."
    elif [[ $IS_GIGABYTE -eq 1 ]]; then
        warn "Gigabyte: ustaw Secure Boot Mode: Standard (Restore Factory Keys, jeśli był Setup Mode) i włącz Secure Boot." \
             "Gigabyte: set Secure Boot Mode: Standard (Restore Factory Keys if in Setup Mode) and enable Secure Boot."
    else
        warn "W UEFI ustaw Secure Boot na Enabled w trybie Standard (z fabrycznymi kluczami Microsoft - openSUSE korzysta z shim i NIE wymaga Setup Mode)." \
             "In UEFI set Secure Boot to Enabled in Standard mode (with factory Microsoft keys - openSUSE uses shim and does NOT require Setup Mode)."
    fi
}

if [[ $REMOVE_EAC -eq 0 && -z "$WITH_EAC" ]]; then
    ask_eac_mode
fi

sudo -v

(
    set +e
    trap - ERR
    while kill -0 "$$" 2>/dev/null; do
        sleep 50
        kill -0 "$$" 2>/dev/null || exit 0
        sudo -n -v 2>/dev/null || exit 0
    done
) </dev/null >/dev/null 2>&1 &
SUDO_KEEPALIVE_PID=$!

detect_esp() {
    local p
    if command -v bootctl >/dev/null 2>&1; then
        p=$(sudo bootctl --print-esp-path 2>/dev/null || true)
        if [[ -n "$p" && -d "$p" ]]; then
            sudo ls "$p" >/dev/null 2>&1 || true
            if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
                echo "$p"
                return 0
            fi
        fi
    fi
    for p in /boot/efi /efi /boot; do
        [[ -d "$p" ]] || continue
        sudo ls "$p" >/dev/null 2>&1 || true
        if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

ESP=$(detect_esp) || die "Nie można wykryć partycji ESP." "Unable to detect the ESP partition."
info "ESP: $ESP" "ESP: $ESP"
if [[ -n "$BOARD_VENDOR" ]]; then
    info "Producent płyty głównej: $BOARD_VENDOR" "Motherboard vendor: $BOARD_VENDOR"
fi

detect_mode() {
    local detected=""
    if command -v update-bootloader >/dev/null 2>&1; then
        detected=$(sudo update-bootloader --show 2>/dev/null | tr -d '[:space:]' || true)
        case "$detected" in
            grub2-bls|grub2-efi|systemd-boot)
                echo "$detected"
                return 0
                ;;
        esac
    fi
    if [[ -r "$SYSCONFIG_BL" ]]; then
        detected=$(awk -F= '/^[[:space:]]*LOADER_TYPE[[:space:]]*=/ { gsub(/^[[:space:]]*"?|"?[[:space:]]*$/, "", $2); print $2; exit }' "$SYSCONFIG_BL")
        case "$detected" in
            grub2-bls|grub2-efi|systemd-boot)
                echo "$detected"
                return 0
                ;;
        esac
    fi
    if rpm -q grub2-x86_64-efi-bls >/dev/null 2>&1 || rpm -q sdbootutil >/dev/null 2>&1; then
        if command -v bootctl >/dev/null 2>&1 && sudo bootctl is-installed >/dev/null 2>&1; then
            echo systemd-boot
            return 0
        fi
        echo grub2-bls
        return 0
    fi
    if command -v bootctl >/dev/null 2>&1 && sudo bootctl is-installed >/dev/null 2>&1; then
        echo systemd-boot
        return 0
    fi
    if command -v grub2-mkconfig >/dev/null 2>&1 || sudo test -f /boot/grub2/grub.cfg; then
        echo grub2-efi
        return 0
    fi
    return 1
}

if [[ -z "$MODE" ]]; then
    MODE=$(detect_mode) || die "Nie wykryto grub2-bls, grub2-efi ani systemd-boot. Użyj --mode=." \
                               "Neither grub2-bls, grub2-efi nor systemd-boot was detected. Use --mode=."
    info "Wykryty menedżer rozruchu: $MODE" "Detected boot manager: $MODE"
else
    info "Wymuszony menedżer rozruchu: $MODE" "Forced boot manager: $MODE"
fi

strip_eac_from_cmdline_file() {
    local cur cleaned
    sudo test -f "$KERNEL_CMDLINE" || return 1
    cur=$(grep -vE '^[[:space:]]*(#|$)' "$KERNEL_CMDLINE" | tr '\n' ' ')
    cleaned=$(echo "$cur" | sed -E \
        's/(^| )lockdown=integrity( |$)/ /g; s/(^| )iommu\.passthrough=0( |$)/ /g; s/(^| )module\.sig_enforce=1( |$)/ /g; s/(^| )sysctl\.kernel\.kexec_load_disabled=1( |$)/ /g; s/(^| )intel_iommu=on( |$)/ /g; s/[[:space:]]+/ /g; s/^ +| +$//g')
    printf '%s\n' "$cleaned" | sudo tee "$KERNEL_CMDLINE" >/dev/null
}

remove_eac_config() {
    local a
    if [[ "$MODE" == "grub2-efi" ]]; then
        command -v update-bootloader >/dev/null 2>&1 || die "Brak polecenia update-bootloader." "update-bootloader command not found."
        info "Usuwanie parametrów jądra EAC przez update-bootloader..." \
             "Removing EAC kernel parameters via update-bootloader..."
        for a in lockdown=integrity iommu.passthrough=0 module.sig_enforce=1 sysctl.kernel.kexec_load_disabled=1 intel_iommu=on; do
            sudo update-bootloader --del-option "$a" 2>/dev/null || true
        done
        sudo update-bootloader --config
    else
        if sudo test -f "$KERNEL_CMDLINE_BAK"; then
            info "Przywracanie $KERNEL_CMDLINE z kopii zapasowej..." "Restoring $KERNEL_CMDLINE from backup..."
            sudo mv "$KERNEL_CMDLINE_BAK" "$KERNEL_CMDLINE"
        elif sudo test -f "$KERNEL_CMDLINE"; then
            info "Usuwanie parametrów EAC z $KERNEL_CMDLINE..." "Removing EAC parameters from $KERNEL_CMDLINE..."
            strip_eac_from_cmdline_file
        fi
        if command -v sdbootutil >/dev/null 2>&1; then
            info "Aktualizacja wpisów rozruchowych (sdbootutil update-all-entries)..." \
                 "Updating boot entries (sdbootutil update-all-entries)..."
            sudo sdbootutil update-all-entries
        elif command -v update-bootloader >/dev/null 2>&1; then
            sudo update-bootloader --config
        fi
    fi
    info "Usunięto parametry jądra EAC." "Removed EAC kernel parameters."
    if ask_yes_no "Czy chcesz teraz zrestartować system? [T/N]: " "Do you want to restart the system now? [Y/N]: "; then
        DO_REBOOT=1
    fi
    exit 0
}

if [[ $REMOVE_EAC -eq 1 ]]; then
    remove_eac_config
fi

get_dkms_mok_paths() {
    DKMS_MOK_KEY="/var/lib/dkms/mok.key"
    DKMS_MOK_PUB="/var/lib/dkms/mok.pub"
    if [[ -r /etc/dkms/framework.conf ]]; then
        local k p
        k=$(awk -F= '/^[[:space:]]*mok_signing_key[[:space:]]*=/ { gsub(/^[[:space:]]*"?|"?[[:space:]]*$/, "", $2); print $2; exit }' /etc/dkms/framework.conf)
        p=$(awk -F= '/^[[:space:]]*mok_certificate[[:space:]]*=/ { gsub(/^[[:space:]]*"?|"?[[:space:]]*$/, "", $2); print $2; exit }' /etc/dkms/framework.conf)
        [[ -n "$k" ]] && DKMS_MOK_KEY="$k"
        [[ -n "$p" ]] && DKMS_MOK_PUB="$p"
    fi
}

read_kernel_config_option() {
    local opt="$1"
    local kcfg="/boot/config-$(uname -r)"
    if [[ -r "$kcfg" ]]; then
        grep -qx "$opt" "$kcfg"
        return $?
    elif [[ -r /proc/config.gz ]]; then
        zcat /proc/config.gz 2>/dev/null | grep -qx "$opt"
        return $?
    fi
    return 2
}

check_eac_prerequisites() {
    local tpm_ver="" rc
    if [[ -r /sys/class/tpm/tpm0/tpm_version_major ]]; then
        tpm_ver=$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || true)
    fi
    if [[ "$tpm_ver" != "2" && ! -e /dev/tpmrm0 ]]; then
        die "Brak TPM 2.0 - Easy Anti-Cheat Linux v2 wymaga włączonego TPM 2.0 (AMD fTPM / Intel PTT) w UEFI." \
            "TPM 2.0 not found - Easy Anti-Cheat Linux v2 requires TPM 2.0 (AMD fTPM / Intel PTT) enabled in UEFI."
    fi

    if [[ ! -e /sys/firmware/acpi/tables/DMAR && ! -e /sys/firmware/acpi/tables/IVRS ]] \
        && ! compgen -G "/sys/kernel/iommu_groups/*" >/dev/null 2>&1; then
        die "Brak aktywnego IOMMU - Easy Anti-Cheat Linux v2 wymaga włączonego IOMMU (AMD-Vi / Intel VT-d) w UEFI." \
            "Active IOMMU not found - Easy Anti-Cheat Linux v2 requires IOMMU (AMD-Vi / Intel VT-d) enabled in UEFI."
    fi

    rc=0
    read_kernel_config_option 'CONFIG_BPF_LSM=y' || rc=$?
    if [[ $rc -eq 1 ]]; then
        warn "Bieżące jądro ($(uname -r)) nie ma CONFIG_BPF_LSM=y - EAC Linux v2 może nie uruchomić się na tym jądrze." \
             "Current kernel ($(uname -r)) lacks CONFIG_BPF_LSM=y - EAC Linux v2 may fail on this kernel."
    fi

    rc=0
    read_kernel_config_option 'CONFIG_SECURITY_LOCKDOWN_LSM=y' || rc=$?
    if [[ $rc -eq 1 ]]; then
        warn "Bieżące jądro ($(uname -r)) nie ma CONFIG_SECURITY_LOCKDOWN_LSM=y." \
             "Current kernel ($(uname -r)) lacks CONFIG_SECURITY_LOCKDOWN_LSM=y."
    fi

    if [[ -r /sys/kernel/security/lsm ]] && ! grep -qw 'bpf' /sys/kernel/security/lsm; then
        warn "BPF LSM nie jest aktywny w bieżącym /sys/kernel/security/lsm ($(cat /sys/kernel/security/lsm))." \
             "BPF LSM is not active in current /sys/kernel/security/lsm ($(cat /sys/kernel/security/lsm))."
    fi

    if command -v dkms >/dev/null 2>&1 && [[ -n "$(dkms status 2>/dev/null || true)" ]]; then
        warn "Wykryto moduły DKMS - lokalnie podpisywane moduły i własny klucz MOK są odrzucane przez EAC Linux v2." \
             "DKMS modules detected - locally signed modules and custom MOK keys are rejected by EAC Linux v2."
    fi

    if rpm -qa 'nvidia-driver-*-kmp-*' 2>/dev/null | grep -q . && ! rpm -qa 'nvidia-open-driver-*-signed-kmp-*' 2>/dev/null | grep -q .; then
        warn "Wykryto niewspierany dla EAC lokalnie budowany KMP NVIDIA - na openSUSE z Secure Boot i EAC zalecany jest podpisany pakiet nvidia-open-driver-G06-signed-kmp-default (dla kart Turing / GTX 16 / RTX 20+)." \
             "Locally built NVIDIA KMP detected - for openSUSE with Secure Boot and EAC the signed package nvidia-open-driver-G06-signed-kmp-default (Turing / GTX 16 / RTX 20+) is recommended."
    fi

    if [[ "$ENROLL_MOK" == "yes" ]]; then
        warn "Ignoruję --enroll-mok w trybie EAC Linux v2 (własny klucz MOK blokuje uruchamianie gier z EAC)." \
             "Ignoring --enroll-mok in EAC Linux v2 mode (custom MOK keys prevent EAC games from launching)."
    fi
}

if [[ $WITH_EAC -eq 1 ]]; then
    check_eac_prerequisites
fi

PKGS=(shim mokutil efibootmgr perl-Bootloader)
case "$MODE" in
    grub2-efi)
        PKGS+=(grub2-x86_64-efi)
        ;;
    grub2-bls)
        PKGS+=(sdbootutil grub2-x86_64-efi-bls)
        ;;
    systemd-boot)
        PKGS+=(sdbootutil systemd-boot)
        ;;
esac

if [[ $WITH_EAC -eq 1 ]]; then
    PKGS+=(tpm2.0-tools)
elif command -v dkms >/dev/null 2>&1 && ! command -v openssl >/dev/null 2>&1; then
    PKGS+=(openssl)
fi

MISSING_PKGS=()
for p in "${PKGS[@]}"; do
    rpm -q "$p" >/dev/null 2>&1 || MISSING_PKGS+=("$p")
done

if (( ${#MISSING_PKGS[@]} > 0 )); then
    if [[ $SKIP_REFRESH -eq 0 ]]; then
        info "Odświeżanie repozytoriów zypper..." "Refreshing zypper repositories..."
        sudo zypper --non-interactive refresh
    fi
    info "Instalacja brakujących pakietów (${MISSING_PKGS[*]})..." \
         "Installing missing packages (${MISSING_PKGS[*]})..."
    sudo zypper --non-interactive install --no-recommends "${MISSING_PKGS[@]}"
fi

get_sb_state() {
    local st=""
    SB_ENABLED=0
    SETUP_MODE=0
    st="$(mokutil --sb-state 2>/dev/null || true)"
    if grep -qi 'SecureBoot enabled' <<< "$st"; then
        SB_ENABLED=1
    fi
    if [[ -r /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c ]]; then
        local byte
        byte=$(tail -c +5 /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c 2>/dev/null | od -An -tu1 | tr -d ' \n' || true)
        [[ "$byte" == "1" ]] && SETUP_MODE=1
    fi
}

get_sb_state
if [[ $SETUP_MODE -eq 1 ]]; then
    warn "Firmware znajduje się w Setup Mode! openSUSE używa oficjalnego shim podpisanego przez Microsoft - w UEFI przywróć fabryczne klucze (Restore Factory Keys) i włącz Secure Boot w trybie Standard." \
         "Firmware is in Setup Mode! openSUSE uses official Microsoft-signed shim - restore factory keys in UEFI and enable Secure Boot in Standard mode."
fi

enable_sysconfig_secure_boot() {
    info "Włączanie SECURE_BOOT=\"yes\" w $SYSCONFIG_BL..." \
         "Enabling SECURE_BOOT=\"yes\" in $SYSCONFIG_BL..."
    if sudo test -f "$SYSCONFIG_BL"; then
        if sudo grep -qE '^[[:space:]]*#?[[:space:]]*SECURE_BOOT=' "$SYSCONFIG_BL"; then
            sudo sed -i -E 's|^[[:space:]]*#?[[:space:]]*SECURE_BOOT=.*|SECURE_BOOT="yes"|' "$SYSCONFIG_BL"
        else
            printf '\nSECURE_BOOT="yes"\n' | sudo tee -a "$SYSCONFIG_BL" >/dev/null
        fi
    else
        printf 'LOADER_TYPE="%s"\nSECURE_BOOT="yes"\n' "$MODE" | sudo tee "$SYSCONFIG_BL" >/dev/null
    fi
}

configure_bootloader_and_eac_args() {
    local a cur new_cmdline

    enable_sysconfig_secure_boot

    if [[ "$MODE" == "grub2-efi" ]]; then
        if [[ $WITH_EAC -eq 1 ]]; then
            info "Dodawanie parametrów jądra Easy Anti-Cheat przez update-bootloader (${EAC_ARGS[*]})..." \
                 "Adding Easy Anti-Cheat kernel parameters via update-bootloader (${EAC_ARGS[*]})..."
            for a in "${EAC_ARGS[@]}"; do
                sudo update-bootloader --add-option "$a"
            done
        fi
        info "Instalacja i aktualizacja GRUB2-EFI + shim (update-bootloader --reinit)..." \
             "Installing and updating GRUB2-EFI + shim (update-bootloader --reinit)..."
        sudo update-bootloader --reinit
    else
        if [[ $WITH_EAC -eq 1 ]]; then
            if sudo test -f "$KERNEL_CMDLINE"; then
                if ! sudo test -f "$KERNEL_CMDLINE_BAK"; then
                    sudo cp -p "$KERNEL_CMDLINE" "$KERNEL_CMDLINE_BAK"
                fi
                cur=$(grep -vE '^[[:space:]]*(#|$)' "$KERNEL_CMDLINE" | tr '\n' ' ')
            else
                cur=$(sed -E 's/(^| )BOOT_IMAGE=[^ ]*//g; s/(^| )initrd=[^ ]*//g' /proc/cmdline)
            fi
            cur=$(echo "$cur" | sed -E \
                's/(^| )lockdown=[^ ]*//g; s/(^| )iommu\.passthrough=[^ ]*//g; s/(^| )module\.sig_enforce=[^ ]*//g; s/(^| )sysctl\.kernel\.kexec_load_disabled=[^ ]*//g; s/(^| )intel_iommu=[^ ]*//g; s/[[:space:]]+/ /g; s/^ +| +$//g')
            new_cmdline="$cur ${EAC_ARGS[*]}"
            info "Aktualizacja $KERNEL_CMDLINE dla Easy Anti-Cheat..." \
                 "Updating $KERNEL_CMDLINE for Easy Anti-Cheat..."
            printf '%s\n' "$new_cmdline" | sudo tee "$KERNEL_CMDLINE" >/dev/null
        fi

        if command -v sdbootutil >/dev/null 2>&1; then
            info "Instalacja bootloadera $MODE z shim (sdbootutil install)..." \
                 "Installing $MODE bootloader with shim (sdbootutil install)..."
            sudo sdbootutil install --secure-boot 2>/dev/null || sudo sdbootutil install
            info "Aktualizacja wpisów rozruchowych (sdbootutil update-all-entries)..." \
                 "Updating boot entries (sdbootutil update-all-entries)..."
            sudo sdbootutil update-all-entries
        else
            info "Aktualizacja bootloadera przez update-bootloader --reinit..." \
                 "Updating bootloader via update-bootloader --reinit..."
            sudo update-bootloader --reinit
        fi
    fi
}

kernel_has_unsigned_dkms() {
    local kver="$1"
    local dir ko signer
    local -a kos=()

    for dir in "/lib/modules/$kver/updates" "/usr/lib/modules/$kver/updates" "/lib/modules/$kver/extra" "/usr/lib/modules/$kver/extra"; do
        [[ -d "$dir" ]] || continue
        mapfile -t kos < <(sudo find "$dir" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' -o -name '*.ko.gz' \) 2>/dev/null || true)
        for ko in "${kos[@]}"; do
            [[ -n "$ko" ]] || continue
            signer=$(modinfo -F signer "$ko" 2>/dev/null || true)
            if [[ -z "$signer" ]]; then
                return 0
            fi
        done
    done
    return 1
}

rebuild_and_sign_dkms_modules() {
    local force_all="${1:-0}"
    local dkms_out line mod ver kver
    local -A kernels_to_update=()
    local -a entries=()

    command -v dkms >/dev/null 2>&1 || return 0
    dkms_out="$(dkms status 2>/dev/null || true)"
    [[ -n "$dkms_out" ]] || return 0

    mapfile -t entries < <(awk '
        /: installed/ {
            gsub(/, +/, ",")
            split($0, fields, ",")
            m = split(fields[1], a, "/")
            if (m == 2) {
                mod = a[1]; ver = a[2]; kver = fields[2]
            } else {
                mod = fields[1]; ver = fields[2]; kver = fields[3]
            }
            if (mod != "" && ver != "" && kver != "") print mod "\t" ver "\t" kver
        }
    ' <<< "$dkms_out")

    (( ${#entries[@]} > 0 )) || return 0

    for line in "${entries[@]}"; do
        IFS=$'\t' read -r mod ver kver <<< "$line"
        if [[ "$force_all" -eq 1 ]] || kernel_has_unsigned_dkms "$kver"; then
            info "Przebudowywanie i podpisywanie modułu DKMS: $mod/$ver dla jądra $kver..." \
                 "Rebuilding and signing DKMS module: $mod/$ver for kernel $kver..."
            if sudo dkms build --force -m "$mod" -v "$ver" -k "$kver" \
                && sudo dkms install --force -m "$mod" -v "$ver" -k "$kver"; then
                kernels_to_update["$kver"]=1
            else
                warn "Nie udało się przebudować modułu DKMS $mod/$ver dla $kver (sprawdź kernel-default-devel)." \
                     "Failed to rebuild DKMS module $mod/$ver for $kver (check kernel-default-devel)."
            fi
        else
            info "Moduły DKMS dla jądra $kver ($mod/$ver) są już podpisane." \
                 "DKMS modules for kernel $kver ($mod/$ver) are already signed."
        fi
    done

    if command -v dracut >/dev/null 2>&1; then
        for kver in "${!kernels_to_update[@]}"; do
            info "Regenerowanie initramfs dla jądra $kver (dracut --force)..." \
                 "Regenerating initramfs for kernel $kver (dracut --force)..."
            sudo dracut --force --kver "$kver"
        done
    fi
}

configure_mok_secureboot() {
    local new_mok=0 dkms_status_out="" cert
    local -a vendor_certs=()

    [[ "$ENROLL_MOK" != "no" ]] || return 0
    get_dkms_mok_paths

    mapfile -t vendor_certs < <({
        sudo find /etc/uefi/certs -maxdepth 1 -type f \( -iname '*.crt' -o -iname '*.der' \) 2>/dev/null || true
        sudo find /var/lib/nvidia-pubkeys /usr/share/nvidia-pubkeys -maxdepth 1 -type f \( -iname '*.crt' -o -iname '*.der' \) 2>/dev/null || true
    } | sort -u)

    for cert in "${vendor_certs[@]}"; do
        [[ -n "$cert" ]] || continue
        if mokutil --test-key "$cert" 2>/dev/null | grep -qi 'is already enrolled'; then
            info "Certyfikat pakietu openSUSE ($cert) jest już zarejestrowany w MOK." \
                 "openSUSE package certificate ($cert) is already enrolled in MOK."
        else
            warn "Wykryto niezarejestrowany certyfikat pakietu ($cert)." \
                 "Unenrolled package certificate detected ($cert)."
            if [[ "$ENROLL_MOK" == "yes" ]] || ask_yes_no "Zaimportować certyfikat $cert przez mokutil? [T/N]: " \
                                                         "Import certificate $cert via mokutil? [Y/N]: "; then
                info "Ustaw jednorazowe hasło MOK i potwierdź je po restarcie (Enroll MOK -> Continue -> Yes):" \
                     "Set a one-time MOK password and confirm it after reboot (Enroll MOK -> Continue -> Yes):"
                sudo mokutil --import "$cert"
                MOK_IMPORTED=1
            fi
        fi
    done

    if command -v dkms >/dev/null 2>&1; then
        dkms_status_out="$(dkms status 2>/dev/null || true)"
    fi

    if [[ -n "$dkms_status_out" ]] && { ! sudo test -f "$DKMS_MOK_KEY" || ! sudo test -f "$DKMS_MOK_PUB"; }; then
        info "Generowanie pary kluczy MOK dla podpisywania modułów DKMS..." \
             "Generating MOK key pair for DKMS module signing..."
        sudo install -d -m 755 "$(dirname "$DKMS_MOK_KEY")" "$(dirname "$DKMS_MOK_PUB")"
        sudo dkms generate_mok 2>/dev/null || true
        if ! sudo test -f "$DKMS_MOK_KEY" || ! sudo test -f "$DKMS_MOK_PUB"; then
            command -v openssl >/dev/null 2>&1 || die "Brak openssl do wygenerowania klucza DKMS MOK." "openssl not found to generate DKMS MOK key."
            sudo openssl req -new -x509 -newkey rsa:2048 \
                -keyout "$DKMS_MOK_KEY" -outform DER -out "$DKMS_MOK_PUB" \
                -nodes -days 36500 -subj "/CN=DKMS module signing key/"
            sudo chmod 600 "$DKMS_MOK_KEY"
            sudo chmod 644 "$DKMS_MOK_PUB"
        fi
        new_mok=1
    fi

    if [[ -n "$dkms_status_out" ]]; then
        rebuild_and_sign_dkms_modules "$new_mok"
    fi

    if sudo test -f "$DKMS_MOK_PUB"; then
        if mokutil --test-key "$DKMS_MOK_PUB" 2>/dev/null | grep -qi 'is already enrolled'; then
            info "Klucz DKMS MOK ($DKMS_MOK_PUB) jest już zarejestrowany w UEFI." \
                 "DKMS MOK key ($DKMS_MOK_PUB) is already enrolled in UEFI."
        else
            info "Importowanie klucza DKMS MOK ($DKMS_MOK_PUB) przez mokutil..." \
                 "Importing DKMS MOK key ($DKMS_MOK_PUB) via mokutil..."
            info "Ustaw jednorazowe hasło MOK i potwierdź je po restarcie (Enroll MOK -> Continue -> Yes):" \
                 "Set a one-time MOK password and confirm it after reboot (Enroll MOK -> Continue -> Yes):"
            sudo mokutil --import "$DKMS_MOK_PUB"
            MOK_IMPORTED=1
        fi
    fi
}

is_known_trusted_mok_subject() {
    grep -qiE 'openSUSE Secure Boot|SUSE Linux|openSUSE Project' <<< "$1"
}

check_eac_mok_conflicts() {
    local enrolled_out pending_out s
    local -a all_subjects=() untrusted_subjects=()

    get_dkms_mok_paths

    pending_out="$(mokutil --list-new 2>&1 || true)"
    if grep -qiE '^[[:space:]]*Subject:' <<< "$pending_out"; then
        warn "Wykryto oczekujący import nowego klucza MOK (mokutil --list-new) - lokalny klucz MOK zablokuje Easy Anti-Cheat Linux v2!" \
             "Pending MOK key import detected (mokutil --list-new) - a local MOK key will block Easy Anti-Cheat Linux v2!"
        if ask_yes_no "Anulować oczekujący import klucza MOK (mokutil --revoke-import)? [T/N]: " \
                      "Cancel pending MOK key import (mokutil --revoke-import)? [Y/N]: "; then
            sudo mokutil --revoke-import
            info "Anulowano oczekujący import klucza MOK." "Pending MOK key import revoked."
        fi
    fi

    enrolled_out="$(mokutil --list-enrolled 2>&1 || true)"
    mapfile -t all_subjects < <(grep -iE '^[[:space:]]*Subject:' <<< "$enrolled_out" | sed -E 's/^[[:space:]]+//' || true)

    for s in "${all_subjects[@]}"; do
        [[ -n "$s" ]] || continue
        if ! is_known_trusted_mok_subject "$s"; then
            untrusted_subjects+=("$s")
        fi
    done

    if (( ${#untrusted_subjects[@]} == 0 )); then
        info "Nie wykryto lokalnych (niezaufanych) kluczy MOK w MokListRT." \
             "No local (untrusted) MOK keys detected in MokListRT."
        return 0
    fi

    warn "Wykryto niezaufane / lokalne klucze MOK w UEFI (MokListRT) - Easy Anti-Cheat Linux v2 odrzuca systemy z własnymi kluczami MOK!" \
         "Untrusted / local MOK key(s) detected in UEFI (MokListRT) - Easy Anti-Cheat Linux v2 rejects systems with custom MOK keys!"
    for s in "${untrusted_subjects[@]}"; do
        warn "  $s" "  $s"
    done

    if (( ${#untrusted_subjects[@]} == 1 )) && sudo test -f "$DKMS_MOK_PUB" \
        && mokutil --test-key "$DKMS_MOK_PUB" 2>/dev/null | grep -qi 'is already enrolled'; then
        if ask_yes_no "Usunąć lokalny klucz DKMS MOK ($DKMS_MOK_PUB) przez mokutil --delete (wymaga potwierdzenia w MOK Manager po restarcie)? [T/N]: " \
                      "Delete local DKMS MOK key ($DKMS_MOK_PUB) via mokutil --delete (requires confirmation in MOK Manager on reboot)? [Y/N]: "; then
            info "Ustaw jednorazowe hasło i potwierdź usunięcie po restarcie (Delete MOK -> Continue -> Yes):" \
                 "Set a one-time password and confirm deletion after reboot (Delete MOK -> Continue -> Yes):"
            sudo mokutil --delete "$DKMS_MOK_PUB"
            MOK_REMOVAL_QUEUED=1
        fi
    else
        if ask_yes_no "Wyczyścić wszystkie lokalne klucze MOK przez mokutil --reset (nie usuwa wbudowanego klucza shim openSUSE; wymaga potwierdzenia w MOK Manager)? [T/N]: " \
                      "Clear all local MOK keys via mokutil --reset (does not remove openSUSE shim's built-in key; requires confirmation in MOK Manager)? [Y/N]: "; then
            info "Ustaw jednorazowe hasło i potwierdź reset po restarcie (Reset MOK -> Continue -> Yes):" \
                 "Set a one-time password and confirm reset after reboot (Reset MOK -> Continue -> Yes):"
            sudo mokutil --reset
            MOK_REMOVAL_QUEUED=1
        fi
    fi
}

configure_bootloader_and_eac_args

if [[ $WITH_EAC -eq 1 ]]; then
    check_eac_mok_conflicts
else
    configure_mok_secureboot
fi

echo
info "Stan Secure Boot i wpisów UEFI:" "Secure Boot and UEFI entries status:"
mokutil --sb-state 2>/dev/null || true
if command -v efibootmgr >/dev/null 2>&1; then
    efibootmgr 2>/dev/null | head -n 15 || true
fi

if [[ $WITH_EAC -eq 1 ]]; then
    echo
    info "Podsumowanie wymagań Easy Anti-Cheat (Linux v2):" "Easy Anti-Cheat (Linux v2) requirements summary:"
    echo "  TPM 2.0: $(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || echo 'ok (/dev/tpmrm0)')"
    if [[ -r /sys/kernel/security/lockdown ]]; then
        echo "  Lockdown (teraz): $(cat /sys/kernel/security/lockdown)"
    fi
    if [[ -r /sys/kernel/security/lsm ]]; then
        echo "  LSM (teraz): $(cat /sys/kernel/security/lsm)"
    fi
    if [[ -r /proc/sys/kernel/kexec_load_disabled ]]; then
        echo "  kexec_load_disabled (teraz): $(cat /proc/sys/kernel/kexec_load_disabled)"
    fi
    info "Parametry jądra EAC zaczną obowiązywać po restarcie systemu." \
         "EAC kernel parameters will take effect after reboot."
fi

echo
get_sb_state
if [[ $SB_ENABLED -eq 0 ]]; then
    info "Gotowe. Zrestartuj komputer do UEFI i włącz Secure Boot (tryb Standard / fabryczne klucze Microsoft)." \
         "Done. Reboot into UEFI and enable Secure Boot (Standard mode / factory Microsoft keys)."
    print_uefi_enable_hints
else
    info "Gotowe. Secure Boot jest włączony." "Done. Secure Boot is enabled."
fi

if [[ $MOK_IMPORTED -eq 1 ]]; then
    warn "Po restarcie wybierz w niebieskim menu MOK Manager: Enroll MOK -> Continue -> Yes -> wpisz ustawione hasło -> Reboot." \
         "After reboot select in the blue MOK Manager menu: Enroll MOK -> Continue -> Yes -> enter your password -> Reboot."
elif [[ $MOK_REMOVAL_QUEUED -eq 1 ]]; then
    warn "Po restarcie wybierz w niebieskim menu MOK Manager: Delete/Reset MOK -> Continue -> Yes -> wpisz ustawione hasło -> Reboot." \
         "After reboot select in the blue MOK Manager menu: Delete/Reset MOK -> Continue -> Yes -> enter your password -> Reboot."
fi

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    echo "  Sprawdzenie po starcie: mokutil --sb-state && mokutil --list-enrolled --short"
    if [[ $WITH_EAC -eq 1 ]]; then
        echo "  Sprawdzenie parametrów jądra: cat /sys/kernel/security/lockdown /sys/kernel/security/lsm"
        echo "  Cofnięcie parametrów EAC: $0 --remove-eac"
        echo "  Pamiętaj o zainstalowaniu usługi Epic EAC oficjalnym instalatorem."
    fi
    echo "  Odzyskiwanie: wyłącz Secure Boot w UEFI."
else
    echo "  Check after boot: mokutil --sb-state && mokutil --list-enrolled --short"
    if [[ $WITH_EAC -eq 1 ]]; then
        echo "  Check kernel parameters: cat /sys/kernel/security/lockdown /sys/kernel/security/lsm"
        echo "  Revert EAC parameters: $0 --remove-eac"
        echo "  Remember to install Epic's EAC service with its official installer."
    fi
    echo "  Recovery: disable Secure Boot in UEFI."
fi
echo

if [[ $SB_ENABLED -eq 0 && $MOK_IMPORTED -eq 0 && $MOK_REMOVAL_QUEUED -eq 0 && $NO_FIRMWARE_SETUP -eq 0 ]]; then
    REBOOT_TO_FIRMWARE=1
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        RESTART_PROMPT="Czy chcesz teraz zrestartować system do ustawień UEFI? [T/N]: "
    else
        RESTART_PROMPT="Do you want to reboot into UEFI firmware settings now? [Y/N]: "
    fi
else
    REBOOT_TO_FIRMWARE=0
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        RESTART_PROMPT="Czy chcesz teraz zrestartować system? [T/N]: "
    else
        RESTART_PROMPT="Do you want to restart the system now? [Y/N]: "
    fi
fi

echo -en "${BLU}==> ${RESTART_PROMPT}${RST}"
RESTART_CHOICE=""
if [[ -r /dev/tty ]]; then
    read -r RESTART_CHOICE < /dev/tty || RESTART_CHOICE=""
else
    read -r RESTART_CHOICE || RESTART_CHOICE=""
fi
case "$RESTART_CHOICE" in
    [YyTt]*)
        DO_REBOOT=1
        ;;
esac
exit 0