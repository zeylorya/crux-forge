# shellcheck source=./scripts/protection.sh
source "$GENTOO_INSTALL_REPO_DIR/scripts/protection.sh" || exit 1


################################################
# Functions
#
# CRUX notes: the base system is a set of prebuilt packages on the CRUX ISO ("core"); everything
# else is built from source by the ports system (prt-get / pkgmk). There is no systemd (services
# are listed in /etc/rc.conf), no distribution kernel, and no official KDE/GNOME/Wayland ports:
# those come from third-party port collections that this installer enables. The steps follow the
# CRUX handbook (https://crux.nu/Main/Handbook3-8). Optional steps never abort the install.

function install_stage3() {
	prepare_installation_environment
	apply_disk_configuration
	download_stage3
	extract_stage3
	mount_extra_mounts
	download_kernel_source
}

# ---- kernel source (downloaded from the live system, shared with the chroot via $TMP_DIR) ----

function download_kernel_source() {
	cd "$TMP_DIR" \
		|| die "Could not cd into '$TMP_DIR'"

	local version="" url=""
	einfo "Looking up the Linux kernel (${KERNEL_VERSION:-latest $KERNEL_CHANNEL})"
	local info
	info="$(download_stdout "https://www.kernel.org/releases.json" 2>/dev/null \
		| python3 -c '
import json, sys
want_version, channel = sys.argv[1], sys.argv[2]
d = json.load(sys.stdin)
rel = d["releases"]
pick = None
if want_version:
    for r in rel:
        if r["version"] == want_version:
            pick = r
            break
elif channel == "stable":
    for r in rel:
        if r["version"] == d["latest_stable"]["version"]:
            pick = r
            break
else:
    for r in rel:
        if r["moniker"] == channel:
            pick = r
            break
if pick:
    print(pick["version"], pick["source"])
' "$KERNEL_VERSION" "$KERNEL_CHANNEL" 2>/dev/null)" || info=""
	if [[ -z $info && -n $KERNEL_VERSION ]]; then
		# Older releases are no longer in releases.json: use the cdn layout directly.
		info="$KERNEL_VERSION https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_VERSION%%.*}.x/linux-${KERNEL_VERSION}.tar.xz"
	fi
	read -r version url <<< "$info"
	[[ $version =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-rc[0-9]+)?$ && $url == https://* ]] \
		|| die "Could not determine the kernel version/URL from kernel.org (channel '$KERNEL_CHANNEL', version '${KERNEL_VERSION:-auto}')"

	# Only the xz tarball is verified here: tarballs under /pub/linux/kernel come with a sums file.
	url="${url%.tar.*}.tar.xz"
	local tarball="linux-${version}.tar.xz"
	if [[ ! -e "$tarball.verified" ]]; then
		einfo "Downloading Linux $version"
		download "$url" "$tarball" \
			|| die "Could not download '$url'"
		local sums="${url%/*}/sha256sums.asc" expected actual
		if download "$sums" "kernel-sha256sums.asc"; then
			expected="$(awk -v f="$tarball" '$2 == f { print $1; exit }' "kernel-sha256sums.asc")"
			[[ $expected =~ ^[0-9a-f]{64}$ ]] \
				|| die "No sha256 checksum for '$tarball' in the kernel checksum list"
			actual="$(sha256sum "$tarball" | awk '{print $1}')"
			[[ $expected == "$actual" ]] \
				|| die "Checksum mismatch for '$tarball'!"
		else
			ewarn "No checksum list for this kernel (release candidate?): the tarball was NOT verified."
		fi
		touch_or_die 0644 "$tarball.verified"
	fi

	echo "$version" > "$TMP_DIR/kernel-version" \
		|| die "Could not write kernel-version"

	# Pass the live system's kernel configuration and loaded modules to the chroot.
	rm -f "$TMP_DIR/live-kernel-config" "$TMP_DIR/live-lsmod"
	if [[ -r /proc/config.gz ]] || { modprobe configs &>/dev/null && [[ -r /proc/config.gz ]]; }; then
		zcat /proc/config.gz > "$TMP_DIR/live-kernel-config" || rm -f "$TMP_DIR/live-kernel-config"
	fi
	{ echo "Module Size Used by"; cat /proc/modules; } > "$TMP_DIR/live-lsmod" 2>/dev/null \
		|| rm -f "$TMP_DIR/live-lsmod"
}

# ---- ports helpers ------------------------------------------------------

# "-j<jobs>" from cores and RAM (about 2 GiB per job)
function calculate_makeopts() {
	local cores mem_kb jobs
	cores="$(nproc)" || cores=1
	mem_kb="$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)" || mem_kb=0
	jobs=$((mem_kb / 1024 / 1024 / 2))
	[[ $jobs -gt $cores ]] && jobs=$cores
	[[ $jobs -lt 1 ]] && jobs=1
	echo "-j$jobs"
}

# $1: port name. Succeeds if the package is installed.
function crux_installed() {
	pkginfo -i 2>/dev/null | awk '{print $1}' | grep -qx -- "$1"
}

# Installs every *.pkg.tar.* of $1 (a directory) that is not installed yet, or all of them with -f.
function crux_add_package() {
	pkgadd -f "$1"
}

# Makes sure a port is installed. Order: already installed, prebuilt package from the ISO,
# then build it with prt-get (together with its dependencies).
# $1: port name   Returns 1 (and warns) if it could not be installed.
function ensure_port() {
	local name="$1" pkg
	crux_installed "$name" && return 0
	pkg="$(find /var/cache/forge -type f -name "${name}#*.pkg.tar*" -print -quit 2>/dev/null)"
	if [[ -n $pkg ]] && pkgadd -f "$pkg"; then
		return 0
	fi
	einfo "Building $name (and its dependencies) from source"
	if prt-get depinst --margs="-if" --install-scripts "$name" && crux_installed "$name"; then
		return 0
	fi
	ewarn "Could not install '$name'. Try again after the first boot with:  prt-get depinst $name"
	return 1
}

# Like ensure_port for several ports; returns 1 if any failed.
function ensure_ports() {
	local rc=0 p
	for p in "$@"; do
		ensure_port "$p" || rc=1
	done
	return $rc
}

# Writes /etc/ports/<name>.{rsync,httpup} for a port collection and adds it to /etc/prt-get.conf.
# $1: name   $2: "rsync <host> <collection path>" or "httpup <url>"
# $3: "first" to search this collection before the official ones.
PORTS_ENABLED=()
function enable_port_collection() {
	local name="$1" kind="${2%% *}" rest="${2#* }" where="${3:-last}"
	[[ " ${PORTS_ENABLED[*]} " == *" $name "* ]] && return 0
	mkdir_or_die 0755 /etc/ports
	rm -f "/etc/ports/$name.rsync.inactive" "/etc/ports/$name.httpup.inactive"
	case "$kind" in
		rsync)
			local host="${rest%% *}" collection="${rest#* }"
			printf '# Added by CRUX Forge\nhost=%s\ncollection=%s\ndestination=/usr/ports/%s\n' \
				"$host" "$collection" "$name" > "/etc/ports/$name.rsync"
			;;
		httpup)
			printf '# Added by CRUX Forge\nROOT_DIR=/usr/ports/%s\nURL=%s\n' \
				"$name" "$rest" > "/etc/ports/$name.httpup"
			;;
	esac
	mkdir_or_die 0755 "/usr/ports/$name"
	touch /etc/prt-get.conf
	if [[ $where == "first" ]]; then
		sed -i "0,/^prtdir /s||prtdir /usr/ports/$name\nprtdir |" /etc/prt-get.conf
		grep -q "^prtdir /usr/ports/$name\$" /etc/prt-get.conf \
			|| echo "prtdir /usr/ports/$name" >> /etc/prt-get.conf
	else
		grep -q "^prtdir /usr/ports/$name\$" /etc/prt-get.conf \
			|| echo "prtdir /usr/ports/$name" >> /etc/prt-get.conf
	fi
	PORTS_ENABLED+=("$name")
}

# The third-party collections needed for the chosen features.
function needs_third_party_ports() {
	[[ $THIRD_PARTY_PORTS == "true" ]] || return 1
	[[ $DESKTOP != "none" || $WINDOW_MANAGER != "none" || $DISPLAY_MANAGER != "none" \
		|| $AUDIO_SERVER != "none" || $NETWORK_BACKEND == "networkmanager" \
		|| $BROWSER =~ ^(librewolf|chromium)$ || $BROWSER_BUILD == "source" ]]
}

function configure_ports() {
	einfo "Configuring the ports system"
	local r="$CRUX_RELEASE"

	# The official collections. Existing sync files from the base system are kept.
	local c
	for c in core opt xorg; do
		if [[ ! -e /etc/ports/$c.rsync && ! -e /etc/ports/$c.httpup && ! -e /etc/ports/$c.git ]]; then
			enable_port_collection "$c" "rsync crux.nu ports/crux-$r/$c/"
		fi
	done
	for c in core opt xorg; do
		grep -q "^prtdir /usr/ports/$c\$" /etc/prt-get.conf 2>/dev/null \
			|| echo "prtdir /usr/ports/$c" >> /etc/prt-get.conf
	done

	{
		echo ""
		echo "# Added by CRUX Forge"
		echo "export MAKEFLAGS=\"$(calculate_makeopts)\""
	} >> /etc/pkgmk.conf \
		|| die "Could not write /etc/pkgmk.conf"

	if needs_third_party_ports; then
		einfo "Enabling third-party port collections (unsupported by the CRUX team)"
		enable_port_collection contrib "rsync crux.nu ports/crux-$r/contrib/"
		enable_port_collection elogind "httpup https://codeberg.org/jlngn/elogind/raw/branch/$r" first
		[[ $DESKTOP == "plasma" ]] \
			&& enable_port_collection kde-plasma-6 "rsync crux.nu ports/kde-plasma-6/$r/"
		[[ $DESKTOP == "xfce" ]] \
			&& enable_port_collection xfce4 "httpup https://codeberg.org/jlngn/xfce4/raw/branch/$r"
		[[ $WINDOW_MANAGER == "hyprland" || $WINDOW_MANAGER == "river" ]] \
			&& enable_port_collection poq "httpup https://raw.github.com/justinbloomfield/crux-ports/master/"
		[[ $BROWSER == "librewolf" ]] \
			&& enable_port_collection pitillo "rsync vjml.es ports/pitillo/"
		[[ $BROWSER == "chromium" || $DISPLAY_MANAGER == "sddm" ]] \
			&& enable_port_collection alan "httpup https://www.mizrahi.com.ve/crux/ports/"
	fi

	einfo "Syncing the ports tree"
	try ports -u
}

# ---- base system --------------------------------------------------------

# Records the unpacked core packages in the package database (and runs their post-install scripts).
function bootstrap_package_db() {
	einfo "Registering the core packages (pkgadd)"
	ldconfig 2>/dev/null
	local pkg failed=0 count=0
	for pkg in /var/cache/forge/*/*.pkg.tar*; do
		# Only the core set was unpacked; optional packages are installed on demand by ensure_port.
		[[ $pkg == /var/cache/forge/core/* ]] || continue
		if pkgadd -f "$pkg" >/dev/null 2>&1; then
			((count++))
		else
			((failed++))
			ewarn "pkgadd failed for ${pkg##*/}"
		fi
	done
	einfo "Registered $count packages ($failed failed)"
	command -v pkginfo &>/dev/null \
		|| die "pkginfo is missing: the base system was not unpacked correctly."
}

function configure_base_system() {
	einfo "Configuring /etc/rc.conf"
	[[ -e /etc/rc.conf ]] || touch /etc/rc.conf
	set_rc_conf HOSTNAME "$HOSTNAME"
	set_rc_conf TIMEZONE "$TIMEZONE"
	set_rc_conf KEYMAP "$KEYMAP"
	# The installer provides its own network script (forge-net) instead of the stock one.
	if ! grep -qE '^SERVICES=\(' /etc/rc.conf; then
		echo "SERVICES=(lo crond)" >> /etc/rc.conf
	fi
	sed -i -E '/^SERVICES=\(/ s/(^|[( ])net([) ])/\1\2/' /etc/rc.conf

	cat > /etc/hosts <<EOF
127.0.0.1    localhost.localdomain    localhost
::1          localhost
127.0.1.1    $HOSTNAME.localdomain    $HOSTNAME
EOF

	einfo "Generating locales"
	: > /etc/locale.gen
	local line name charset
	while IFS= read -r line; do
		[[ -z $line ]] && continue
		read -r name charset <<< "$line"
		echo "${name} ${charset:-UTF-8}" >> /etc/locale.gen
	done <<< "${LOCALES//;/$'\n'}"
	if [[ -x /usr/sbin/locale-gen ]]; then
		try /usr/sbin/locale-gen
	else
		ewarn "/usr/sbin/locale-gen not found: locales were not generated."
	fi
	mkdir_or_die 0755 /etc/profile.d
	printf 'export LANG=%s\n' "$LOCALE" > /etc/profile.d/locale.sh \
		|| die "Could not write /etc/profile.d/locale.sh"
	chmod 644 /etc/profile.d/locale.sh

	einfo "Selecting timezone"
	ln -sfn "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime \
		|| die "Could not change /etc/localtime link"
}

# ---- kernel -------------------------------------------------------------

function kernel_build_prerequisites() {
	local tool
	for tool in bc flex bison; do
		command -v "$tool" &>/dev/null && continue
		einfo "Installing $tool (needed to build the kernel)"
		ensure_port "$tool"
	done
	if [[ -z $(find /usr -name libelf.h -print -quit 2>/dev/null) ]]; then
		einfo "Installing elfutils (needed to build the kernel)"
		ensure_port elfutils
	fi
	if [[ $KERNEL_SCHED_EXT == "true" ]] && ! command -v pahole &>/dev/null; then
		einfo "Installing pahole (needed for sched_ext)"
		ensure_port pahole
	fi
}

# True if this kernel version knows the Kconfig symbol.
function kconfig_symbol_exists() {
	grep -rqsE "^(menu)?config $1\$" --include='Kconfig*' . 2>/dev/null
}

# Applies the options the installed system needs in every case: filesystems and storage drivers are
# built in so the root can be mounted even before the initramfs has loaded modules.
function kernel_force_options() {
	local cfg="./scripts/config" opt
	for opt in \
		EXT4_FS BTRFS_FS VFAT_FS FAT_FS MSDOS_FS NLS_CODEPAGE_437 NLS_ISO8859_1 NLS_UTF8 \
		DEVTMPFS DEVTMPFS_MOUNT TMPFS TMPFS_POSIX_ACL TMPFS_XATTR \
		BLK_DEV_NVME SCSI BLK_DEV_SD ATA SATA_AHCI VIRTIO_BLK VIRTIO_PCI \
		EFI EFI_STUB EFIVAR_FS BLK_DEV_DM DM_CRYPT CRYPTO_XTS CRYPTO_AES \
		INOTIFY_USER SIGNALFD TIMERFD EPOLL FHANDLE UNIX NET AUTOFS_FS \
		BINFMT_ELF BINFMT_SCRIPT PROC_FS SYSFS UNIX98_PTYS; do
		kconfig_symbol_exists "$opt" && "$cfg" --enable "$opt"
	done
	for opt in MODULE_SIG MODULE_COMPRESS SYSTEM_TRUSTED_KEYRING SYSTEM_REVOCATION_LIST; do
		"$cfg" --disable "$opt"
	done
	"$cfg" --set-str SYSTEM_TRUSTED_KEYS ""
	"$cfg" --set-str SYSTEM_REVOCATION_KEYS ""
}

# Preemption model, timer frequency, scheduler, CPU optimisation and drivers (KERNEL_TUNING=true).
# Symbols that do not exist in this kernel version are skipped.
function kernel_tune_options() {
	local cfg="./scripts/config" opt

	for opt in USB_XHCI_HCD USB_STORAGE HID_GENERIC USB_HID I2C_HID_ACPI SND_HDA_INTEL \
			SND_USB_AUDIO BT BT_HCIBTUSB CFG80211 MAC80211 DRM DRM_SIMPLEDRM THERMAL CPU_FREQ ZRAM ZSWAP \
			DRM_AMDGPU DRM_I915 DRM_XE DRM_NOUVEAU INPUT_JOYDEV JOYSTICK_XPAD; do
		kconfig_symbol_exists "$opt" && "$cfg" --module "$opt"
	done
	for opt in CPU_FREQ_GOV_SCHEDUTIL X86_AMD_PSTATE X86_INTEL_PSTATE; do
		kconfig_symbol_exists "$opt" && "$cfg" --enable "$opt"
	done

	local want
	case "$KERNEL_PREEMPT" in
		full|dynamic) want=PREEMPT ;;
		lazy)         want=PREEMPT_LAZY ;;
		voluntary)    want=PREEMPT_VOLUNTARY ;;
		none)         want=PREEMPT_NONE ;;
	esac
	if [[ $want == PREEMPT_LAZY ]] && ! kconfig_symbol_exists PREEMPT_LAZY; then
		ewarn "This kernel has no PREEMPT_LAZY (needs 6.13+), using full preemption instead"
		want=PREEMPT
	fi
	for opt in PREEMPT_NONE PREEMPT_VOLUNTARY PREEMPT PREEMPT_LAZY; do
		kconfig_symbol_exists "$opt" && "$cfg" --disable "$opt"
	done
	"$cfg" --enable "$want"
	if [[ $KERNEL_PREEMPT == "dynamic" ]] && kconfig_symbol_exists PREEMPT_DYNAMIC; then
		"$cfg" --enable PREEMPT_DYNAMIC
	fi

	for opt in HZ_100 HZ_250 HZ_300 HZ_1000; do "$cfg" --disable "$opt"; done
	"$cfg" --enable "HZ_$KERNEL_HZ"
	"$cfg" --set-val HZ "$KERNEL_HZ"
	"$cfg" --enable NO_HZ_IDLE --enable HIGH_RES_TIMERS
	"$cfg" --enable SCHED_AUTOGROUP --enable FAIR_GROUP_SCHED --enable CGROUP_SCHED

	if [[ $KERNEL_SCHED_EXT == "true" ]]; then
		if kconfig_symbol_exists SCHED_CLASS_EXT; then
			"$cfg" --enable BPF --enable BPF_SYSCALL --enable BPF_JIT \
				--enable DEBUG_INFO_BTF --enable DEBUG_INFO_BTF_MODULES \
				--disable DEBUG_INFO_NONE --enable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT \
				--enable SCHED_CLASS_EXT
		else
			ewarn "This kernel has no sched_ext (needs 6.12+), skipping"
		fi
	else
		"$cfg" --disable DEBUG_INFO_BTF --disable DEBUG_INFO_BTF_MODULES
	fi

	case "$KERNEL_CPU_OPT" in
		native)
			if kconfig_symbol_exists X86_NATIVE_CPU; then
				"$cfg" --enable X86_NATIVE_CPU
			else
				KERNEL_KCFLAGS="-march=native -O2"
			fi
			;;
		x86-64-v3) KERNEL_KCFLAGS="-march=x86-64-v3 -O2" ;;
		generic) ;;
	esac
}

# Sets KERNEL_RELEASE (e.g. 6.12.23) and builds + installs the kernel into /boot.
function install_kernel() {
	local version
	version="$(<"$TMP_DIR/kernel-version")" \
		|| die "Missing $TMP_DIR/kernel-version"

	kernel_build_prerequisites

	einfo "Unpacking Linux $version"
	mkdir_or_die 0755 /usr/src
	tar -xf "$TMP_DIR/linux-$version.tar.xz" -C /usr/src \
		|| die "Could not unpack the kernel source"
	ln -sfn "linux-$version" /usr/src/linux
	cd "/usr/src/linux-$version" \
		|| die "Could not enter the kernel source directory"

	einfo "Configuring the kernel"
	if [[ -s $TMP_DIR/live-kernel-config ]]; then
		cp "$TMP_DIR/live-kernel-config" .config \
			|| die "Could not copy the live kernel config"
		try make olddefconfig
		if [[ $KERNEL_CONFIG == "live" && -s $TMP_DIR/live-lsmod ]]; then
			einfo "Trimming the kernel config to the hardware of this machine (localmodconfig)"
			yes "" | make LSMOD="$TMP_DIR/live-lsmod" localmodconfig \
				|| ewarn "localmodconfig failed; keeping the full live configuration (slower build)."
		fi
	else
		ewarn "No kernel config available from the live system; using the generic x86_64 defconfig."
		try make defconfig
	fi
	KERNEL_KCFLAGS=""
	kernel_force_options
	[[ $KERNEL_TUNING == "true" ]] && kernel_tune_options
	try make olddefconfig

	einfo "Building the kernel with $(nproc) jobs (this takes a while)"
	make -j"$(nproc)" KCFLAGS="$KERNEL_KCFLAGS" \
		|| die "The kernel build failed. Nothing can boot without it, so the install stops here (re-run ./install --chroot to fix it by hand)."
	try make modules_install

	KERNEL_RELEASE="$(make -s kernelrelease)" \
		|| die "Could not determine the kernel release"
	[[ -n $KERNEL_RELEASE ]] \
		|| die "Empty kernel release"

	einfo "Installing kernel $KERNEL_RELEASE into /boot"
	cp arch/x86/boot/bzImage "/boot/vmlinuz-$KERNEL_RELEASE" \
		|| die "Could not copy the kernel image to /boot"
	cp System.map "/boot/System.map-$KERNEL_RELEASE" \
		|| ewarn "Could not copy System.map"
	cp .config "/boot/config-$KERNEL_RELEASE" \
		|| ewarn "Could not copy the kernel config"
	cd / || die "Could not cd to /"
	export KERNEL_RELEASE
}

function install_firmware() {
	einfo "Installing linux-firmware"
	ensure_port linux-firmware
}

# Sets HAVE_INITRAMFS=true if /boot/initramfs-$KERNEL_RELEASE.img exists afterwards.
function install_initramfs() {
	HAVE_INITRAMFS=false
	einfo "Installing dracut and generating the initramfs"
	local deps=(dracut)
	[[ $USED_LUKS == "true" ]] && deps+=(cryptsetup)
	[[ $USED_BTRFS == "true" ]] && deps+=(btrfs-progs)
	if ! ensure_ports "${deps[@]}"; then
		[[ $USED_LUKS == "true" ]] \
			&& die "An encrypted root cannot boot without dracut and cryptsetup."
		return 0
	fi
	local args=(--force --kver "$KERNEL_RELEASE")
	[[ $USED_LUKS == "true" ]] && args+=(--add crypt)
	if dracut "${args[@]}" "/boot/initramfs-$KERNEL_RELEASE.img"; then
		HAVE_INITRAMFS=true
	else
		[[ $USED_LUKS == "true" ]] \
			&& die "dracut failed, and an encrypted root cannot boot without an initramfs."
		ewarn "dracut failed; the system will boot without an initramfs (root is found by PARTUUID)."
	fi
	export HAVE_INITRAMFS
}

# ---- boot loader --------------------------------------------------------

# Kernel command line. Without an initramfs the kernel cannot resolve UUID=, so PARTUUID is used.
function get_cmdline() {
	local cmdline=("rw")
	local root_uuid
	root_uuid="$(get_blkid_uuid_for_id "$DISK_ID_ROOT")"
	if [[ ${HAVE_INITRAMFS:-false} == "true" ]]; then
		cmdline+=("root=UUID=$root_uuid" "rd.vconsole.keymap=$KEYMAP_INITRAMFS")
		cmdline+=("${DISK_DRACUT_CMDLINE[@]}")
	else
		local dev partuuid=""
		dev="$(blkid -U "$root_uuid" 2>/dev/null)" || dev=""
		[[ -n $dev ]] && partuuid="$(blkid -s PARTUUID -o value "$dev" 2>/dev/null)"
		[[ -n $partuuid ]] \
			|| die "No initramfs and no PARTUUID for the root partition: the system could not find its root filesystem."
		cmdline+=("root=PARTUUID=$partuuid")
	fi
	echo -n "${cmdline[*]}"
}

function install_bootloader_grub() {
	einfo "Installing GRUB"
	ensure_ports grub2-efi efibootmgr dosfstools \
		|| ewarn "Some boot loader packages could not be installed."
	command -v grub-install &>/dev/null \
		|| die "grub-install is missing: no boot loader could be installed. Fix it with ./install --chroot."
	local esp_uuid
	esp_uuid="$(get_blkid_uuid_for_id "$DISK_ID_EFI")"

	try grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=CRUX
	# Some firmwares ignore the boot entry and only look at the removable-media path.
	try grub-install --target=x86_64-efi --efi-directory=/boot --removable

	mkdir_or_die 0755 /boot/grub
	{
		echo "set timeout=5"
		echo "set default=0"
		echo ""
		echo "insmod part_gpt"
		echo "insmod fat"
		echo "menuentry \"CRUX\" {"
		echo "	search --no-floppy --fs-uuid --set=root $esp_uuid"
		echo "	linux /vmlinuz-$KERNEL_RELEASE $(get_cmdline)"
		[[ ${HAVE_INITRAMFS:-false} == "true" ]] && echo "	initrd /initramfs-$KERNEL_RELEASE.img"
		echo "}"
	} > /boot/grub/grub.cfg \
		|| die "Could not write /boot/grub/grub.cfg"
}

# Boots the kernel directly from the firmware (the kernel has EFI_STUB enabled).
function install_bootloader_efistub() {
	einfo "Installing an EFI stub boot entry"
	ensure_port efibootmgr
	command -v efibootmgr &>/dev/null \
		|| die "efibootmgr is missing: no boot entry could be created. Fix it with ./install --chroot."
	local esp_dev esp_name disk part
	esp_dev="$(blkid -U "$(get_blkid_uuid_for_id "$DISK_ID_EFI")")" \
		|| die "Could not find the EFI partition device"
	esp_name="$(basename "$(readlink -f "$esp_dev")")"
	part="$(cat "/sys/class/block/$esp_name/partition" 2>/dev/null)" \
		|| die "Could not determine the EFI partition number"
	disk="/dev/$(basename "$(readlink -f "/sys/class/block/$esp_name/..")")"

	local stub_cmdline
	stub_cmdline="$(get_cmdline)"
	[[ ${HAVE_INITRAMFS:-false} == "true" ]] && stub_cmdline+=" initrd=\\initramfs-$KERNEL_RELEASE.img"
	try efibootmgr --create --disk "$disk" --part "$part" --label "CRUX" \
		--loader "\\vmlinuz-$KERNEL_RELEASE" --unicode "$stub_cmdline"
	# A copy at the fallback path, so firmwares that drop the entry can still boot.
	mkdir -p /boot/EFI/BOOT
	cp "/boot/vmlinuz-$KERNEL_RELEASE" /boot/EFI/BOOT/BOOTX64.EFI 2>/dev/null \
		|| ewarn "Could not create the fallback boot file"
}

function install_bootloader() {
	case "$BOOTLOADER" in
		grub)    install_bootloader_grub ;;
		efistub) install_bootloader_efistub ;;
	esac
}

# ---- fstab, accounts ----------------------------------------------------

function add_fstab_entry() {
	printf '%-46s  %-24s  %-6s  %-96s %s\n' "$1" "$2" "$3" "$4" "$5" >> /etc/fstab \
		|| die "Could not append entry to fstab"
}

function generate_fstab() {
	einfo "Generating fstab"
	install -m0644 -o root -g root "$GENTOO_INSTALL_REPO_DIR/contrib/fstab" /etc/fstab \
		|| die "Could not overwrite /etc/fstab"
	if [[ -n $DISK_ID_ROOT_TYPE ]]; then
		add_fstab_entry "UUID=$(get_blkid_uuid_for_id "$DISK_ID_ROOT")" "/" "$DISK_ID_ROOT_TYPE" "$DISK_ID_ROOT_MOUNT_OPTS" "0 1"
	fi
	add_fstab_entry "UUID=$(get_blkid_uuid_for_id "$DISK_ID_EFI")" "/boot" "vfat" "defaults,noatime,fmask=0077,dmask=0077,nodev,nosuid,discard" "0 2"
	if [[ -v "DISK_ID_SWAP" ]]; then
		add_fstab_entry "UUID=$(get_blkid_uuid_for_id "$DISK_ID_SWAP")" "none" "swap" "defaults,discard" "0 0"
	fi
	local entry id mp fs opts
	for entry in "${DISK_EXTRA_MOUNTS[@]}"; do
		IFS='|' read -r id mp fs opts <<< "$entry"
		add_fstab_entry "UUID=$(get_blkid_uuid_for_id "$id")" "$mp" "$fs" "$opts" "0 2"
	done
}

function set_account_password() {
	local account="$1" hash="$2"
	if [[ -n $hash ]]; then
		printf '%s:%s\n' "$account" "$hash" | chpasswd -e \
			|| die "Could not set password for '$account'"
	else
		einfo "Choose a password for '$account'"
		try passwd "$account"
	fi
}

# Root locking is deferred to finalize_root_account: it must only happen once sudo works.
function setup_accounts() {
	case "$ROOT_PASSWORD_MODE" in
		set)
			einfo "Setting the root password"
			set_account_password root "$ROOT_PASSWORD_HASH"
			;;
		ask)
			einfo "Choose a password for 'root'"
			try passwd root
			;;
	esac

	[[ -n $USER_NAME ]] || return 0

	einfo "Creating user '$USER_NAME'"
	command -v useradd &>/dev/null \
		|| die "useradd is missing in the new system, so the user account cannot be created."
	getent group wheel &>/dev/null || groupadd wheel
	local group groups=()
	for group in wheel adm disk audio video cdrom usb users input render; do
		getent group "$group" &>/dev/null \
			&& groups+=("$group")
	done
	local group_list
	group_list="$(IFS=,; echo "${groups[*]}")"
	useradd --create-home --groups "$group_list" --shell /bin/bash "$USER_NAME" \
		|| die "Could not create user '$USER_NAME'"
	set_account_password "$USER_NAME" "$USER_PASSWORD_HASH"
}

SUDO_OK=false
function setup_sudo() {
	[[ -n $USER_NAME && $USER_SUDO == "true" ]] || return 0

	einfo "Installing sudo and allowing the wheel group"
	ensure_port sudo || return 0
	command -v visudo &>/dev/null || { ewarn "sudo was installed but visudo is missing."; return 0; }
	mkdir_or_die 0750 /etc/sudoers.d
	echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/10-wheel \
		|| die "Could not write /etc/sudoers.d/10-wheel"
	chmod 0440 /etc/sudoers.d/10-wheel
	visudo -cf /etc/sudoers.d/10-wheel \
		|| die "Generated sudoers file is invalid"
	SUDO_OK=true
}

function finalize_root_account() {
	[[ $ROOT_PASSWORD_MODE == "locked" ]] || return 0
	if [[ $SUDO_OK == "true" ]]; then
		einfo "Locking the root account (administration via sudo)"
		passwd -l root \
			|| die "Could not lock root account"
	else
		ewarn "sudo could not be set up, so the root account is NOT locked (you would have no way to administer the system)."
		einfo "Choose a password for 'root'"
		try passwd root
	fi
}

# ---- network ------------------------------------------------------------

# Writes /etc/rc.d/<name> unless a script with that name exists.
# $1: name  $2: start command  $3: stop command (may be empty)  $4: description
function write_rc_script() {
	local name="$1" start="$2" stop="$3" desc="$4"
	[[ -e /etc/rc.d/$name ]] && return 0
	mkdir_or_die 0755 /etc/rc.d
	cat > "/etc/rc.d/$name" <<EOF
#!/bin/sh
#
# /etc/rc.d/$name: $desc (written by CRUX Forge)
#

case \$1 in
start)
	$start
	;;
stop)
	${stop:-:}
	;;
restart)
	\$0 stop
	sleep 1
	\$0 start
	;;
*)
	echo "usage: \$0 [start|stop|restart]"
	;;
esac

# End of file
EOF
	chmod 755 "/etc/rc.d/$name"
}

# Wired network: DHCP via dhcpcd, or a static address, brought up by /etc/rc.d/forge-net.
function configure_wired_network() {
	local mode="${1:-configured}"
	local iface_glob="$NET_INTERFACE_NAME"
	local pick='for i in /sys/class/net/'"$iface_glob"'; do [ -e "$i" ] && IFACE=$(basename "$i") && break; done; [ -n "$IFACE" ] || exit 0'
	if [[ $mode == "dhcp" || $NET_DHCP == "true" ]]; then
		ensure_port dhcpcd || ewarn "dhcpcd is missing: wired DHCP will not work."
		write_rc_script forge-net \
			"IFACE=; $pick; ip link set \"\$IFACE\" up; dhcpcd -q -b \"\$IFACE\"" \
			"dhcpcd -x 2>/dev/null" \
			"wired network (DHCP)"
	else
		local addr cmds="" dns=""
		for addr in "${NET_ADDRESSES[@]}"; do
			cmds+="ip addr add $addr dev \"\$IFACE\"; "
		done
		[[ -n $NET_GATEWAY ]] && cmds+="ip route add default via $NET_GATEWAY; "
		local d
		for d in $NET_DNS; do dns+="nameserver $d\\n"; done
		write_rc_script forge-net \
			"IFACE=; $pick; ip link set \"\$IFACE\" up; ${cmds}printf '${dns}' > /etc/resolv.conf" \
			"ip addr flush dev \"\$IFACE\" 2>/dev/null" \
			"wired network (static)"
	fi
	enable_service forge-net
}

# Finds the rc script a port installed (or writes one) and enables it.
# $1: service name  $2: glob under /etc/rc.d to look for  $3: start command  $4: stop command
function enable_port_service() {
	local name="$1" glob="$2" start="$3" stop="$4"
	local existing
	existing="$(find /etc/rc.d -maxdepth 1 -iname "$glob" -print -quit 2>/dev/null)"
	if [[ -n $existing ]]; then
		enable_service "$(basename "$existing")"
	else
		write_rc_script "$name" "$start" "$stop" "$name"
		enable_service "$name"
	fi
}

function setup_dbus() {
	ensure_port dbus || return 1
	dbus-uuidgen --ensure 2>/dev/null
	enable_port_service dbus 'dbus' \
		'mkdir -p /run/dbus; dbus-daemon --system' \
		'kill $(cat /run/dbus/pid 2>/dev/null) 2>/dev/null'
}

function configure_network() {
	case "$NETWORK_BACKEND" in
		iwd)
			einfo "Installing iwd (use 'iwctl' to manage wifi)"
			if ensure_port iwd && setup_dbus; then
				mkdir_or_die 0755 /etc/iwd
				cat > /etc/iwd/main.conf <<EOF
[General]
EnableNetworkConfiguration=true
EOF
				chmod 644 /etc/iwd/main.conf
				local iwd_bin
				iwd_bin="$(find /usr/libexec /usr/lib/iwd /usr/sbin /usr/bin -maxdepth 1 -name iwd -type f -print -quit 2>/dev/null)"
				enable_port_service iwd 'iwd' "${iwd_bin:-/usr/libexec/iwd} -d >/var/log/iwd.log 2>&1 &" 'killall iwd 2>/dev/null'
			else
				ewarn "Wi-Fi will not work until iwd is installed. Wired networking is set up."
			fi
			# iwd only handles wifi; ethernet gets DHCP from forge-net.
			configure_wired_network dhcp
			;;
		networkmanager)
			einfo "Installing NetworkManager"
			if ensure_port networkmanager && setup_dbus; then
				local nm_bin
				nm_bin="$(command -v NetworkManager || echo /usr/sbin/NetworkManager)"
				enable_port_service networkmanager 'networkmanager' "$nm_bin" 'killall NetworkManager 2>/dev/null'
			else
				ewarn "NetworkManager could not be installed; falling back to wired DHCP."
				configure_wired_network dhcp
			fi
			;;
		wired)
			configure_wired_network configured
			;;
	esac
}

function copy_live_wifi_profiles() {
	[[ $NETWORK_BACKEND == "iwd" && $COPY_LIVE_WIFI == "true" ]] || return 0
	[[ -d /var/lib/iwd ]] || return 0

	local profiles=()
	local f
	for f in /var/lib/iwd/*.psk /var/lib/iwd/*.open /var/lib/iwd/*.8021x; do
		[[ -f $f ]] && profiles+=("$f")
	done
	[[ ${#profiles[@]} -gt 0 ]] || return 0

	einfo "Copying ${#profiles[@]} wifi profile(s) from the live environment"
	install -d -m0700 "$ROOT_MOUNTPOINT/var/lib/iwd" \
		|| die "Could not create $ROOT_MOUNTPOINT/var/lib/iwd"
	for f in "${profiles[@]}"; do
		install -m0600 "$f" "$ROOT_MOUNTPOINT/var/lib/iwd/" \
			|| die "Could not copy wifi profile '$f'"
	done
}

# ---- graphics, audio, desktop -------------------------------------------

# Prints the GPU vendors present: amd intel nvidia (from sysfs).
function detect_gpus() {
	local v f
	for f in /sys/class/drm/card*/device/vendor; do
		[[ -r $f ]] || continue
		v="$(<"$f")"
		case "$v" in
			0x1002) echo amd ;;
			0x8086) echo intel ;;
			0x10de) echo nvidia ;;
		esac
	done | sort -u
}

function install_gpu_drivers() {
	[[ $VIDEO_CARDS != "none" ]] || return 0
	local gpus
	if [[ $VIDEO_CARDS == "auto" ]]; then
		gpus="$(detect_gpus)"
		[[ -n $gpus ]] || { ewarn "No GPU was detected; skipping graphics drivers."; return 0; }
	elif [[ $VIDEO_CARDS == "nouveau" ]]; then
		gpus="nouveau"
	else
		gpus="$VIDEO_CARDS"
	fi
	einfo "Installing graphics drivers for: $(echo $gpus)"
	ensure_port mesa
	local g
	for g in $gpus; do
		case "$g" in
			nvidia)
				if ensure_port nvidia; then
					ensure_port nvidia-settings
					mkdir_or_die 0755 /etc/modprobe.d
					printf 'blacklist nouveau\noptions nouveau modeset=0\n' > /etc/modprobe.d/blacklist-nouveau.conf
				fi
				;;
		esac
	done
}

function install_audio() {
	[[ $AUDIO_SERVER == "pipewire" ]] || return 0
	einfo "Installing PipeWire"
	ensure_port pipewire || return 0
	ensure_port wireplumber
}

# The login manager and session services: elogind (from the elogind collection) and dbus.
function install_session_services() {
	[[ $DESKTOP != "none" || $WINDOW_MANAGER != "none" ]] || return 0
	setup_dbus
	if ensure_port elogind; then
		enable_port_service elogind 'elogind' '/usr/libexec/elogind/elogind --daemon 2>/dev/null || elogind --daemon' 'killall elogind 2>/dev/null'
	else
		ewarn "elogind could not be installed: Wayland sessions need it (or seatd) to get access to the GPU and input."
	fi
}

function install_desktop() {
	[[ $DESKTOP != "none" || $WINDOW_MANAGER != "none" ]] || return 0

	ensure_ports xorg-server xorg-xinit
	install_session_services

	case "$DESKTOP" in
		plasma)
			einfo "Installing KDE Plasma 6 (compiled from source: this takes many hours)"
			ensure_port plasma-meta || ensure_port plasma-desktop
			;;
		xfce)
			einfo "Installing Xfce (compiled from source)"
			ensure_port xfce4
			;;
	esac

	case "$WINDOW_MANAGER" in
		sway)     einfo "Installing sway";     ensure_ports sway swaybg swayidle swaylock ;;
		hyprland) einfo "Installing Hyprland"; ensure_ports hyprland xdg-desktop-portal-hyprland ;;
		river)    einfo "Installing river";    ensure_port river ;;
	esac
	if [[ $WINDOW_MANAGER != "none" ]]; then
		ensure_port waybar
	fi

	if [[ $DISPLAY_MANAGER == "sddm" ]]; then
		einfo "Installing the SDDM login screen"
		if ensure_port sddm; then
			enable_port_service sddm 'sddm' 'sddm >/var/log/sddm.log 2>&1 &' 'killall sddm 2>/dev/null'
		fi
	else
		einfo "No login manager: log in on the console and start your session with one of:"
		einfo "  startx (X11/Xfce), startplasma-wayland, sway, Hyprland, river"
	fi
}

# ---- browsers -------------------------------------------------------------

# Downloads the newest release asset of a GitHub repo whose name matches a regex and unpacks it into
# /opt/<name> with a launcher in /usr/bin. $1: name  $2: owner/repo  $3: asset name regex
function install_github_browser() {
	local name="$1" repo="$2" regex="$3" url file
	url="$(download_stdout "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null \
		| python3 -c '
import json, re, sys
d = json.load(sys.stdin)
for a in d.get("assets", []):
    if re.search(sys.argv[1], a["name"]):
        print(a["browser_download_url"])
        break
' "$regex" 2>/dev/null)" || url=""
	if [[ -z $url ]]; then
		ewarn "No Linux release asset for $name found on GitHub ($repo); skipped."
		return 1
	fi
	file="/tmp/${url##*/}"
	download "$url" "$file" || { ewarn "Could not download $url"; return 1; }
	rm -rf "/opt/$name"; mkdir -p "/opt/$name"
	bsdtar_or_tar "$file" "/opt/$name" || { ewarn "Could not unpack $file"; return 1; }
	# Most tarballs contain a single top-level directory: flatten it.
	local entries
	entries=("/opt/$name"/*)
	if [[ ${#entries[@]} -eq 1 && -d ${entries[0]} ]]; then
		mv "${entries[0]}"/* "/opt/$name/" 2>/dev/null
		rmdir "${entries[0]}" 2>/dev/null
	fi
	local bin
	bin="$(find "/opt/$name" -maxdepth 1 -type f -perm -u+x \( -iname "$name" -o -iname "$name-bin" -o -iname "firefox*" -o -iname "zen*" -o -iname "floorp*" -o -iname "waterfox*" \) -print -quit)"
	[[ -n $bin ]] || { ewarn "Could not find the $name executable"; return 1; }
	ln -sf "$bin" "/usr/bin/$name"
	rm -f "$file"
	return 0
}

# Unpacks tar archives (any compression) or zip files. $1: archive  $2: destination
function bsdtar_or_tar() {
	case "$1" in
		*.zip) command -v unzip &>/dev/null && unzip -q -o "$1" -d "$2" || bsdtar -xf "$1" -C "$2" ;;
		*)     tar -xf "$1" -C "$2" ;;
	esac
}

function install_chrome_deb() {
	local deb=/tmp/google-chrome.deb tmp=/tmp/chrome-deb
	download "https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb" "$deb" \
		|| { ewarn "Could not download Google Chrome"; return 1; }
	rm -rf "$tmp"; mkdir -p "$tmp"
	( cd "$tmp" && { ar x "$deb" 2>/dev/null || bsdtar -xf "$deb"; } ) \
		|| { ewarn "Could not unpack the Chrome .deb (need ar or bsdtar)"; return 1; }
	local data
	data="$(find "$tmp" -maxdepth 1 -name 'data.tar.*' -print -quit)"
	[[ -n $data ]] || { ewarn "The Chrome .deb has no data archive"; return 1; }
	tar -xf "$data" -C / || { ewarn "Could not install Chrome"; return 1; }
	ln -sf /opt/google/chrome/google-chrome /usr/bin/google-chrome
	rm -rf "$tmp" "$deb"
}

function install_browser() {
	[[ $BROWSER != "none" ]] || return 0
	einfo "Installing the browser: $BROWSER ($BROWSER_BUILD)"
	# The prebuilt browsers need the same GTK/audio libraries as firefox-bin: pull its dependencies.
	case "$BROWSER" in
		firefox)
			if [[ $BROWSER_BUILD == "binary" ]]; then
				ensure_port firefox-bin
			else
				ensure_port firefox
			fi
			;;
		librewolf) ensure_port librewolf ;;
		chromium)  ensure_port chromium ;;
		zen)
			prt-get depinst --margs="-if" firefox-bin >/dev/null 2>&1 || ensure_port firefox-bin
			install_github_browser zen "zen-browser/desktop" 'zen\.linux-(x86_64|amd64)\.tar\.(xz|bz2|gz)$'
			;;
		floorp)
			ensure_port firefox-bin
			install_github_browser floorp "Floorp-Projects/Floorp" 'linux.*(x86_64|amd64).*\.tar\.(xz|bz2|gz)$'
			;;
		waterfox)
			ensure_port firefox-bin
			install_github_browser waterfox "BrowserWorks/Waterfox" 'linux.*(x86_64|amd64).*\.tar\.(xz|bz2|gz)$'
			;;
		chrome)
			ensure_port firefox-bin
			install_chrome_deb
			;;
		brave)
			ensure_port firefox-bin
			install_github_browser brave "brave/brave-browser" 'brave-browser-.*-linux-amd64\.zip$'
			;;
	esac
}

# ---- Xbox wireless (xone) -------------------------------------------------

function install_xone() {
	[[ $XONE_DRIVER == "true" ]] || return 0
	einfo "Building the xone driver (Xbox wireless controllers and headsets)"
	[[ -d /usr/src/linux/include ]] || { ewarn "No kernel source tree: xone cannot be built."; return 1; }
	local src=/usr/src/xone-src
	rm -rf "$src"; mkdir -p "$src"
	download "https://github.com/dlundqvist/xone/archive/refs/heads/master.tar.gz" /tmp/xone.tar.gz \
		|| { ewarn "Could not download xone"; return 1; }
	tar -xzf /tmp/xone.tar.gz -C "$src" --strip-components=1 \
		|| { ewarn "Could not unpack xone"; return 1; }
	ensure_ports cabextract curl 2>/dev/null
	if ( cd "$src" && make -C /usr/src/linux M="$PWD" modules && make -C /usr/src/linux M="$PWD" modules_install ); then
		depmod -a "$KERNEL_RELEASE" 2>/dev/null
		# The dongle needs Microsoft's firmware, which xone's own script downloads.
		( cd "$src" && [[ -x install/firmware.sh ]] && ./install/firmware.sh --skip-disclaimer ) \
			|| ewarn "The xone firmware could not be fetched. Run install/firmware.sh from $src after boot."
		mkdir_or_die 0755 /etc/modprobe.d
		echo "blacklist xpad" > /etc/modprobe.d/xone-blacklist.conf
		mkdir_or_die 0755 /etc/modules-load.d
		printf 'xone-wired\nxone-dongle\nxone-gip-gamepad\nxone-gip-headset\nxone-gip-chatpad\nxone-gip-guitar\n' \
			> /etc/modules-load.d/xone.conf
		einfo "xone installed. CRUX does not read /etc/modules-load.d by itself: add the xone modules to MODULES in /etc/rc.conf if they do not load."
		set_rc_conf MODULES "(xone-wired xone-dongle xone-gip-gamepad xone-gip-headset)"
	else
		ewarn "xone failed to build against this kernel; skipped."
		return 1
	fi
}

function install_additional_packages() {
	[[ ${#ADDITIONAL_PACKAGES[@]} -gt 0 ]] || return 0
	einfo "Installing additional packages"
	local p
	for p in "${ADDITIONAL_PACKAGES[@]}"; do
		ensure_port "$p"
	done
}

# Everything in the chroot is best effort except the pieces a bootable system needs.
function check_bootable() {
	[[ -s /boot/vmlinuz-$KERNEL_RELEASE ]] \
		|| die "No kernel in /boot: the system would not boot."
	[[ -s /boot/grub/grub.cfg || $BOOTLOADER != "grub" ]] \
		|| die "No grub.cfg was written: the system would not boot."
}

################################################
# Entry points

function main_install_gentoo_in_chroot() {
	[[ $# == 0 ]] || die "Too many arguments"

	# Mount the efi partition. It is the /boot partition: kernel and initramfs live here.
	mount_efivars
	einfo "Mounting efi partition"
	mount_by_id "$DISK_ID_EFI" "/boot"

	bootstrap_package_db

	# Ask for passwords first, so the rest can run unattended.
	setup_accounts

	configure_base_system
	configure_ports

	# Everything needed to boot, in the order that leaves a bootable system as early as possible
	install_firmware
	install_kernel
	install_initramfs
	generate_fstab
	install_bootloader
	check_bootable

	# Network, administration, graphics, desktop, extras
	configure_network
	setup_sudo
	finalize_root_account
	install_gpu_drivers
	install_audio
	install_desktop
	install_browser
	install_xone
	install_additional_packages

	einfo "CRUX installation complete."
	if [[ -s $TMP_DIR/skipped-commands.log ]]; then
		ewarn "These commands failed and were skipped (full list: /root/skipped-commands.log):"
		cp "$TMP_DIR/skipped-commands.log" /root/skipped-commands.log 2>/dev/null
		while IFS=$'\t' read -r _t _s _c; do ewarn "  $_s $_c"; done < "$TMP_DIR/skipped-commands.log"
	fi
	einfo "Kernel $KERNEL_RELEASE was built by hand: the ports system does not update it. See the README for how to build a new one."
	einfo "You can now exit the chroot, unmount and reboot."
}

function main_install() {
	[[ $# == 0 ]] || die "Too many arguments"

	gentoo_umount
	install_stage3
	copy_live_wifi_profiles

	mount_efivars
	gentoo_chroot "$ROOT_MOUNTPOINT" "$GENTOO_INSTALL_REPO_BIND/install" __install_gentoo_in_chroot
}

function main_chroot() {
	# Skip if already mounted
	mountpoint -q -- "$1" \
		|| die "'$1' is not a mountpoint"

	gentoo_chroot "$@"
}
