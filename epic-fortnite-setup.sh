#!/bin/bash
# Fortnite with the official Epic Games Launcher (AppImage) on openSUSE Tumbleweed with systemd-boot.
# Automates the community guide's steps; each step checks first, says what it will change and asks.
#
#   ./epic-fortnite-setup.sh status            what is already done
#   ./epic-fortnite-setup.sh all [APPIMAGE]    every step below, in order, with a pause between them
#   ./epic-fortnite-setup.sh libs              the libraries the launcher AppImage needs (libatomic1, libfuse2):
#                                              "error while loading shared libraries: libatomic.so.1"
#   ./epic-fortnite-setup.sh secureboot        Easy Anti-Cheat requires Secure Boot: check it, restart into the
#                                              firmware settings to turn it on
#   ./epic-fortnite-setup.sh certs             1. launcher chat: sudo zypper in ca-certificates-steamtricks
#   ./epic-fortnite-setup.sh launcher [APPIMAGE]  2. start the launcher with OPENSSL_CONF=/dev/null, so it lets
#                                              you install Fortnite, and add a menu entry that always starts it so
#                                              (without it the launcher can't update itself)
#   ./epic-fortnite-setup.sh menu [APPIMAGE]   only the menu entry (OPENSSL_CONF=/dev/null on every start)
#   ./epic-fortnite-setup.sh eac               3. "easy anti cheat installation failed with 2": SELinux permissive
#                                              while you start the game once, then enforcing again; then makes
#                                              a SELinux module of what it would have blocked, so once is enough
#   ./epic-fortnite-setup.sh params            4. the kernel parameters EAC looks for (systemd-boot), then reboot
#   ./epic-fortnite-setup.sh controller        5. controllers: set aside libxkbcommon.so.0 in Epic's GE-Proton
#                                              (Epic's packaging of GE-Proton, not specific to Tumbleweed)
#   ./epic-fortnite-setup.sh undo-params       remove the kernel parameters again (then reboot)
#   ./epic-fortnite-setup.sh undo-controller   put libxkbcommon.so.0 back
#   ./epic-fortnite-setup.sh undo-menu         remove the menu entry this script added
#   ./epic-fortnite-setup.sh undo-eac          remove the Easy Anti-Cheat SELinux module
#
# Not affiliated with Epic Games. Use at your own risk; read each step's warning.

set -euo pipefail

PARAMS_FILE=/etc/kernel/cmdline.d/90-epic-eac.conf
RUNTIME_DIR="$HOME/.local/share/com.epicgames.eglv2/compat/runtime"
LIB_REL="files/lib/x86_64-linux-gnu/libxkbcommon.so.0"
APPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
DESKTOP_FILE="$APPS_DIR/epic-games-launcher-openssl.desktop"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
die()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

confirm() {  # confirm QUESTION: yes only for y/yes
    local a
    read -r -p "$1 [y/N] " a
    [[ ${a,,} == y || ${a,,} == yes ]]
}

pause() { read -r -p "Press Enter to continue (Ctrl+C to stop here)... " _; }

# ------------------------------------------------------------------ checks

is_tumbleweed() { grep -qs '^ID="\?opensuse-tumbleweed' /etc/os-release; }

is_sdboot() {
    grep -qs '^LOADER_TYPE="systemd-boot"' /etc/sysconfig/bootloader && command -v sdbootutil >/dev/null
}

# SELinux's mode from the kernel itself (getenforce is in /usr/sbin, which isn't in a normal user's PATH on openSUSE)
selinux_mode() {
    if [ -r /sys/fs/selinux/enforce ]; then
        [ "$(cat /sys/fs/selinux/enforce)" = 1 ] && echo Enforcing || echo Permissive
    else
        echo Disabled
    fi
}
has_selinux() { [ "$(selinux_mode)" != Disabled ]; }

# Secure Boot (Easy Anti-Cheat requires it): on, off, or unknown (not a UEFI computer)
SB_VAR=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
secure_boot() {
    [ -r "$SB_VAR" ] || { echo unknown; return; }
    [ "$(od -An -t u1 "$SB_VAR" | awk '{print $NF}')" = 1 ] && echo on || echo off
}
boots_via_shim() {  # the firmware's first boot entry starts shim (signed by Microsoft): needed with Secure Boot on
    local efi; efi=$(command -v efibootmgr || echo /usr/sbin/efibootmgr)
    [ -x "$efi" ] || return 2
    local first; first=$("$efi" 2>/dev/null | sed -n 's/^BootOrder: \([0-9A-F]*\).*/\1/p')
    "$efi" -v 2>/dev/null | grep "^Boot$first" | grep -qi 'shim'
}

cpu_vendor() { grep -m1 '^vendor_id' /proc/cpuinfo | awk '{print $3}'; }

wanted_params() {  # the guide's parameters; the IOMMU one for this computer's CPU
    local iommu=intel_iommu=on
    [ "$(cpu_vendor)" = AuthenticAMD ] && iommu=amd_iommu=on
    echo "lockdown=integrity iommu.passthrough=0 $iommu sysctl.kernel.kexec_load_disabled=1"
}

MODINFO=$(command -v modinfo || echo /usr/sbin/modinfo)

gpus() {  # one line per graphics card: VENDOR|driver|name|pci (laptops can have two)
    local d pci vendor drv name
    for d in /sys/class/drm/card*; do
        [[ $(basename "$d") =~ ^card[0-9]+$ ]] || continue
        pci=$(basename "$(readlink -f "$d/device")")
        case "$(cat "$d/device/vendor" 2>/dev/null)" in
            0x10de) vendor=NVIDIA ;; 0x1002) vendor=AMD ;; 0x8086) vendor=Intel ;; *) vendor=Other ;;
        esac
        drv=$(basename "$(readlink "$d/device/driver" 2>/dev/null)" 2>/dev/null)
        name=""
        command -v lspci >/dev/null && name=$(lspci -s "$pci" 2>/dev/null | sed 's/^[^ ]* [^:]*: //; s/ (rev [0-9a-f]*)$//')
        echo "$vendor|${drv:-none}|${name:-$vendor graphics}|$pci"
    done | sort -u
}

gpu_verdict() {  # VENDOR DRIVER: whether lockdown=integrity (signed modules only) lets this driver load; 0 ok, 1 risk
    local drv=$2 signer taint
    case "$drv" in
        amdgpu|radeon|i915|xe|nouveau|virtio_gpu|vmwgfx|qxl|bochs-drm|bochs)
            echo "built into the kernel: loads with lockdown=integrity"; return 0 ;;
        nvidia)
            taint=$(cat /sys/module/nvidia/taint 2>/dev/null || true)
            signer=$("$MODINFO" -F signer nvidia 2>/dev/null || true)
            if [[ $taint == *E* ]] || [ -z "$signer" ]; then
                echo "the NVIDIA module is NOT signed: lockdown=integrity will stop it loading (no graphics driver after the reboot)"; return 1
            elif [[ $signer == *openSUSE* ]]; then
                echo "the NVIDIA module is signed by \"$signer\", a key the kernel trusts: it should load with lockdown=integrity"; return 0
            else
                echo "the NVIDIA module is signed by \"$signer\": it loads only if that key is enrolled (mokutil --list-enrolled)"; return 1
            fi ;;
        none) echo "no driver in use"; return 0 ;;
        *) echo "driver $drv: check that its module is signed before using lockdown=integrity"; return 1 ;;
    esac
}

lib_files() {  # Epic's GE-Proton copies of libxkbcommon.so.0 (any GE-Proton version)
    local f
    for f in "$RUNTIME_DIR"/GE-Proton*/"$LIB_REL"; do [ -e "$f" ] && echo "$f"; done
    return 0
}

# libraries the launcher AppImage needs from the system: library|package
APPIMAGE_LIBS="libatomic.so.1|libatomic1 libfuse.so.2|libfuse2"

missing_packages() {  # the packages whose library isn't installed
    local pair lib pkg have
    have=$(/sbin/ldconfig -p 2>/dev/null || true)      # read once (grep -q in a pipe can fail with pipefail)
    for pair in $APPIMAGE_LIBS; do
        lib=${pair%%|*}; pkg=${pair##*|}
        grep -qE "^[[:space:]]*${lib//./\\.} \(" <<< "$have" || echo "$pkg"
    done
    return 0
}

do_libs() {  # install what the AppImage needs ("error while loading shared libraries: libatomic.so.1")
    local missing; missing=$(missing_packages | tr '\n' ' ')
    if [ -z "${missing// /}" ]; then ok "the libraries the launcher needs are installed"; return 0; fi
    warn "The launcher needs libraries that aren't installed: install the packages ${missing% }"
    confirm "Install them now (needs your sudo password)?" || { info "skipped: the launcher won't start without them"; return 1; }
    # shellcheck disable=SC2086
    sudo zypper --non-interactive install $missing
    ok "installed"
}

find_appimage() {  # the launcher AppImage: the argument, or the usual places
    local f
    if [ -n "${1:-}" ]; then [ -f "$1" ] && { echo "$1"; return; }; die "No AppImage at $1"; fi
    for f in "$HOME"/Applications/EpicGamesLauncher*.AppImage "$HOME"/.local/opt/*/EpicGamesLauncher*.AppImage \
             "$HOME"/Downloads/EpicGamesLauncher*.AppImage "$HOME"/EpicGamesLauncher*.AppImage \
             "$PWD"/EpicGamesLauncher*.AppImage; do
        [ -f "$f" ] && { echo "$f"; return; }
    done
    return 1
}

# The launcher needs OPENSSL_CONF=/dev/null on every start, not only the first: without it, it can't update itself.
start_launcher() { chmod +x "$1"; OPENSSL_CONF=/dev/null "$1" || true; }

# other menu entries that start the launcher AppImage without OPENSSL_CONF (one file per line)
plain_menu_entries() {
    local f
    for f in "$APPS_DIR"/*.desktop; do
        [ -f "$f" ] && [ "$f" != "$DESKTOP_FILE" ] || continue
        grep -q '^Exec=.*EpicGamesLauncher[^/]*\.AppImage' "$f" && ! grep -q '^Exec=.*OPENSSL_CONF=' "$f" && echo "$f"
    done
    return 0
}
menu_ok() { [ -f "$DESKTOP_FILE" ] && [ -z "$(plain_menu_entries)" ]; }

# ------------------------------------------------------------------ steps

do_status() {
    bold "Status"
    is_tumbleweed && ok "openSUSE Tumbleweed" || warn "This isn't openSUSE Tumbleweed: the steps are written for it"
    is_sdboot && ok "Boot loader: systemd-boot" || warn "Boot loader isn't systemd-boot: step 4 (kernel parameters) won't work as written"
    local g vendor drv name pci
    while IFS='|' read -r vendor drv name pci; do
        [ -n "$vendor" ] || continue
        if gpu_verdict "$vendor" "$drv" >/dev/null; then ok "GPU ($vendor): $name, driver $drv"
        else warn "GPU ($vendor): $name, driver $drv"; fi
        info "   $(gpu_verdict "$vendor" "$drv" || true)"
    done < <(gpus)
    rpm -q ca-certificates-steamtricks >/dev/null 2>&1 && ok "1. ca-certificates-steamtricks installed" || info "1. ca-certificates-steamtricks not installed"
    find_appimage "" >/dev/null && ok "2. launcher AppImage found: $(find_appimage "")" || info "2. no launcher AppImage found (pass its path)"
    if [ -f "$DESKTOP_FILE" ]; then ok "   menu entry starts it with OPENSSL_CONF=/dev/null"; else info "   no menu entry that starts it with OPENSSL_CONF=/dev/null (run: $0 menu)"; fi
    local e; while IFS= read -r e; do [ -n "$e" ] && warn "   $e starts it without OPENSSL_CONF (run: $0 menu)"; done < <(plain_menu_entries)
    local miss; miss=$(missing_packages | tr '\n' ' ')
    [ -z "${miss// /}" ] && ok "   the libraries it needs are installed (libatomic1, libfuse2)" || warn "   missing packages it needs: ${miss% } (the launcher step installs them)"
    if has_selinux && eac_module_saved; then ok "3. SELinux is $(selinux_mode), with the $EAC_MODULE module for Easy Anti-Cheat"
    elif has_selinux; then info "3. SELinux is $(selinux_mode) (permissive only while EAC installs; then a module makes it last)"; else ok "3. no SELinux here: step 3 isn't needed"; fi
    case "$(secure_boot)" in
        on) ok "Secure Boot is on (Easy Anti-Cheat requires it)" ;;
        off) warn "Secure Boot is off: Easy Anti-Cheat requires it (run: $0 secureboot)" ;;
        *) warn "Secure Boot state unknown (not a UEFI computer?): Easy Anti-Cheat requires it" ;;
    esac
    if [ -f "$PARAMS_FILE" ]; then ok "4. kernel parameters file: $PARAMS_FILE ($(cat "$PARAMS_FILE"))"; else info "4. no kernel parameters file"; fi
    local p missing=""
    for p in $(wanted_params); do grep -qw -- "$p" /proc/cmdline || missing+=" $p"; done
    [ -z "$missing" ] && ok "   the running kernel has them all" || info "   the running kernel lacks:$missing"
    local libs; libs=$(lib_files)
    if [ -n "$libs" ]; then info "5. Epic's libxkbcommon.so.0 is in use (controllers may not work):"; echo "$libs" | sed 's/^/     /'
    elif ls "$RUNTIME_DIR"/GE-Proton*/"$LIB_REL".bak >/dev/null 2>&1; then ok "5. Epic's libxkbcommon.so.0 is set aside (controller fix done)"
    else info "5. no GE-Proton runtime yet (start Fortnite once from the launcher first)"; fi
}

do_certs() {
    bold "1. Launcher chat: certificates"
    if rpm -q ca-certificates-steamtricks >/dev/null 2>&1; then ok "already installed"; return; fi
    info "Installs ca-certificates-steamtricks (it links the certificate file under the name the launcher looks for)."
    confirm "Install it now (needs your sudo password)?" || { info "skipped"; return; }
    sudo zypper --non-interactive install ca-certificates-steamtricks
    ok "installed"
}

do_launcher() {
    bold "2. Start the launcher so it lets you install Fortnite"
    local app
    app=$(find_appimage "${1:-}") || die "Couldn't find EpicGamesLauncher*.AppImage in ~/Applications, ~/Downloads, ~ or here: pass its path"
    info "AppImage: $app"
    do_libs || return 0
    info "It starts with OPENSSL_CONF=/dev/null. Install Fortnite in it, then close the launcher to continue."
    if confirm "Start it now?"; then start_launcher "$app"; ok "launcher closed"; else info "skipped"; fi
    echo
    do_menu "$app"
}

do_menu() {  # a menu entry that always starts the launcher with OPENSSL_CONF=/dev/null
    bold "Menu entry: start the launcher with OPENSSL_CONF=/dev/null every time"
    local app
    app=$(find_appimage "${1:-}") || die "Couldn't find EpicGamesLauncher*.AppImage: pass its path"
    info "The launcher needs it on every start, not only the first: without it, it can't update itself."
    chmod +x "$app"
    local exec_path; exec_path=$(printf '%s' "$app" | sed 's/[\\"`$]/\\&/g')
    local want="Exec=env OPENSSL_CONF=/dev/null \"$exec_path\""
    if [ -f "$DESKTOP_FILE" ] && grep -qxF -- "$want" "$DESKTOP_FILE"; then ok "already there: $DESKTOP_FILE"
    else
        info "Adds $DESKTOP_FILE (\"Epic Games Launcher\" in the Games menu) for $app"
        if confirm "Add it?"; then
            mkdir -p "$APPS_DIR"
            printf '%s\n' "[Desktop Entry]" "Type=Application" "Name=Epic Games Launcher" \
                "Comment=Epic Games Launcher, started with OPENSSL_CONF=/dev/null" "$want" \
                "Icon=applications-games" "Terminal=false" "Categories=Game;" "StartupNotify=true" > "$DESKTOP_FILE"
            ok "added; start the launcher from the menu from now on"
        else info "skipped"; fi
    fi
    local e entries
    mapfile -t entries < <(plain_menu_entries)     # a list first: confirm reads the answer from the terminal
    for e in "${entries[@]}"; do
        warn "$e also starts the launcher, without OPENSSL_CONF:"; grep '^Exec=' "$e" | sed 's/^/    /'
        if confirm "Change it to start with OPENSSL_CONF=/dev/null (a copy is kept as $e.bak)?"; then
            cp -- "$e" "$e.bak"
            sed -i '/^Exec=/{/OPENSSL_CONF=/!s/^Exec=/Exec=env OPENSSL_CONF=\/dev\/null /}' "$e"
            ok "changed: $(grep '^Exec=' "$e")"
        fi
    done
    command -v update-desktop-database >/dev/null && update-desktop-database "$APPS_DIR" 2>/dev/null || true
}

do_undo_menu() {
    bold "Remove the menu entry this script added"
    if [ -f "$DESKTOP_FILE" ]; then mv -- "$DESKTOP_FILE" "$DESKTOP_FILE.removed"; ok "moved aside to $DESKTOP_FILE.removed"
    else info "nothing to remove"; fi
}

EAC_MODULE=epic_eac
EAC_KEEP="$HOME/.local/share/epic-fortnite-setup"
eac_module_saved() { [ -f "$EAC_KEEP/$EAC_MODULE.te" ]; }

# SELinux denials logged since epoch START by processes in the user's own domain (audit log and kernel log)
eac_denials() {
    local start=$1 dom; dom=$(id -Z 2>/dev/null | cut -d: -f3)
    { sudo ausearch --raw -m AVC,USER_AVC,SELINUX_ERR -ts today 2>/dev/null; sudo journalctl -k -b -o cat 2>/dev/null; } |
        grep 'avc: *denied' |
        awk -v s="$start" -v d="$dom" 'match($0, /audit\([0-9]+/) { t = substr($0, RSTART + 6, RLENGTH - 6) + 0
                                           if (t >= s && (d == "" || index($0, "scontext=") && $0 ~ ("scontext=[^ ]*:" d ":"))) print }' |
        sort -u
}

do_eac() {
    bold "3. Easy Anti-Cheat install (\"installation failed with 2\")"
    if ! has_selinux; then ok "No SELinux on this computer: nothing to do (the error has another cause if you see it)"; return; fi
    if eac_module_saved && sudo semodule -l 2>/dev/null | grep -qx "$EAC_MODULE"; then
        ok "the $EAC_MODULE SELinux module is installed: Fortnite should start with SELinux enforcing"
        info "If Easy Anti-Cheat fails again (after an update), run this step again: it adds what is new. Undo: $0 undo-eac"
        confirm "Run it again now?" || return 0
    fi
    if [ "$(selinux_mode)" != Enforcing ]; then info "SELinux is already $(selinux_mode): start Fortnite from the launcher."; return; fi
    warn "This sets SELinux to permissive (not enforcing) until you press Enter, and back to enforcing afterwards."
    info "While it is permissive, SELinux logs what it would have blocked; afterwards this step can turn exactly"
    info "that into a small SELinux module, so you don't need this step every time."
    confirm "Set SELinux to permissive while you start Fortnite once?" || { info "skipped"; return; }
    local start; start=$(date +%s)
    sudo setenforce 0
    trap 'sudo setenforce 1 && echo && echo "SELinux is enforcing again."' EXIT INT TERM
    ok "SELinux is permissive now"
    info "Start Fortnite from the launcher. When the game has loaded (past the anti-cheat), come back here."
    read -r -p "Press Enter to set SELinux back to enforcing... " _
    sudo setenforce 1
    trap - EXIT INT TERM
    ok "SELinux is enforcing again ($(selinux_mode))"
    echo
    eac_make_module "$start"
}

eac_make_module() {  # eac_make_module START: a module that allows what was denied since START
    bold "SELinux module for Easy Anti-Cheat"
    local need=()
    command -v audit2allow >/dev/null || need+=(policycoreutils-python-utils)
    command -v checkmodule >/dev/null || need+=(checkpolicy)
    if [ ${#need[@]} -gt 0 ]; then
        info "Making the module needs: ${need[*]}"
        confirm "Install them now (needs your sudo password)?" || { info "skipped: run this step again to make the module"; return 0; }
        sudo zypper --non-interactive install "${need[@]}"
    fi
    local denials; denials=$(eac_denials "$1")
    mkdir -p "$EAC_KEEP"
    if eac_module_saved; then    # keep what an earlier run allowed
        local old; old=$(cat "$EAC_KEEP/denials.log" 2>/dev/null || true)
        denials=$(printf '%s\n%s\n' "$old" "$denials" | grep . | sort -u)
    fi
    if [ -z "$denials" ]; then
        info "SELinux logged nothing it would have blocked for your programs while it was permissive."
        info "Then it isn't SELinux stopping Easy Anti-Cheat here, or the denial is hidden (\"dontaudit\"): to show those,"
        info "run 'sudo semodule -DB', run this step again, then 'sudo semodule -B' to hide them again."
        return 0
    fi
    local dir; dir=$(mktemp -d)
    printf '%s\n' "$denials" > "$dir/denials.log"
    ( cd "$dir" && audit2allow -i denials.log -M "$EAC_MODULE" >/dev/null ) || { warn "audit2allow couldn't make a module; the denials are in $dir/denials.log"; return 0; }
    info "It allows (from $(printf '%s\n' "$denials" | wc -l) logged denials):"
    grep -v '^\s*$' "$dir/$EAC_MODULE.te" | sed 's/^/    /'
    if grep -q '^allow .*\(self:process \(execmem\|execheap\|execstack\)\|:file execmod\)' "$dir/$EAC_MODULE.te"; then
        warn "Some of these let your programs run code from writable memory (execmem/execheap/execmod/execstack):"
        warn "that is what anti-cheat and Wine/Proton need, but it applies to all programs that run as you."
    fi
    if confirm "Install this module, so Fortnite starts with SELinux enforcing?"; then
        sudo semodule -i "$dir/$EAC_MODULE.pp"
        cp -- "$dir/$EAC_MODULE.te" "$dir/denials.log" "$EAC_KEEP"/
        ok "installed (kept in $EAC_KEEP); start Fortnite normally now. Undo: $0 undo-eac"
    else info "not installed; the module is in $dir"; fi
}

do_undo_eac() {
    bold "Remove the Easy Anti-Cheat SELinux module"
    if sudo semodule -l 2>/dev/null | grep -qx "$EAC_MODULE"; then
        sudo semodule -r "$EAC_MODULE"; ok "removed (Fortnite needs the eac step again)"
    else info "it isn't installed"; fi
    if eac_module_saved; then mv -- "$EAC_KEEP/$EAC_MODULE.te" "$EAC_KEEP/$EAC_MODULE.te.removed"; fi
}

do_params() {
    bold "4. Kernel parameters Easy Anti-Cheat looks for"
    is_sdboot || die "This step is for systemd-boot only (this computer's boot loader is different). Nothing was changed."
    local want; want=$(wanted_params)
    if [ -f "$PARAMS_FILE" ] && [ "$(cat "$PARAMS_FILE")" = "$want" ]; then
        ok "$PARAMS_FILE is already there"
    else
        info "Writes $PARAMS_FILE with:"
        info "  $want"
        info "and adds them to every boot entry (sdbootutil update-all-entries). They take effect after a reboot."
        warn "lockdown=integrity only lets the kernel load signed modules, and turns off hibernation."
        local vendor drv name pci risky=0
        while IFS='|' read -r vendor drv name pci; do
            [ -n "$vendor" ] || continue
            if gpu_verdict "$vendor" "$drv" >/dev/null; then ok "GPU ($vendor) $name: $(gpu_verdict "$vendor" "$drv")"
            else warn "GPU ($vendor) $name: $(gpu_verdict "$vendor" "$drv" || true)"; risky=1; fi
        done < <(gpus)
        if [ "$risky" = 1 ]; then
            warn "After the reboot the graphics driver may not load (black screen or low resolution)."
            warn "Fix the module signing first, or be ready to boot an older entry and run: $0 undo-params"
        fi
        command -v mokutil >/dev/null && info "Secure Boot: $(mokutil --sb-state 2>/dev/null | head -1)"
        [ "$(cpu_vendor)" = AuthenticAMD ] && warn "AMD CPU: amd_iommu=on is used instead of the guide's intel_iommu=on (untested with EAC)."
        warn "A boot failure is possible. To go back: pick an older entry or snapshot in the boot menu, then run: $0 undo-params"
        local a; read -r -p "Type YES to add the parameters: " a
        [ "$a" = YES ] || { info "skipped"; return; }
        sudo mkdir -p "$(dirname "$PARAMS_FILE")"
        printf '%s\n' "$want" | sudo tee "$PARAMS_FILE" >/dev/null
        ok "wrote $PARAMS_FILE"
    fi
    sudo sdbootutil update-all-entries
    ok "boot entries updated"
    info "Reboot, then run '$0 status' to check the running kernel has them, and '$0 controller' (step 5):"
    info "when everything is green, it offers to start the Epic Games Launcher."
    confirm "Reboot now?" && sudo systemctl reboot || info "Reboot when you're ready."
}

do_secureboot() {
    bold "Secure Boot (Easy Anti-Cheat requires it)"
    local sb; sb=$(secure_boot)
    if [ "$sb" = on ]; then ok "Secure Boot is on"; return; fi
    [ "$sb" = unknown ] && die "This computer doesn't report a Secure Boot state (is it booted in UEFI mode?)."
    warn "Secure Boot is off. The launcher says: \"does not meet 1 Easy Anti-Cheat requirement(s) ([SecureBoot])\"."
    local shim=0; boots_via_shim && shim=1 || true
    if [ "$shim" = 1 ]; then
        ok "The computer starts through shim (signed by Microsoft): it can boot with Secure Boot on"
    else
        warn "Couldn't confirm the computer starts through shim. With Secure Boot on, it may not boot:"
        warn "then turn Secure Boot off again in the same firmware menu."
    fi
    local vendor drv name pci
    while IFS='|' read -r vendor drv name pci; do
        [ -n "$vendor" ] || continue
        gpu_verdict "$vendor" "$drv" >/dev/null && ok "GPU ($vendor): its driver loads with Secure Boot" || warn "GPU ($vendor) $name: $(gpu_verdict "$vendor" "$drv" || true)"
    done < <(gpus)
    info "Secure Boot is switched on in the computer's firmware (BIOS/UEFI) settings, usually under Security or Boot:"
    info "  set Secure Boot to Enabled (keep the factory/standard keys), save and exit."
    info "This computer can restart straight into those settings."
    confirm "Restart into the firmware settings now?" && systemctl reboot --firmware-setup || info "Do it when you're ready: $0 secureboot"
}

do_undo_params() {
    bold "Remove the kernel parameters"
    [ -f "$PARAMS_FILE" ] || { ok "$PARAMS_FILE isn't there: nothing to remove"; return; }
    confirm "Remove $PARAMS_FILE and update the boot entries?" || { info "skipped"; return; }
    sudo rm -f -- "$PARAMS_FILE"
    is_sdboot && sudo sdbootutil update-all-entries
    ok "removed; reboot to boot without them"
}

all_green() {  # every check of status is a green check mark (prints what isn't, one per line)
    local vendor drv name pci p
    is_tumbleweed || echo "not openSUSE Tumbleweed"
    is_sdboot || echo "boot loader isn't systemd-boot"
    while IFS='|' read -r vendor drv name pci; do
        [ -n "$vendor" ] && ! gpu_verdict "$vendor" "$drv" >/dev/null && echo "GPU driver $drv may not load with lockdown=integrity"
    done < <(gpus)
    rpm -q ca-certificates-steamtricks >/dev/null 2>&1 || echo "ca-certificates-steamtricks isn't installed (step 1)"
    find_appimage "" >/dev/null || echo "no launcher AppImage found"
    menu_ok || echo "no menu entry that starts the launcher with OPENSSL_CONF=/dev/null (menu)"
    [ -z "$(missing_packages)" ] || echo "libraries the launcher needs are missing (libs)"
    [ "$(secure_boot)" = on ] || echo "Secure Boot is off: Easy Anti-Cheat requires it (secureboot)"
    for p in $(wanted_params); do grep -qw -- "$p" /proc/cmdline || { echo "the running kernel lacks $p (step 4, then reboot)"; break; }; done
    [ -z "$(lib_files)" ] && ls "$RUNTIME_DIR"/GE-Proton*/"$LIB_REL".bak >/dev/null 2>&1 || echo "the controller fix isn't done (step 5)"
    return 0
}

offer_launcher() {  # everything is set up: start the launcher to install or play Fortnite
    local left; left=$(all_green)
    if [ -n "$left" ]; then
        info "Not everything is green yet:"; echo "$left" | sed 's/^/    - /'
        return 0
    fi
    ok "Everything is set up: all checks are green."
    local app; app=$(find_appimage "") || return 0
    confirm "Start the Epic Games Launcher now, to install or play Fortnite?" || return 0
    info "Starting $app with OPENSSL_CONF=/dev/null (close it when you're done)."
    start_launcher "$app"
}

do_controller() {
    bold "5. Controllers: use the system's libxkbcommon instead of Epic's"
    local libs; libs=$(lib_files)
    if [ -z "$libs" ]; then
        if ls "$RUNTIME_DIR"/GE-Proton*/"$LIB_REL".bak >/dev/null 2>&1; then ok "already done"; offer_launcher
        else info "No GE-Proton runtime in $RUNTIME_DIR yet: start Fortnite once from the launcher, then run this step."; fi
        return
    fi
    info "Renames (to .bak):"; echo "$libs" | sed 's/^/    /'
    warn "When Epic updates GE-Proton, the library comes back: run this step again then."
    confirm "Rename it now?" || { info "skipped"; return; }
    local f
    while IFS= read -r f; do mv -- "$f" "$f.bak"; ok "set aside $f"; done <<< "$libs"
    offer_launcher
}

do_undo_controller() {
    bold "Put Epic's libxkbcommon.so.0 back"
    local f n=0
    for f in "$RUNTIME_DIR"/GE-Proton*/"$LIB_REL".bak; do
        [ -e "$f" ] || continue
        if [ -e "${f%.bak}" ]; then warn "${f%.bak} is there already; leaving $f"; continue; fi
        mv -- "$f" "${f%.bak}"; ok "restored ${f%.bak}"; n=$((n + 1))
    done
    [ "$n" -gt 0 ] || info "nothing to restore"
}

do_all() {
    is_tumbleweed || warn "This isn't openSUSE Tumbleweed: the steps are written for it."
    do_status; echo; pause
    do_libs || true; echo; pause
    do_certs; echo; pause
    do_launcher "${1:-}"; echo; pause
    do_eac; echo; pause
    do_controller; echo; pause
    [ "$(secure_boot)" = on ] || { do_secureboot; echo; pause; }
    do_params            # last: it offers to reboot
}

[ "$(id -u)" -ne 0 ] || die "Run it as yourself, not as root: it asks for sudo where it needs it."
case "${1:-}" in
    status) do_status ;;
    libs) do_libs ;;
    secureboot) do_secureboot ;;
    certs) do_certs ;;
    launcher) do_launcher "${2:-}" ;;
    menu) do_menu "${2:-}" ;;
    eac) do_eac ;;
    params) do_params ;;
    controller) do_controller ;;
    undo-params) do_undo_params ;;
    undo-controller) do_undo_controller ;;
    undo-menu) do_undo_menu ;;
    undo-eac) do_undo_eac ;;
    all) do_all "${2:-}" ;;
    *) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
