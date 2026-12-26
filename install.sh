#!/bin/bash
# ======================================================
# KOMPLEKSOWY SKRYPT KONFIGURACYJNY Opensuse tumbleweed
# ======================================================

set -Eeuo pipefail
export ZYPP_LOCK_TIMEOUT=300
export PATH="/usr/sbin:/sbin:$PATH"

detect_system_lang() {
    local sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    if [[ "$sys_lang" == pl* ]]; then
        echo "pl"
    else
        echo "en"
    fi
}
SCRIPT_LANG="$(detect_system_lang)"

INFO='\033[0;34m'
SUCCESS='\033[0;32m'
WARN='\033[0;33m'
ERR='\033[0;31m'
NC='\033[0m'

TMP_LOG="$(mktemp /tmp/opensuse-install-log.XXXXXX)"
LOG_FILE="$HOME/install_error_$(date +%Y%m%d_%H%M%S).log"
RPM_DIR="$(mktemp -d /tmp/rpm_install_XXXXXX)"

FAILED_PACKAGES=()
SUDOERS_TMP=""
LIBVIRT_NET_XML=""
LIBVIRT_NET_BAK=""
LIBVIRT_NET_RESTORE=0
LSFG_TMP=""
BRAVE_GNUPGHOME=""
SUDO_READY=0
USE_RUN0=0
SUDO_KEEPALIVE_PID=""
QUIET_WARNS=0
RUN0_NOPASSWD_FILE="/etc/polkit-1/rules.d/51-run0-nopasswd.rules"
SUDOERS_NOPASSWD_FILE="/etc/sudoers.d/99-temp-installer"

exec 3>&1
exec >>"$TMP_LOG" 2>&1

_sudo_n() {
    if [ "${USE_RUN0:-0}" -eq 1 ]; then
        sudo "$@"
    else
        sudo -n "$@"
    fi
}

cleanup_on_exit() {
    local exit_code=$?
    trap '' INT TERM HUP
    trap - ERR
    set +e

    [ -n "${SUDO_KEEPALIVE_PID:-}" ] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
    declare -F restore_packagekit >/dev/null && restore_packagekit

    if [ "${SUDO_READY:-0}" = "1" ] && [ "${LIBVIRT_NET_RESTORE:-0}" = "1" ] && [ -s "${LIBVIRT_NET_BAK:-}" ]; then
        _sudo_n virsh net-define "$LIBVIRT_NET_BAK" &>/dev/null
        _sudo_n virsh net-start default &>/dev/null
        _sudo_n virsh net-autostart default &>/dev/null
    fi

    rm -f "$SUDOERS_TMP" "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK"
    rm -rf "$RPM_DIR" "$LSFG_TMP" "$BRAVE_GNUPGHOME"

    if [ "$exit_code" -ne 0 ] || [ "${#FAILED_PACKAGES[@]}" -gt 0 ] || [ "${QUIET_WARNS:-0}" -gt 0 ]; then
        cp -f "$TMP_LOG" "$LOG_FILE" 2>/dev/null
    else
        rm -f "$LOG_FILE"
    fi

    {
        printf '\033[?7h'
        if [ "$exit_code" -ne 0 ] || [ "${#FAILED_PACKAGES[@]}" -gt 0 ]; then
            echo -e "\n"
        fi
        if [ "$exit_code" -ne 0 ]; then
            if [[ "$SCRIPT_LANG" == "pl" ]]; then
                echo -e "${ERR}[X] Wystąpił błąd (kod: $exit_code). Szczegółowy log zapisano w: $LOG_FILE${NC}"
            else
                echo -e "${ERR}[X] An error occurred (code: $exit_code). Detailed log saved to: $LOG_FILE${NC}"
            fi
        fi
    } >&3 2>/dev/null
    rm -f "$TMP_LOG"

    if [ "${SUDO_READY:-0}" = "1" ]; then
        local do_reboot=0
        [ "$exit_code" -eq 0 ] && [ "${DO_REBOOT:-0}" = "1" ] && do_reboot=1
        _sudo_n sh -c 'rm -f "$1" "$2"; systemctl try-restart polkit 2>/dev/null; if [ "$3" = 1 ]; then systemctl reboot; fi' _ \
            "$RUN0_NOPASSWD_FILE" "$SUDOERS_NOPASSWD_FILE" "$do_reboot"
    fi
}
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

_pick_msg() { [[ "$SCRIPT_LANG" == "pl" ]] && echo "$1" || echo "$2"; }
_log_write() { printf "\r\033[K" >&3 2>/dev/null || true; echo -e "$1" >&3 2>/dev/null || true; echo -e "$1"; cp -f "$TMP_LOG" "$LOG_FILE" 2>/dev/null || true; }
log_info()  { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${INFO}==> $m${NC}"; }
log_ok()    { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${SUCCESS}[OK] $m${NC}"; }
log_err()   { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${ERR}[X] ERROR: $m${NC}"; }
log_warn()  { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${WARN}[!] WARN: $m${NC}"; }
log_quiet() { local m; m="$(_pick_msg "$1" "$2")"; QUIET_WARNS=$((QUIET_WARNS + 1)); echo "[!] WARN: $m"; cp -f "$TMP_LOG" "$LOG_FILE" 2>/dev/null || true; }

trap 'log_err "Błąd w linii $LINENO. Polecenie: $BASH_COMMAND" "Error at line $LINENO. Command: $BASH_COMMAND"' ERR

# ==========================================================
# PACKAGEKIT + BLOKADA ZYPPERA
# ==========================================================
PACKAGEKIT_MASKED=0
PACKAGEKIT_UNITS=(packagekit.service packagekit-offline-update.service)

disable_packagekit() {
    [[ "${PACKAGEKIT_MASKED:-0}" -eq 1 ]] && return 0
    sudo systemctl stop "${PACKAGEKIT_UNITS[@]}" 2>/dev/null || true
    if command -v killall >/dev/null 2>&1; then
        sudo killall -q packagekitd 2>/dev/null || true
    else
        sudo pkill -x packagekitd 2>/dev/null || true
    fi
    sudo systemctl mask "${PACKAGEKIT_UNITS[@]}" 2>/dev/null || true
    PACKAGEKIT_MASKED=1
}

restore_packagekit() {
    [[ "${PACKAGEKIT_MASKED:-0}" -eq 1 ]] || return 0
    _sudo_n systemctl unmask "${PACKAGEKIT_UNITS[@]}" 2>/dev/null || true
    PACKAGEKIT_MASKED=0
}

_zypper_lock_busy() {
    local f
    for f in /run/zypp.pid /var/run/zypp.pid; do
        [[ -e "$f" ]] || continue
        sudo fuser "$f" >/dev/null 2>&1 && return 0
    done
    pgrep -x 'zypper|packagekitd|zypp-refresh' >/dev/null 2>&1 && return 0
    return 1
}

wait_for_zypper_lock() {
    local timeout="${1:-300}" waited=0
    disable_packagekit
    while _zypper_lock_busy; do
        if (( waited >= timeout )); then
            log_warn "Blokada zyppera trwa ponad ${timeout}s - próbuję ją zwolnić." \
                     "zypper lock held for over ${timeout}s - trying to release it."
            sudo killall -q packagekitd 2>/dev/null || sudo pkill -x packagekitd 2>/dev/null || true
            if pgrep -x zypper >/dev/null 2>&1; then
                log_warn "zypper nadal pracuje - nie usuwam pliku blokady, kontynuuję." \
                         "zypper is still running - leaving the lock file alone, continuing."
            else
                sudo rm -f /run/zypp.pid /var/run/zypp.pid 2>/dev/null || true
            fi
            break
        fi
        sleep 3
        waited=$(( waited + 3 ))
    done
}

show_progress() {
    local step=$1
    local total=$2
    local msg=$3
    local percent=$(( step * 100 / total ))

    local cols
    cols=$(stty size </dev/tty 2>/dev/null || true)
    cols="${cols##* }"
    [[ "$cols" =~ ^[0-9]+$ ]] && (( cols > 0 )) || cols=80

    local bar_width=50
    local reserved=14
    if (( cols - reserved < bar_width )); then
        bar_width=$(( cols - reserved ))
        (( bar_width < 10 )) && bar_width=10
    fi

    local overhead=$(( bar_width + reserved ))
    local avail=$(( cols - overhead ))
    if (( avail < 5 )); then avail=5; fi
    if (( ${#msg} > avail )); then
        msg="${msg:0:$((avail - 3))}..."
    fi

    local filled=$(( percent * bar_width / 100 ))
    local empty=$(( bar_width - filled ))

    local bar_filled=""
    local bar_empty=""
    if [ $filled -gt 0 ]; then printf -v bar_filled '%*s' "$filled" ''; bar_filled="${bar_filled// /#}"; fi
    if [ $empty -gt 0 ]; then printf -v bar_empty '%*s' "$empty" ''; bar_empty="${bar_empty// /-}"; fi

    printf "\r\033[K[\033[1;32m%s\033[0;90m%s\033[0m] %3d%% | \033[1;36m%s\033[0m" "$bar_filled" "$bar_empty" "$percent" "$msg" >&3 2>/dev/null || true
}

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    MSG_PHASE_1="[1/4] Przygotowywanie..."
    MSG_PHASE_2="[2/4] Instalacja..."
    MSG_PHASE_3="[3/4] Optymalizacja..."
    MSG_PHASE_4="[4/4] Finalizowanie..."
else
    MSG_PHASE_1="[1/4] Preparing..."
    MSG_PHASE_2="[2/4] Installing..."
    MSG_PHASE_3="[3/4] Optimizing..."
    MSG_PHASE_4="[4/4] Finalizing..."
fi

TOTAL_STEPS=12

if [[ "$EUID" -eq 0 ]]; then
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        echo -e "${ERR}[X] Nie uruchamiaj skryptu jako root. Uruchom jako zwykły użytkownik z uprawnieniami sudo.${NC}" >&3 2>/dev/null || true
    else
        echo -e "${ERR}[X] Do not run this script as root. Run as a normal user with sudo.${NC}" >&3 2>/dev/null || true
    fi
    exit 1
fi

CURRENT_USER=$(whoami)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"

printf '\033[?7h\n' >&3 2>/dev/null || true

if [[ -z "$CURRENT_USER" ]]; then
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        echo -e "${ERR}[X] Nie udało się ustalić bieżącego użytkownika (whoami zwróciło pusty ciąg).${NC}" >&3 2>/dev/null || true
    else
        echo -e "${ERR}[X] Failed to determine current user (whoami returned empty string).${NC}" >&3 2>/dev/null || true
    fi
    exit 1
fi

USE_RUN0=0
SUDO_VERSION_OUT="$(sudo --version 2>/dev/null || true)"
if ! command -v visudo >/dev/null 2>&1 || grep -qi "run0" <<< "$SUDO_VERSION_OUT"; then
    USE_RUN0=1
fi

if [[ "$USE_RUN0" -eq 1 ]]; then
    if printf 'polkit.addRule(function(action, subject) {\n    if (subject.user == "%s") {\n        return polkit.Result.YES;\n    }\n});\n' "$CURRENT_USER" | sudo tee "$RUN0_NOPASSWD_FILE" > /dev/null; then
        SUDO_READY=1
        sudo systemctl try-restart polkit 2>/dev/null || true
    else
        log_err "Nie udało się uzyskać uprawnień administratora." "Failed to obtain administrator privileges."
        exit 1
    fi
else
    if ! sudo -v; then
        log_err "Nie udało się uzyskać uprawnień sudo." "Failed to obtain sudo privileges."
        exit 1
    fi
    SUDO_READY=1
    (
        trap - ERR
        set +e
        while true; do
            sudo -n true 2>/dev/null
            sleep 60
            kill -0 "$$" 2>/dev/null || exit 0
        done
    ) &
    SUDO_KEEPALIVE_PID=$!

    SUDOERS_TMP="$(mktemp)"
    printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$CURRENT_USER" > "$SUDOERS_TMP"
    if sudo visudo -cf "$SUDOERS_TMP" &>/dev/null; then
        sudo install -m 0440 -o root -g root "$SUDOERS_TMP" "$SUDOERS_NOPASSWD_FILE"
    else
        rm -f "$SUDOERS_TMP"
        if [[ "$SCRIPT_LANG" == "pl" ]]; then
            echo -e "${ERR}[X] Nieprawidłowa składnia pliku sudoers – przerywam.${NC}" >&3 2>/dev/null || true
        else
            echo -e "${ERR}[X] Invalid sudoers rule syntax - aborting.${NC}" >&3 2>/dev/null || true
        fi
        exit 1
    fi
    rm -f "$SUDOERS_TMP"
    SUDOERS_TMP=""
fi

printf '\033[?7l' >&3 2>/dev/null || true

# ==========================================================
#  ETAP 1/4: PRZYGOTOWYWANIE
# ==========================================================
show_progress 0 $TOTAL_STEPS "$MSG_PHASE_1"

disable_packagekit

pkg_installed() {
    rpm -q "$1" &>/dev/null
}

zypper_rc_ok() {
    local rc="$1"
    (( rc == 0 || (rc >= 100 && rc <= 103) || rc == 106 || rc == 107 ))
}

zypper_run() {
    local rc=0
    sudo zypper --non-interactive "$@" || rc=$?
    zypper_rc_ok "$rc"
}

install_zypper_pkgs() {
    local pkg
    for pkg in "$@"; do
        pkg_installed "$pkg" && continue
        wait_for_zypper_lock
        if zypper_run install --auto-agree-with-licenses "$pkg"; then
            continue
        fi
        if sudo zypper --non-interactive search -x -r packman "$pkg" &>/dev/null; then
            zypper_run install --allow-vendor-change --auto-agree-with-licenses --from packman "$pkg" \
                || FAILED_PACKAGES+=("$pkg")
        else
            FAILED_PACKAGES+=("$pkg")
        fi
    done
}

wait_for_zypper_lock
sudo zypper --non-interactive addrepo -cfp 90 https://ftp.gwdg.de/pub/linux/misc/packman/suse/openSUSE_Tumbleweed/ packman || true
sudo rpm --import https://ftp.gwdg.de/pub/linux/misc/packman/suse/openSUSE_Tumbleweed/repodata/repomd.xml.key 2>/dev/null || true

sudo zypper --non-interactive addrepo -cfp 100 https://download.opensuse.org/repositories/games/openSUSE_Tumbleweed/ games || true
sudo zypper --non-interactive addrepo -cfp 100 https://download.opensuse.org/repositories/Emulators/openSUSE_Tumbleweed/ emulators || true
sudo zypper --non-interactive addrepo -cfp 100 https://download.opensuse.org/repositories/Emulators:/Wine/openSUSE_Tumbleweed/ emulators-wine || true

sudo zypper --non-interactive addrepo -cfp 80 https://dl.google.com/linux/chrome/rpm/stable/x86_64 google-chrome || true
sudo rpm --import https://dl.google.com/linux/linux_signing_key.pub 2>/dev/null || true
sudo zypper --non-interactive modifyrepo -p 100 games emulators emulators-wine 2>/dev/null || true

wait_for_zypper_lock
sudo zypper --non-interactive --gpg-auto-import-keys refresh --force \
    || log_quiet "zypper refresh zakończył się błędem." "zypper refresh failed."
wait_for_zypper_lock
DUP_RC=0
sudo zypper --non-interactive dup --allow-vendor-change --auto-agree-with-licenses || DUP_RC=$?
if ! zypper_rc_ok "$DUP_RC"; then
    log_err "zypper dup nie powiódł się (kod $DUP_RC) - przerywam, żeby uniknąć częściowego upgrade'u." \
            "zypper dup failed (code $DUP_RC) - aborting to avoid a partial upgrade."
    exit 1
fi

install_zypper_pkgs curl wget pciutils gpg2 dconf

BRAVE_KEY_ID="0686B78420038257"
if ! sudo rpm --import https://brave-browser-rpm-release.s3.brave.com/brave-core.asc 2>/dev/null; then
    if command -v gpg >/dev/null 2>&1; then
        BRAVE_GNUPGHOME="$(mktemp -d)"
        KEY_FETCHED=true
        if ! gpg --homedir "$BRAVE_GNUPGHOME" --keyserver hkps://keyserver.ubuntu.com --recv-keys "$BRAVE_KEY_ID" 2>/dev/null; then
            if ! gpg --homedir "$BRAVE_GNUPGHOME" --keyserver hkps://keys.openpgp.org --recv-keys "$BRAVE_KEY_ID" 2>/dev/null; then
                KEY_FETCHED=false
            fi
        fi
        if [ "$KEY_FETCHED" = true ]; then
            gpg --homedir "$BRAVE_GNUPGHOME" --armor --export "$BRAVE_KEY_ID" > "$BRAVE_GNUPGHOME/brave-core.asc" 2>/dev/null || true
            sudo rpm --import "$BRAVE_GNUPGHOME/brave-core.asc" 2>/dev/null || true
        fi
        rm -rf "$BRAVE_GNUPGHOME"
    fi
fi

wait_for_zypper_lock
sudo zypper --non-interactive addrepo https://brave-browser-rpm-release.s3.brave.com/brave-browser.repo || true
sudo zypper --non-interactive --gpg-auto-import-keys refresh || true

GPU_TYPE="unknown"
HYBRID_GPU=false
GPU_VENDORS=()
GPU_UNKNOWN_PKGS=(
    Mesa-dri Mesa-dri-32bit Mesa-libGL1 Mesa-libGL1-32bit libvulkan1 libvulkan1-32bit
    Mesa-libRusticlOpenCL vulkan-devel Mesa-libGL-devel
)
if command -v lspci &>/dev/null; then
    GPU_INFO=$(lspci | grep -i -E "vga|3d|display" || true)

    grep -qi "nvidia" <<< "$GPU_INFO" && GPU_VENDORS+=("nvidia")
    grep -qi -E "\b(amd|ati)\b|advanced micro devices|radeon" <<< "$GPU_INFO" && GPU_VENDORS+=("amd")
    grep -qi "intel" <<< "$GPU_INFO" && GPU_VENDORS+=("intel")

    TOTAL_KNOWN=${#GPU_VENDORS[@]}

    if [ -z "$GPU_INFO" ] || [ "$TOTAL_KNOWN" -eq 0 ]; then
        HYBRID_GPU=false
        install_zypper_pkgs "${GPU_UNKNOWN_PKGS[@]}"
    elif [ "$TOTAL_KNOWN" -ge 2 ]; then
        HYBRID_GPU=true
        GPU_TYPE="$(IFS=+; echo "${GPU_VENDORS[*]}")"
        _pick_msg "Wykryto hybrydowy układ graficzny (HYBRID_GPU=$HYBRID_GPU): $GPU_TYPE" "Detected a hybrid GPU setup (HYBRID_GPU=$HYBRID_GPU): $GPU_TYPE"
    else
        HYBRID_GPU=false
        GPU_TYPE="${GPU_VENDORS[0]}"
    fi
else
    install_zypper_pkgs "${GPU_UNKNOWN_PKGS[@]}"
fi

if [[ -f "$SCRIPT_DIR/.update.sh" ]]; then
    cp -af "$SCRIPT_DIR/.update.sh" ~/.update.sh
    chmod +x ~/.update.sh
fi

if [[ -d "$SCRIPT_DIR/.local" ]]; then
    mkdir -p ~/.local
    cp -afT "$SCRIPT_DIR/.local" ~/.local
fi

if [[ -d "$SCRIPT_DIR/.config" ]]; then
    mkdir -p ~/.config
    cp -afT "$SCRIPT_DIR/.config" ~/.config
fi

show_progress 1 $TOTAL_STEPS "$MSG_PHASE_1"

TO_REMOVE=(
    opensuse-welcome-launcher plasma6-welcome dragonplayer elisa
    konqueror plasma6-browser-integration plasma6-vault transmission-gtk
    plasma6-thunderbolt kontact kmail kontrast cosmic-player
    kaddressbook kdepim-runtime akonadi-server akregator transmission-qt
    epiphany decibels korganizer kwalletmanager rhythmbox showtime
    gnome-calendar gnome-clocks gnome-user-docs gnome-contacts exaile mpv
    evolution evolution-ews
    evolution-bogofilter evolution-spamassassin pragha juk
    gnome-maps gnome-weather yelp totem parole gnome-music
)
wait_for_zypper_lock

INSTALLED_PACKAGES=()
for pkg in "${TO_REMOVE[@]}"; do
    pkg_installed "$pkg" && INSTALLED_PACKAGES+=("$pkg")
done
if [ "${#INSTALLED_PACKAGES[@]}" -gt 0 ]; then
    if ! zypper_run remove --clean-deps "${INSTALLED_PACKAGES[@]}"; then
        removed_any=1
        while [ "$removed_any" -eq 1 ]; do
            removed_any=0
            for pkg in "${INSTALLED_PACKAGES[@]}"; do
                pkg_installed "$pkg" || continue
                zypper_run remove --clean-deps "$pkg" && removed_any=1
            done
        done
        STILL_INSTALLED=()
        for pkg in "${INSTALLED_PACKAGES[@]}"; do
            pkg_installed "$pkg" && STILL_INSTALLED+=("$pkg")
        done
        if [ "${#STILL_INSTALLED[@]}" -gt 0 ]; then
            log_quiet "Nie udało się usunąć: ${STILL_INSTALLED[*]}" "Could not remove: ${STILL_INSTALLED[*]}"
        fi
    fi
fi

if pkg_installed plasma-desktop || pkg_installed plasma-workspace || pkg_installed plasma6-desktop || pkg_installed plasma6-workspace; then
    mkdir -p ~/.config
    cat > ~/.config/kwalletrc << 'EOF'
[Wallet]
Close When Idle=false
Close on Screensaver=false
Default Wallet=kdewallet
Enabled=false
First Use=false
Idle Timeout=10
Launch Manager=false
Leave Manager Open=false
Leave Open=true
Prompt on Open=false
Use One Wallet=true

[org.freedesktop.secrets]
apiEnabled=false
EOF
fi
rm -rf ~/.local/share/akonadi ~/.local/share/kmail2 ~/.local/share/local-mail ~/.local/share/contacts ~/.local/share/korganizer ~/.local/share/akregator ~/.local/share/kontact ~/.local/share/konqueror
rm -rf ~/.config/akonadi* ~/.config/kmail* ~/.config/kontact* ~/.config/korganizer* ~/.config/kaddressbook* ~/.config/akregator* ~/.config/emailidentities ~/.config/mailtransports
rm -rf ~/.cache/akonadi* ~/.cache/kmail* ~/.cache/kontact* ~/.cache/korganizer* ~/.cache/kaddressbook* ~/.cache/akregator* ~/.cache/konqueror*
rm -rf ~/.local/share/{epiphany,decibels,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,evolution,gnome-calendar,gnome-clocks,gnome-music,parole,rhythmbox,showtime,dragonplayer,elisa,cosmic-player,transmission,pragha,totem,exaile,mpv,juk}
rm -rf ~/.config/{epiphany,decibels,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,evolution,gnome-calendar,gnome-clocks,gnome-music,parole,rhythmbox,showtime,dragonplayer,elisa,cosmic-player,transmission,pragha,totem,exaile,mpv,juk}
rm -rf ~/.cache/{epiphany,decibels,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,evolution,gnome-calendar,gnome-clocks,gnome-music,parole,rhythmbox,showtime,dragonplayer,elisa,cosmic-player,transmission,pragha,totem,exaile,mpv,juk}
command -v dconf &>/dev/null && dconf reset -f /org/gnome/evolution/ || true

show_progress 2 $TOTAL_STEPS "$MSG_PHASE_1"


sudo mkdir -p /etc/NetworkManager/conf.d
echo -e "[main]\ndns=default\nrc-manager=symlink" | sudo tee /etc/NetworkManager/conf.d/dns.conf > /dev/null
echo -e "[global-dns]\n\n[global-dns-domain-*]\nservers=1.1.1.2,1.0.0.2,2606:4700:4700::1112,2606:4700:4700::1002" | sudo tee /etc/NetworkManager/conf.d/global-dns.conf > /dev/null

sudo nmcli general reload 2>/dev/null || sudo systemctl reload NetworkManager 2>/dev/null || true
ACTIVE_CONN="$(nmcli -t -f UUID,DEVICE connection show --active 2>/dev/null \
    | awk -F: '$2 != "" && $2 != "lo" && $2 !~ /^(virbr|docker|br-|veth|tun|tap)/ {print $1; exit}' || true)"
if [[ -n "$ACTIVE_CONN" ]]; then
    sudo nmcli connection modify uuid "$ACTIVE_CONN" ipv4.dns "1.1.1.2,1.0.0.2" ipv6.dns "2606:4700:4700::1112,2606:4700:4700::1002" || true
    sudo nmcli connection up uuid "$ACTIVE_CONN" || true
fi

show_progress 3 $TOTAL_STEPS "$MSG_PHASE_1"

# ==========================================================
#  ETAP 2/4: INSTALACJA
# ==========================================================
show_progress 4 $TOTAL_STEPS "$MSG_PHASE_2"

show_progress 5 $TOTAL_STEPS "$MSG_PHASE_2"

SYSTEM_PKGS=(
    dconf-editor fastfetch unrar git mc android-tools pv zenity innoextract krita
    audacity gimp gmic gimp-plugin-gmic mixxx kdenlive soundconverter handbrake-gtk
    telegram-desktop qbittorrent zsh faugus-launcher gnome-disk-utility cnf cnf-zsh
    bleachbit makeself vim cdemu-daemon cdemu-client vlc
    gamemode gamescope mangohud libvkd3d1 wine-staging wine-mono wine-gecko winetricks
    cmake meson patterns-devel-base-devel_basis ghostwriter
    kernel-devel linux-glibc-devel libelf-devel
    audacious ninja pkgconf-pkg-config clang llvm pipewire-alsa
    google-chrome-stable brave-origin flatpak zram-generator
    virt-manager qemu-tools libvirt libvirt-daemon-qemu
    libxcb1 libQt6Core6 libQt6Gui6 libQt6Widgets6 libQt6Qml6 libQt6QmlWorkerScript6
    libQt6Quick6 libQt6QuickControls2-6 libQt6QuickDialogs2-6
    libQt6QuickLayouts6 libQt6QuickTemplates2-6 qt6-declarative-imports
)

PKGS_32BIT=(
    mangohud-32bit libgamemode0-32bit libgamemodeauto0-32bit libvkd3d1-32bit
    libopenal1-32bit libXdamage1-32bit libXtst6-32bit
    libgtk-2_0-0-32bit libgtk-3-0-32bit
    libpulse0-32bit libpipewire-0_3-0-32bit alsa-plugins-pulse-32bit pipewire-alsa-32bit
    libXrandr2-32bit libXrender1-32bit
)

PKGS_CODECS=(
    vlc-codecs gstreamer-plugins-ugly ffmpeg x264 libavcodec-full
    gstreamer-plugins-good gstreamer-plugins-bad gstreamer-plugins-libav
)

NV_KERNEL_FLAVOR="$(uname -r | sed 's/.*-//')"
if [[ " ${GPU_VENDORS[*]} " == *" nvidia "* ]]; then
    wait_for_zypper_lock
    sudo zypper --non-interactive addrepo -cfp 90 https://download.nvidia.com/opensuse/tumbleweed nvidia || true
    sudo zypper --non-interactive --gpg-auto-import-keys refresh || true
fi

for vendor in "${GPU_VENDORS[@]}"; do
    case "$vendor" in
        "nvidia") SYSTEM_PKGS+=(libglvnd-32bit libva-nvidia-driver "nvidia-open-driver-G06-signed-kmp-${NV_KERNEL_FLAVOR}" nvidia-compute-utils-G06 nvidia-gl-G06 nvidia-gl-G06-32bit nvidia-video-G06 nvidia-video-G06-32bit nvidia-compute-G06 nvidia-compute-G06-32bit) ;;
        "amd")    SYSTEM_PKGS+=(Mesa-dri Mesa-dri-32bit Mesa-libGL1 Mesa-libGL1-32bit libvulkan_radeon libvulkan_radeon-32bit Mesa-libva Mesa-libva-32bit Mesa-libRusticlOpenCL vulkan-devel Mesa-libGL-devel) ;;
        "intel")  SYSTEM_PKGS+=(Mesa-dri Mesa-dri-32bit Mesa-libGL1 Mesa-libGL1-32bit libvulkan_intel libvulkan_intel-32bit intel-media-driver intel-opencl vulkan-devel Mesa-libGL-devel) ;;
    esac
done

pkg_available() {
    wait_for_zypper_lock
    sudo zypper --non-interactive install --dry-run "$1" &>/dev/null
}

QEMU_PKG=""
for candidate in qemu-kvm qemu-x86 qemu; do
    if pkg_available "$candidate"; then
        QEMU_PKG="$candidate"
        break
    fi
done
[[ -z "$QEMU_PKG" ]] && QEMU_PKG="qemu-x86"
SYSTEM_PKGS+=("$QEMU_PKG")

for candidate in qemu-ovmf-x86_64 ovmf edk2-ovmf; do
    if pkg_available "$candidate"; then
        SYSTEM_PKGS+=("$candidate")
        break
    fi
done

if [[ -n "$NV_KERNEL_FLAVOR" ]] && pkg_available "kernel-${NV_KERNEL_FLAVOR}-devel"; then
    SYSTEM_PKGS+=("kernel-${NV_KERNEL_FLAVOR}-devel")
else
    SYSTEM_PKGS+=(kernel-default-devel)
fi

if [ "${#SYSTEM_PKGS[@]}" -gt 0 ]; then
    readarray -t SYSTEM_PKGS < <(printf '%s\n' "${SYSTEM_PKGS[@]}" | awk '!seen[$0]++')
fi

install_zypper_pkgs "${SYSTEM_PKGS[@]}"
install_zypper_pkgs "${PKGS_32BIT[@]}"
install_zypper_pkgs "${PKGS_CODECS[@]}"

sudo depmod -a &>/dev/null || true

sudo systemctl disable --now cdemu-daemon 2>/dev/null || true
sudo systemctl mask cdemu-daemon 2>/dev/null || true
mkdir -p "$HOME/.config/autostart"
for f in /etc/xdg/autostart/gcdemu.desktop /etc/xdg/autostart/cdemu.desktop /usr/share/applications/gcdemu.desktop; do
    if [[ -f "$f" ]]; then
        cp -f "$f" "$HOME/.config/autostart/$(basename "$f")"
        if grep -q '^Hidden=' "$HOME/.config/autostart/$(basename "$f")"; then
            sed -i 's/^Hidden=.*/Hidden=true/' "$HOME/.config/autostart/$(basename "$f")" || true
        else
            echo "Hidden=true" >> "$HOME/.config/autostart/$(basename "$f")"
        fi
    fi
done
pkill -f gcdemu 2>/dev/null || true

setup_cdemu_context_menu() {
    local bin_dir="$HOME/.local/bin"
    local helper="$bin_dir/cdemu-helper.sh"
    local mime_type="application/x-cdemu-image"
    local ext_list_noiso="bin cue nrg mds mdf ccd cdi b6t b5t isz img"
    local mime_type_iso="application/x-cd-image"
    local ext_list_iso="iso"
    local ext_list="${ext_list_iso} ${ext_list_noiso}"
    local ext_glob_semi=""
    local e
    for e in $ext_list; do ext_glob_semi="${ext_glob_semi}*.${e};"; done

    mkdir -p "$bin_dir" "$HOME/.local/share/mime/packages"

    cat > "$HOME/.local/share/mime/packages/cdemu-images.xml" << XMLEOF
<?xml version="1.0" encoding="UTF-8"?>
<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
  <mime-type type="${mime_type}">
    <comment>CD/DVD disc image (CDEmu)</comment>
    <comment xml:lang="pl">Obraz płyty CD/DVD (CDEmu)</comment>
$(for e in $ext_list_noiso; do echo "    <glob pattern=\"*.${e}\" weight=\"100\"/>"; done)
  </mime-type>
</mime-info>
XMLEOF

    if command -v update-mime-database >/dev/null 2>&1; then
        update-mime-database "$HOME/.local/share/mime" >/dev/null 2>&1 || true
    fi

    cat > "$helper" << 'HELPEREOF'
#!/bin/bash

set -uo pipefail

sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
if [[ "$sys_lang" == pl* ]]; then
    HELPER_LANG="pl"
else
    HELPER_LANG="en"
fi

msg() { [[ "$HELPER_LANG" == "pl" ]] && echo "$1" || echo "$2"; }

ACTION="${1:-}"
shift || true

notify() {
    if have_notify=$(command -v notify-send 2>/dev/null); then
        "$have_notify" -i media-optical "CDEmu" "$1"
    else
        echo "$1"
    fi
}

if ! command -v cdemu >/dev/null 2>&1; then
    notify "$(msg "Nie znaleziono polecenia 'cdemu'. Zainstaluj cdemu-daemon i cdemu-client." "Command 'cdemu' not found. Please install cdemu-daemon and cdemu-client.")"
    exit 1
fi

if [ "$#" -eq 0 ]; then
    msg "Nie podano pliku obrazu." "No image file specified." >&2
    exit 1
fi

case "$ACTION" in
    mount)
        for IMAGE in "$@"; do
            DEV=$(cdemu status 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2=="False" {print $1; exit}')
            if [ -z "$DEV" ]; then
                notify "$(msg "Brak wolnych napędów CDEmu. Dodaj napęd: cdemu add-device" "No free CDEmu devices available. Add a device: cdemu add-device")"
                exit 1
            fi
            if cdemu load "$DEV" "$IMAGE"; then
                notify "$(msg "Zamontowano: $(basename "$IMAGE") (napęd $DEV)" "Mounted: $(basename "$IMAGE") (device $DEV)")"
            else
                notify "$(msg "Błąd montowania: $(basename "$IMAGE")" "Failed to mount: $(basename "$IMAGE")")"
            fi
        done
        ;;
    unmount)
        for IMAGE in "$@"; do
            BASE=$(basename "$IMAGE")
            DEV=$(cdemu status 2>/dev/null | awk -v b="$BASE" '$1 ~ /^[0-9]+$/ && $2=="True" && index($0,b) {print $1; exit}')
            if [ -z "$DEV" ]; then
                DEV=$(cdemu status 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2=="True" {print $1}')
                DEV=$(echo "$DEV" | head -n1)
            fi
            if [ -z "$DEV" ]; then
                notify "$(msg "Nie znaleziono zamontowanego obrazu: $BASE" "No mounted image found: $BASE")"
                continue
            fi
            if cdemu unload "$DEV"; then
                notify "$(msg "Odmontowano: $BASE (napęd $DEV)" "Unmounted: $BASE (device $DEV)")"
            else
                notify "$(msg "Błąd odmontowania: $BASE" "Failed to unmount: $BASE")"
            fi
        done
        ;;
    *)
        msg "Użycie: $0 {mount|unmount} plik_obrazu [plik_obrazu ...]" "Usage: $0 {mount|unmount} image_file [image_file ...]" >&2
        exit 1
        ;;
esac
HELPEREOF
    chmod +x "$helper"

    local native_integration=false

    if command -v dolphin >/dev/null 2>&1; then
        local kde_dir="$HOME/.local/share/kio/servicemenus"
        mkdir -p "$kde_dir"
        cat > "$kde_dir/cdemu.desktop" << KDEEOF
[Desktop Entry]
Type=Service
X-KDE-ServiceTypes=KonqPopupMenu/Plugin,FileManager/ServiceMenu
MimeType=${mime_type};
Actions=cdemuMount;cdemuUnmount;
X-KDE-Priority=TopLevel
X-KDE-Submenu=CDEmu

[Desktop Action cdemuMount]
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Icon=media-optical
Exec=${helper} mount %F

[Desktop Action cdemuUnmount]
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Icon=media-eject
Exec=${helper} unmount %F
KDEEOF
        chmod +x "$kde_dir/cdemu.desktop"
        native_integration=true
    fi

    if command -v thunar >/dev/null 2>&1; then
        local uca="$HOME/.config/Thunar/uca.xml"
        local thunar_mount_name
        local thunar_unmount_name
        thunar_mount_name="$(_pick_msg "Zamontuj obraz w CDEmu" "Mount image in CDEmu")"
        thunar_unmount_name="$(_pick_msg "Odmontuj obraz z CDEmu" "Unmount image from CDEmu")"
        mkdir -p "$HOME/.config/Thunar"
        if [ ! -f "$uca" ]; then
            cat > "$uca" << 'UCABASEEOF'
<?xml version="1.0" encoding="UTF-8"?>
<actions>
</actions>
UCABASEEOF
        fi
        if ! grep -q "cdemu-helper.sh" "$uca" 2>/dev/null && command -v python3 >/dev/null 2>&1; then
            python3 - "$uca" "$helper" "$ext_glob_semi" "$thunar_mount_name" "$thunar_unmount_name" << 'PYEOF' || true
import sys
uca_path, helper, patterns, mount_name, unmount_name = sys.argv[1:6]
with open(uca_path, "r", encoding="utf-8") as f:
    content = f.read()

new_actions = f"""
  <action>
    <icon>media-optical</icon>
    <name>{mount_name}</name>
    <unique-id>cdemu-mount-1</unique-id>
    <command>{helper} mount %F</command>
    <patterns>{patterns}</patterns>
    <startup-notify/>
    <directories/>
    <audio-files/>
    <image-files/>
    <other-files/>
    <text-files/>
    <video-files/>
  </action>
  <action>
    <icon>media-eject</icon>
    <name>{unmount_name}</name>
    <unique-id>cdemu-unmount-1</unique-id>
    <command>{helper} unmount %F</command>
    <patterns>{patterns}</patterns>
    <startup-notify/>
    <directories/>
    <audio-files/>
    <image-files/>
    <other-files/>
    <text-files/>
    <video-files/>
  </action>
"""
content = content.replace("</actions>", new_actions + "</actions>")
with open(uca_path, "w", encoding="utf-8") as f:
    f.write(content)
PYEOF
        fi
        native_integration=true
    fi

    if command -v nemo >/dev/null 2>&1; then
        local nemo_dir="$HOME/.local/share/nemo/actions"
        local nemo_ext="${ext_list// /;};"
        mkdir -p "$nemo_dir"
        cat > "$nemo_dir/cdemu-mount.nemo_action" << NEMOEOF
[Nemo Action]
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Comment=Mount selected disc image in a CDEmu virtual drive
Comment[pl]=Montuje wybrany obraz płyty w wirtualnym napędzie CDEmu
Exec=${helper} mount %F
Icon-Name=media-optical
Selection=NotNone
Extensions=${nemo_ext}
NEMOEOF
        cat > "$nemo_dir/cdemu-unmount.nemo_action" << NEMOEOF2
[Nemo Action]
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Comment=Unmount selected disc image from CDEmu
Comment[pl]=Odmontowuje wybrany obraz płyty z CDEmu
Exec=${helper} unmount %F
Icon-Name=media-eject
Selection=NotNone
Extensions=${nemo_ext}
NEMOEOF2
        chmod +x "$nemo_dir/cdemu-mount.nemo_action" "$nemo_dir/cdemu-unmount.nemo_action"
        native_integration=true
    fi

    if command -v pcmanfm-qt >/dev/null 2>&1; then
        local lxqt_dir="$HOME/.local/share/file-manager/actions"
        mkdir -p "$lxqt_dir"
        cat > "$lxqt_dir/cdemu-mount.desktop" << LXQTEOF
[Desktop Entry]
Type=Action
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Icon=media-optical
Profiles=cdemuMountProfile;

[X-Action-Profile cdemuMountProfile]
MimeTypes=${mime_type};${mime_type_iso};
Exec=${helper} mount %F
LXQTEOF
        cat > "$lxqt_dir/cdemu-unmount.desktop" << LXQTEOF2
[Desktop Entry]
Type=Action
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Icon=media-eject
Profiles=cdemuUnmountProfile;

[X-Action-Profile cdemuUnmountProfile]
MimeTypes=${mime_type};${mime_type_iso};
Exec=${helper} unmount %F
LXQTEOF2
        chmod +x "$lxqt_dir/cdemu-mount.desktop" "$lxqt_dir/cdemu-unmount.desktop"
        native_integration=true
    fi

    local app_dir="$HOME/.local/share/applications"
    if [ "$native_integration" = false ]; then
        mkdir -p "$app_dir"
        cat > "$app_dir/cdemu-mount.desktop" << APPEOF
[Desktop Entry]
Type=Application
Name=CDEmu — Mount image
Name[pl]=CDEmu — zamontuj obraz
Comment=Mount disc image in a CDEmu virtual drive
Comment[pl]=Montuje obraz płyty w wirtualnym napędzie CDEmu
Icon=media-optical
Exec=${helper} mount %F
Terminal=false
NoDisplay=true
MimeType=${mime_type};${mime_type_iso};
Categories=Utility;
APPEOF
        cat > "$app_dir/cdemu-unmount.desktop" << APPEOF2
[Desktop Entry]
Type=Application
Name=CDEmu — Unmount image
Name[pl]=CDEmu — odmontuj obraz
Comment=Unmount disc image from CDEmu
Comment[pl]=Odmontowuje obraz płyty z CDEmu
Icon=media-eject
Exec=${helper} unmount %F
Terminal=false
NoDisplay=true
MimeType=${mime_type};${mime_type_iso};
Categories=Utility;
APPEOF2
        chmod +x "$app_dir/cdemu-mount.desktop" "$app_dir/cdemu-unmount.desktop"
        if command -v update-desktop-database >/dev/null 2>&1; then
            update-desktop-database "$app_dir" >/dev/null 2>&1 || true
        fi
    else
        if [ -f "$app_dir/cdemu-mount.desktop" ] || [ -f "$app_dir/cdemu-unmount.desktop" ]; then
            rm -f "$app_dir/cdemu-mount.desktop" "$app_dir/cdemu-unmount.desktop"
            if command -v update-desktop-database >/dev/null 2>&1; then
                update-desktop-database "$app_dir" >/dev/null 2>&1 || true
            fi
        fi
    fi
}
setup_cdemu_context_menu

show_progress 6 $TOTAL_STEPS "$MSG_PHASE_2"

if command -v flatpak &>/dev/null; then
    sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo 2>/dev/null || true
    sudo flatpak update --appstream 2>/dev/null || true
    for fp_app in com.github.tchx84.Flatseal it.mijorus.gearlever; do
        flatpak info "$fp_app" &>/dev/null || sudo flatpak install -y flathub "$fp_app" 2>/dev/null || FAILED_PACKAGES+=("flatpak:$fp_app")
    done
    if ! pkg_installed faugus-launcher && ! flatpak info io.github.Faugus.faugus-launcher &>/dev/null; then
        if sudo flatpak install -y flathub io.github.Faugus.faugus-launcher 2>/dev/null; then
            kept_failed=()
            for failed_pkg in "${FAILED_PACKAGES[@]}"; do
                [[ "$failed_pkg" == "faugus-launcher" ]] || kept_failed+=("$failed_pkg")
            done
            FAILED_PACKAGES=("${kept_failed[@]}")
        fi
    fi
fi

show_progress 7 $TOTAL_STEPS "$MSG_PHASE_2"

download_rpm() {
    local name="$1" url="$2" dest="$3"
    wget -q --timeout=30 -O "$dest" "$url" || { rm -f "$dest"; FAILED_PACKAGES+=("$name"); }
}

install_discord_rpm() {
    local dest="$RPM_DIR/discord.rpm"
    if wget -q --timeout=30 --user-agent="Mozilla/5.0" "https://discord.com/api/download?platform=linux&format=rpm" -O "$dest"; then
        if grep -q "RPM" <<< "$(file "$dest" 2>/dev/null)"; then
            wait_for_zypper_lock
            zypper_run install --allow-unsigned-rpm --auto-agree-with-licenses "$dest" || FAILED_PACKAGES+=("discord")
        else
            FAILED_PACKAGES+=("discord")
        fi
        rm -f "$dest"
    else
        FAILED_PACKAGES+=("discord")
    fi
}

wait_for_zypper_lock
if pkg_installed discord; then
    :
elif zypper_run install --allow-vendor-change --auto-agree-with-licenses discord; then
    :
else
    install_discord_rpm
fi

OPENCODE_URL=""
if ! pkg_installed opencode-desktop; then
    OPENCODE_JSON="$(curl -sfL https://api.github.com/repos/anomalyco/opencode/releases/latest 2>/dev/null || true)"
    OPENCODE_URL="$(grep -m1 '"browser_download_url".*opencode-desktop-linux-x86_64\.rpm"' <<< "$OPENCODE_JSON" | cut -d '"' -f 4 || true)"
fi
if ! pkg_installed opencode-desktop; then
    if [[ -n "$OPENCODE_URL" ]]; then
        download_rpm "opencode-desktop" "$OPENCODE_URL" "$RPM_DIR/opencode-desktop.rpm"
    else
        FAILED_PACKAGES+=("opencode-desktop")
    fi
fi

shopt -s nullglob
RPM_FILES=("$RPM_DIR"/*.rpm)
shopt -u nullglob
if [[ ${#RPM_FILES[@]} -gt 0 ]]; then
    wait_for_zypper_lock
    for rpm_file in "${RPM_FILES[@]}"; do
        zypper_run install --allow-unsigned-rpm --auto-agree-with-licenses "$rpm_file" || FAILED_PACKAGES+=("$(basename "$rpm_file" .rpm)")
    done
fi
rm -rf "$RPM_DIR"

LSFG_TMP="$(mktemp -d)"
LSFG_UA="Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0"
LSFG_BASE="https://builds.lsfg-vk.dev"
LSFG_INSTALLED=0
LSFG_URLS=()

if LSFG_HTML="$(curl -fsSL --retry 3 --retry-delay 2 -A "$LSFG_UA" -e "$LSFG_BASE/" "$LSFG_BASE/" 2>/dev/null)"; then
    mapfile -t LSFG_CANDIDATES < <(
        {
            printf '%s' "$LSFG_HTML" | grep -oiE '(href|src)=["'\''][^"'\'']*lsfg-vk-[0-9]+(\.[0-9]+)*(-[A-Za-z0-9._-]+)?\.tar\.xz["'\'']' | sed -E 's/^(href|src)=["'\'']//I; s/["'\'']$//' || true
            printf '%s' "$LSFG_HTML" | grep -oiE '(https?://[^"'\'' <>[:space:]]+/)?lsfg-vk-[0-9]+(\.[0-9]+)*(-[A-Za-z0-9._-]+)?\.tar\.xz' || true
        } | awk 'NF && !seen[$0]++' | sort -rV || true
    )
    for c in "${LSFG_CANDIDATES[@]}"; do
        [[ -z "$c" ]] && continue
        case "$c" in
            http*://*) u="$c" ;;
            //*)       u="https:$c" ;;
            /*)        u="$LSFG_BASE$c" ;;
            *)         u="$LSFG_BASE/${c#./}" ;;
        esac
        LSFG_URLS+=("$u")
    done
fi

for LSFG_URL in "${LSFG_URLS[@]}"; do
    rm -f "$LSFG_TMP/lsfg-vk.tar.xz"
    if curl -fsSL --retry 3 --retry-delay 2 -A "$LSFG_UA" -e "$LSFG_BASE/" -o "$LSFG_TMP/lsfg-vk.tar.xz" "$LSFG_URL" 2>/dev/null; then
        if LSFG_TAR_LIST="$(tar -tf "$LSFG_TMP/lsfg-vk.tar.xz" 2>/dev/null)"; then
            if grep -qE '(^|/)bin/lsfg-vk-(ui|cli)$' <<< "$LSFG_TAR_LIST"; then
                BIN_LINE="$(grep -m1 -E '(^|/)bin/lsfg-vk-(ui|cli)$' <<< "$LSFG_TAR_LIST")"
                PREFIX="${BIN_LINE%bin/lsfg-vk-*}"
                PREFIX="${PREFIX#./}"
                STRIP=0
                if [[ -n "$PREFIX" ]]; then
                    STRIP="$(awk -F'/' '{print NF-1}' <<< "$PREFIX")"
                fi
                mkdir -p "$HOME/.local"
                if tar -xf "$LSFG_TMP/lsfg-vk.tar.xz" --strip-components="$STRIP" -C "$HOME/.local" 2>/dev/null; then
                    if [[ -x "$HOME/.local/bin/lsfg-vk-ui" || -x "$HOME/.local/bin/lsfg-vk-cli" ]]; then
                        LSFG_INSTALLED=1
                        break
                    fi
                fi
            fi
        fi
    fi
done

if [[ "$LSFG_INSTALLED" -eq 0 ]]; then
    FAILED_PACKAGES+=("lsfg-vk")
else
    for LSFG_BIN in lsfg-vk-ui lsfg-vk-cli; do
        if [[ -x "$HOME/.local/bin/$LSFG_BIN" ]]; then
            sudo ln -sf "$HOME/.local/bin/$LSFG_BIN" "/usr/local/bin/$LSFG_BIN" || true
        fi
    done
    mkdir -p "$HOME/.local/share/applications"
    for LSFG_DESKTOP in "$HOME"/.local/share/applications/*lsfg*.desktop; do
        [[ -f "$LSFG_DESKTOP" ]] || continue
        sed -i -E "s|^Exec=\"?lsfg-vk-ui|Exec=$HOME/.local/bin/lsfg-vk-ui|; /^TryExec=/d" "$LSFG_DESKTOP" || true
    done
    update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
    kbuildsycoca6 2>/dev/null || true
fi
rm -rf "$LSFG_TMP"

show_progress 8 $TOTAL_STEPS "$MSG_PHASE_2"

# ==========================================================
#  ETAP 3/4: OPTYMALIZACJA
# ==========================================================
show_progress 9 $TOTAL_STEPS "$MSG_PHASE_3"

restore_packagekit

KERNEL_ARGS=("mitigations=off" "split_lock_detect=off")
[[ $GPU_TYPE == *"nvidia"* ]] && KERNEL_ARGS+=("nvidia_drm.modeset=1")

LOADER_CONF="/boot/efi/loader/loader.conf"
if sudo test -f "$LOADER_CONF"; then
    if sudo grep -q "^#\?timeout" "$LOADER_CONF"; then
        sudo sed -i -E 's/^#?[[:space:]]*timeout[[:space:]].*/timeout 0/' "$LOADER_CONF" || true
    else
        echo "timeout 0" | sudo tee -a "$LOADER_CONF" > /dev/null
    fi
    if command -v bootctl >/dev/null 2>&1; then
        sudo bootctl set-timeout 0 || true
    fi
fi

if [[ -f /etc/kernel/cmdline ]]; then
    CMDLINE_CHANGED=0
    for arg in "${KERNEL_ARGS[@]}"; do
        if ! grep -qw "$arg" /etc/kernel/cmdline; then
            sudo sed -i "1s/\$/ $arg/" /etc/kernel/cmdline || true
            CMDLINE_CHANGED=1
        fi
    done
    if [[ "$CMDLINE_CHANGED" -eq 1 ]] && command -v sdbootutil >/dev/null 2>&1; then
        sudo sdbootutil update-all-entries || true
    fi
fi

if [[ -f /etc/default/grub ]] && command -v grub2-mkconfig >/dev/null 2>&1; then
    GRUB_CMDLINE_CURRENT="$(awk -F= '/^GRUB_CMDLINE_LINUX_DEFAULT=/{v=substr($0, index($0,"=")+1); gsub(/^["\047]|["\047]$/, "", v); last=v} END{print last}' /etc/default/grub 2>/dev/null || true)"
    GRUB_CMDLINE_NEW="$GRUB_CMDLINE_CURRENT"
    for arg in "${KERNEL_ARGS[@]}"; do
        if [[ " $GRUB_CMDLINE_NEW " != *" $arg "* ]]; then
            GRUB_CMDLINE_NEW="${GRUB_CMDLINE_NEW:+$GRUB_CMDLINE_NEW }${arg}"
        fi
    done
    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
        if [[ "$GRUB_CMDLINE_NEW" != "$GRUB_CMDLINE_CURRENT" ]]; then
            sudo sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"${GRUB_CMDLINE_NEW}\"|" /etc/default/grub || true
        fi
    else
        echo "GRUB_CMDLINE_LINUX_DEFAULT=\"${GRUB_CMDLINE_NEW}\"" | sudo tee -a /etc/default/grub > /dev/null || true
    fi
    if grep -q '^#\?GRUB_TIMEOUT=' /etc/default/grub; then
        sudo sed -i 's/^#\?GRUB_TIMEOUT=.*/GRUB_TIMEOUT=0/' /etc/default/grub || true
    else
        echo 'GRUB_TIMEOUT=0' | sudo tee -a /etc/default/grub > /dev/null || true
    fi
    sudo grub2-mkconfig -o /boot/grub2/grub.cfg 2>/dev/null || true
fi

show_progress 10 $TOTAL_STEPS "$MSG_PHASE_3"

DRACUT_CONF="/etc/dracut.conf.d/90-gpu.conf"
FORCE_DRIVERS=""
if [[ $GPU_TYPE == *"nvidia"* ]]; then
    FORCE_DRIVERS+=" nvidia nvidia_modeset nvidia_uvm nvidia_drm"
fi
if [[ $GPU_TYPE == *"amd"* ]]; then
    FORCE_DRIVERS+=" amdgpu"
fi
if [[ $GPU_TYPE == *"intel"* ]]; then
    FORCE_DRIVERS+=" i915"
fi

if [ -n "$FORCE_DRIVERS" ]; then
    echo "force_drivers+=\"${FORCE_DRIVERS} \"" | sudo tee "$DRACUT_CONF" > /dev/null
    sudo dracut --force || true
else
    sudo rm -f "$DRACUT_CONF"
fi

show_progress 11 $TOTAL_STEPS "$MSG_PHASE_3"

sudo systemctl enable --now fstrim.timer || true
if command -v cnf &>/dev/null; then
    sudo zypper --non-interactive refresh || true
    printf '[Unit]\nDescription=Refresh zypper metadata\nWants=network-online.target\nAfter=network-online.target\n\n[Service]\nType=oneshot\nExecStart=/usr/bin/zypper --non-interactive refresh\n' | sudo tee /etc/systemd/system/zypper-refresh.service >/dev/null || true
    printf '[Unit]\nDescription=Weekly zypper metadata refresh\n\n[Timer]\nOnCalendar=weekly\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n' | sudo tee /etc/systemd/system/zypper-refresh.timer >/dev/null || true
    sudo systemctl daemon-reload || true
    sudo systemctl enable --now zypper-refresh.timer || true
fi
sudo systemctl enable --now bluetooth || true
echo "options btusb enable_autosuspend=0" | sudo tee /etc/modprobe.d/btusb.conf > /dev/null

sudo tee /etc/systemd/zram-generator.conf >/dev/null <<'ZRAMEOF'
[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = zstd
swap-priority = 100
fs-type = swap
ZRAMEOF
sudo tee /etc/sysctl.d/99-zram.conf >/dev/null <<'SYSEOF'
vm.swappiness = 180
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.page-cluster = 0
SYSEOF
sudo sysctl --system >/dev/null 2>&1 || true
sudo systemctl daemon-reload || true
sudo systemctl start /dev/zram0 2>/dev/null || sudo systemctl restart systemd-zram-setup@zram0.service 2>/dev/null || true

for svc in libvirtd virtqemud; do
    if grep -q "$svc" <<< "$(systemctl list-unit-files "${svc}.service" 2>/dev/null)"; then
        sudo systemctl enable --now "${svc}.service" 2>/dev/null || true
        break
    fi
done

LIBVIRT_NET="192.168.122.0/24"
if ip -4 -o addr show 2>/dev/null | awk '$2 != "virbr0" && $4 ~ /^192\.168\.122\./ {found=1} END {exit !found}'; then
    LIBVIRT_NET="192.168.150.0/24"
fi

if ! sudo virsh net-info default &>/dev/null; then
    sudo virsh net-define /usr/share/libvirt/networks/default.xml 2>/dev/null || true
fi

if [[ "$LIBVIRT_NET" == "192.168.150.0/24" ]]; then
    LIBVIRT_NET_XML="$(mktemp)"
    LIBVIRT_NET_BAK="$(mktemp)"
    if sudo virsh net-dumpxml default --inactive 2>/dev/null > "$LIBVIRT_NET_XML" && grep -q '192\.168\.122\.' "$LIBVIRT_NET_XML"; then
        cp -f "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK"
        sed -i 's/192\.168\.122\./192.168.150./g' "$LIBVIRT_NET_XML" || true
        LIBVIRT_NET_RESTORE=1
        sudo virsh net-destroy default 2>/dev/null || true
        sudo virsh net-undefine default 2>/dev/null || true
        if ! sudo virsh net-define "$LIBVIRT_NET_XML"; then
            sudo virsh net-define "$LIBVIRT_NET_BAK" || true
        fi
        LIBVIRT_NET_RESTORE=0
    fi
    rm -f "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK"
fi

sudo virsh net-start default 2>/dev/null || true
sudo virsh net-autostart default 2>/dev/null || true

if command -v firewall-cmd &>/dev/null; then
    sudo systemctl enable --now firewalld 2>/dev/null || true
    sudo firewall-cmd --permanent --zone=libvirt --add-interface=virbr0 2>/dev/null || true
    sudo firewall-cmd --permanent --zone=trusted --add-source="$LIBVIRT_NET" 2>/dev/null || true
    if pkg_installed openssh-server || systemctl is-active --quiet sshd 2>/dev/null; then
        sudo firewall-cmd --permanent --add-service=ssh 2>/dev/null || true
    fi
    sudo firewall-cmd --reload 2>/dev/null || true
fi

if command -v dconf &>/dev/null; then
    dconf load /org/virt-manager/virt-manager/ <<'DCONFEOF' || true
[/]
manager-window-height=297
manager-window-width=478
xmleditor-enabled=true

[confirm]
delete-storage=false
forcepoweroff=false

[connections]
autoconnect=['qemu:///system']
uris=['qemu:///system']

[conns/qemu:system]
window-size=(800, 600)

[details]
show-toolbar=true

[new-vm]
cpu-default='host-passthrough'
firmware='uefi'
graphics-type='spice'
storage-format='raw'

[stats]
enable-disk-poll=true
enable-memory-poll=true
enable-net-poll=true

[vmlist-fields]
disk-usage=false
network-traffic=false
DCONFEOF
fi

sudo mkdir -p /etc/systemd/system.conf.d
printf '[Manager]\nDefaultTimeoutStopSec=3s\n' | sudo tee /etc/systemd/system.conf.d/10-timeouts.conf >/dev/null || true
if [ -f /etc/systemd/system.conf ]; then
    sudo sed -i 's/^DefaultTimeoutStartSec=3s$/#DefaultTimeoutStartSec=90s/' /etc/systemd/system.conf 2>/dev/null || true
fi
sudo systemctl disable NetworkManager-wait-online.service 2>/dev/null || true
sudo journalctl --vacuum-time=2d || true

for grp in libvirt kvm; do
    if getent group "$grp" &>/dev/null; then
        sudo usermod -aG "$grp" "$CURRENT_USER" 2>/dev/null || true
    fi
done

ZSH_BIN=$(command -v zsh || true)
if [[ -n "$ZSH_BIN" ]]; then
    sudo chsh -s "$ZSH_BIN" "$CURRENT_USER" || true
    if [[ ! -d "$HOME/.oh-my-zsh" ]]; then
        sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended || true
        [[ -d "$HOME/.oh-my-zsh" ]] || FAILED_PACKAGES+=("oh-my-zsh")
    fi

    P10K_DIR="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}/themes/powerlevel10k"
    if [[ ! -d "$P10K_DIR" ]]; then
        git clone --depth=1 https://github.com/romkatv/powerlevel10k.git "$P10K_DIR" || FAILED_PACKAGES+=("powerlevel10k")
    fi

    ZSH_CUSTOM_DIR="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}"
    AUTOSUGGESTIONS_DIR="$ZSH_CUSTOM_DIR/plugins/zsh-autosuggestions"
    if [[ ! -d "$AUTOSUGGESTIONS_DIR" ]]; then
        git clone --depth=1 https://github.com/zsh-users/zsh-autosuggestions.git "$AUTOSUGGESTIONS_DIR" || FAILED_PACKAGES+=("zsh-autosuggestions")
    fi
    SYNTAX_HIGHLIGHT_DIR="$ZSH_CUSTOM_DIR/plugins/zsh-syntax-highlighting"
    if [[ ! -d "$SYNTAX_HIGHLIGHT_DIR" ]]; then
        git clone --depth=1 https://github.com/zsh-users/zsh-syntax-highlighting.git "$SYNTAX_HIGHLIGHT_DIR" || FAILED_PACKAGES+=("zsh-syntax-highlighting")
    fi

    if [[ -f ~/.zshrc ]]; then
        sed -i 's|^ZSH_THEME=.*|ZSH_THEME="powerlevel10k/powerlevel10k"|' ~/.zshrc || true
        sed -i 's/^plugins=(.*/plugins=(git sudo systemd suse zsh-autosuggestions zsh-syntax-highlighting)/' ~/.zshrc || true

        SHELL_LOCALE="${LC_ALL:-${LC_MESSAGES:-${LANG:-en_US.UTF-8}}}"
        if command -v locale &>/dev/null; then
            AVAILABLE_LOCALES="$(locale -a 2>/dev/null || true)"
            if ! grep -qiF "$SHELL_LOCALE" <<< "$AVAILABLE_LOCALES" && ! grep -qiF "${SHELL_LOCALE//UTF-8/utf8}" <<< "$AVAILABLE_LOCALES"; then
                SHELL_LOCALE="en_US.UTF-8"
            fi
        fi
        if ! grep -q "^export LC_ALL=" ~/.zshrc; then
            {
                echo ""
                echo "export LC_ALL=${SHELL_LOCALE}"
                echo "export LC_MESSAGES=${SHELL_LOCALE}"
            } >> ~/.zshrc
        fi

        if ! grep -q "zsh_command_not_found" ~/.zshrc; then
            {
                echo ""
                echo "source /etc/zsh_command_not_found"
            } >> ~/.zshrc
        fi
    fi
fi

# =============================================================
#  ETAP 4/4: CZYSZCZENIE
# =============================================================
show_progress 12 $TOTAL_STEPS "$MSG_PHASE_4"
printf '\n\n' >&3 2>/dev/null || true

if [ "${#FAILED_PACKAGES[@]}" -gt 0 ]; then
    log_warn "Nie udało się zainstalować: ${FAILED_PACKAGES[*]}" "Failed to install: ${FAILED_PACKAGES[*]}"
fi

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    echo -e "${SUCCESS}[OK] KONFIGURACJA ZAKOŃCZONA SUKCESEM!${NC}" >&3 2>/dev/null || true
else
    echo -e "${SUCCESS}[OK] CONFIGURATION COMPLETED SUCCESSFULLY!${NC}" >&3 2>/dev/null || true
fi

# ==========================================================
#  RESTART SYSTEMU
# ==========================================================
if [[ "$SCRIPT_LANG" == "pl" ]]; then
    RESTART_PROMPT="Czy chcesz teraz zrestartować system? [T/N]: "
else
    RESTART_PROMPT="Do you want to restart the system now? [Y/N]: "
fi
echo -en "${INFO}==> ${RESTART_PROMPT}${NC}" >&3 2>/dev/null || true
RESTART_CHOICE=""
read -r RESTART_CHOICE < /dev/tty || RESTART_CHOICE=""
case "$RESTART_CHOICE" in
    [YyTt]*)
        DO_REBOOT=1
        ;;
esac
exit 0
