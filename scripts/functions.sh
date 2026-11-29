# shellcheck source=./scripts/protection.sh
source "$GENTOO_INSTALL_REPO_DIR/scripts/protection.sh" || exit 1


################################################
# Functions

function sync_time() {
	einfo "Syncing time"
	# ntpd is broken on current Arch ISOs (missing libcrypto), so prefer the
	# systemd-timesyncd of the live environment, and never abort over this:
	# the clock of a live ISO / VM is normally right already.
	if type ntpd &>/dev/null && ntpd -g -q &>/dev/null; then
		:
	elif type timedatectl &>/dev/null && timedatectl set-ntp true &>/dev/null; then
		local i
		for i in {1..15}; do
			[[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]] && break
			sleep 1
		done
	else
		ewarn "Could not synchronize the clock automatically, continuing with the current time."
	fi

	einfo "Current date: $(LANG=C date)"
	einfo "Writing time to hardware clock"
	hwclock --systohc --utc \
		|| ewarn "Could not save time to the hardware clock (continuing)"
}

# Refuses targets that can never be an installation disk (CD/DVD drive, loop device),
# so a wrong pick in the device list can't turn into a confusing failure later.
function verify_target_device_is_disk() {
	local device="$1" type
	[[ -b $device ]] \
		|| die "'$device' is not a block device"
	type="$(lsblk -dno TYPE "$device" 2>/dev/null)"
	case "$type" in
		rom|loop)
			die "'$device' is a '$type' device (CD/DVD drive or loop device), not a disk you can install to. Choose your real disk (e.g. /dev/vda or /dev/sda) in the configurator."
			;;
	esac
}

# Defaults for options that older config files do not define yet.
function apply_config_defaults() {
	: "${NETWORK_BACKEND:=wired}"
	: "${COPY_LIVE_WIFI:=true}"
	: "${NET_INTERFACE_NAME:=en*}"
	: "${NET_DHCP:=true}"
	[[ -v NET_ADDRESSES ]] || NET_ADDRESSES=()
	: "${NET_GATEWAY:=}"
	: "${NET_DNS:=1.1.1.1 9.9.9.9}"
	: "${ROOT_PASSWORD_MODE:=ask}"
	: "${ROOT_PASSWORD_HASH:=}"
	: "${USER_NAME:=}"
	: "${USER_PASSWORD_HASH:=}"
	: "${USER_SUDO:=true}"
	: "${DESKTOP:=none}"
	: "${WINDOW_MANAGER:=none}"
	: "${DISPLAY_MANAGER:=none}"
	: "${AUDIO_SERVER:=pipewire}"
	: "${BROWSER:=none}"
	: "${BROWSER_BUILD:=binary}"
	: "${VIDEO_CARDS:=auto}"
	: "${XONE_DRIVER:=false}"
	: "${THIRD_PARTY_PORTS:=true}"
	: "${BOOTLOADER:=grub}"
	: "${CRUX_RELEASE:=3.8}"
	: "${CRUX_ISO_URL:=https://mirror.freedif.org/crux/crux-${CRUX_RELEASE}/iso/crux-${CRUX_RELEASE}.iso}"
	: "${CRUX_ISO_FILE:=}"
	: "${KERNEL_CHANNEL:=stable}"
	: "${KERNEL_VERSION:=}"
	: "${KERNEL_CONFIG:=live}"
	: "${KERNEL_TUNING:=true}"
	: "${KERNEL_CPU_OPT:=native}"
	: "${KERNEL_PREEMPT:=dynamic}"
	: "${KERNEL_HZ:=1000}"
	: "${KERNEL_SCHED_EXT:=false}"
	: "${AUTO_SKIP_FAILED_COMMANDS:=true}"
	[[ -v ADDITIONAL_PACKAGES ]] || ADDITIONAL_PACKAGES=()
}

function check_config() {
	local user_regex='^[a-z_][a-z0-9_-]{0,31}$'
	[[ $ROOT_PASSWORD_MODE =~ ^(set|locked|ask)$ ]] \
		|| die "ROOT_PASSWORD_MODE must be one of: set, locked, ask"
	if [[ -n $USER_NAME ]]; then
		[[ $USER_NAME =~ $user_regex && $USER_NAME != "root" ]] \
			|| die "'$USER_NAME' is not a valid user name"
	elif [[ $ROOT_PASSWORD_MODE == "locked" ]]; then
		die "Root is locked and no user account is configured. You would have no way to log in."
	fi
	if [[ -n $USER_NAME && $USER_SUDO != "true" && $ROOT_PASSWORD_MODE == "locked" ]]; then
		die "Root is locked and '$USER_NAME' has no administrator rights. Enable sudo for the user or keep root unlocked."
	fi
	[[ $DESKTOP =~ ^(none|plasma|xfce)$ ]] \
		|| die "DESKTOP must be one of: none, plasma, xfce"
	[[ $WINDOW_MANAGER =~ ^(none|sway|hyprland|river)$ ]] \
		|| die "WINDOW_MANAGER must be one of: none, sway, hyprland, river"
	[[ $DISPLAY_MANAGER =~ ^(none|sddm)$ ]] \
		|| die "DISPLAY_MANAGER must be one of: none, sddm"
	[[ $AUDIO_SERVER =~ ^(none|pipewire)$ ]] \
		|| die "AUDIO_SERVER must be one of: none, pipewire"
	[[ $BROWSER =~ ^(none|firefox|librewolf|zen|floorp|waterfox|chromium|chrome|brave)$ ]] \
		|| die "BROWSER must be one of: none, firefox, librewolf, zen, floorp, waterfox, chromium, chrome, brave"
	[[ $BROWSER_BUILD =~ ^(binary|source)$ ]] \
		|| die "BROWSER_BUILD must be one of: binary, source"
	if [[ $BROWSER =~ ^(librewolf|chromium)$ && $BROWSER_BUILD == "binary" ]]; then
		ewarn "'$BROWSER' has no binary build here: it will be compiled from source (this takes hours)."
		BROWSER_BUILD=source
	fi
	if [[ $BROWSER_BUILD == "source" && $BROWSER =~ ^(zen|floorp|waterfox|chrome|brave)$ ]]; then
		die "'$BROWSER' is only available as a binary build. Set BROWSER_BUILD=binary or pick firefox, librewolf or chromium."
	fi
	[[ $THIRD_PARTY_PORTS =~ ^(true|false)$ ]] \
		|| die "THIRD_PARTY_PORTS must be true or false"
	if [[ $THIRD_PARTY_PORTS != "true" ]]; then
		[[ $DESKTOP == "none" && $WINDOW_MANAGER == "none" && $DISPLAY_MANAGER == "none" \
			&& $AUDIO_SERVER == "none" && $BROWSER =~ ^(none|firefox)$ \
			&& ( $BROWSER == "none" || $BROWSER_BUILD == "binary" ) \
			&& $NETWORK_BACKEND != "networkmanager" ]] \
			|| die "Desktops, window managers, PipeWire, NetworkManager and most browsers come from third-party port collections. Set THIRD_PARTY_PORTS=true."
	fi
	[[ $VIDEO_CARDS =~ ^(auto|amd|intel|nvidia|nouveau|none)$ ]] \
		|| die "VIDEO_CARDS must be one of: auto, amd, intel, nvidia, nouveau, none"
	[[ $XONE_DRIVER =~ ^(true|false)$ ]] \
		|| die "XONE_DRIVER must be true or false"
	[[ $BOOTLOADER =~ ^(grub|efistub)$ ]] \
		|| die "BOOTLOADER must be one of: grub, efistub"
	[[ $CRUX_RELEASE =~ ^[0-9]+\.[0-9]+$ ]] \
		|| die "CRUX_RELEASE must look like 3.8"
	[[ $CRUX_ISO_URL == https://*.iso || $CRUX_ISO_URL == http://*.iso ]] \
		|| die "CRUX_ISO_URL must be an http(s) URL to the CRUX .iso"
	[[ -z $CRUX_ISO_FILE || -r $CRUX_ISO_FILE ]] \
		|| die "CRUX_ISO_FILE '$CRUX_ISO_FILE' does not exist or is not readable"
	[[ $KERNEL_CHANNEL =~ ^(stable|longterm|mainline)$ ]] \
		|| die "KERNEL_CHANNEL must be one of: stable, longterm, mainline"
	[[ -z $KERNEL_VERSION || $KERNEL_VERSION =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-rc[0-9]+)?$ ]] \
		|| die "KERNEL_VERSION must be empty or a kernel.org version like 6.12.23"
	[[ $KERNEL_CONFIG =~ ^(live|full)$ ]] \
		|| die "KERNEL_CONFIG must be one of: live, full"
	[[ $KERNEL_TUNING =~ ^(true|false)$ ]] \
		|| die "KERNEL_TUNING must be true or false"
	[[ $KERNEL_CPU_OPT =~ ^(native|x86-64-v3|generic)$ ]] \
		|| die "KERNEL_CPU_OPT must be one of: native, x86-64-v3, generic"
	[[ $KERNEL_PREEMPT =~ ^(dynamic|full|lazy|voluntary|none)$ ]] \
		|| die "KERNEL_PREEMPT must be one of: dynamic, full, lazy, voluntary, none"
	[[ $KERNEL_HZ =~ ^(100|250|300|1000)$ ]] \
		|| die "KERNEL_HZ must be one of: 100, 250, 300, 1000"
	[[ $KERNEL_SCHED_EXT =~ ^(true|false)$ ]] \
		|| die "KERNEL_SCHED_EXT must be true or false"
	[[ $AUTO_SKIP_FAILED_COMMANDS =~ ^(true|false)$ ]] \
		|| die "AUTO_SKIP_FAILED_COMMANDS must be true or false"
	[[ $USED_ZFS != "true" && $USED_RAID != "true" ]] \
		|| die "RAID and ZFS are not supported by the CRUX installer. (Encryption with LUKS is.)"
	[[ $NETWORK_BACKEND =~ ^(wired|iwd|networkmanager)$ ]] \
		|| die "NETWORK_BACKEND must be one of: wired, iwd, networkmanager"

	[[ $KEYMAP =~ ^[0-9A-Za-z-]*$ ]] \
		|| die "KEYMAP contains invalid characters"

	# Check hostname per RFC1123
	local hostname_regex='^(([a-zA-Z0-9]|[a-zA-Z0-9][a-zA-Z0-9\-]*[a-zA-Z0-9])\.)*([A-Za-z0-9]|[A-Za-z0-9][A-Za-z0-9\-]*[A-Za-z0-9])$'
	[[ $HOSTNAME =~ $hostname_regex ]] \
		|| die "'$HOSTNAME' is not a valid hostname"

	[[ -v "DISK_ID_ROOT" && -n $DISK_ID_ROOT ]] \
		|| die "You must assign DISK_ID_ROOT"
	[[ -v "DISK_ID_EFI" && -n $DISK_ID_EFI ]] || [[ -v "DISK_ID_BIOS" && -n $DISK_ID_BIOS ]] \
		|| die "You must assign DISK_ID_EFI or DISK_ID_BIOS"

	[[ -v "DISK_ID_BIOS" ]] && [[ ! -v "DISK_ID_TO_UUID[$DISK_ID_BIOS]" ]] \
		&& die "Missing uuid for DISK_ID_BIOS, have you made sure it is used?"
	[[ -v "DISK_ID_EFI" ]] && [[ ! -v "DISK_ID_TO_UUID[$DISK_ID_EFI]" ]] \
		&& die "Missing uuid for DISK_ID_EFI, have you made sure it is used?"
	[[ -v "DISK_ID_SWAP" ]] && [[ ! -v "DISK_ID_TO_UUID[$DISK_ID_SWAP]" ]] \
		&& die "Missing uuid for DISK_ID_SWAP, have you made sure it is used?"
	[[ -v "DISK_ID_ROOT" ]] && [[ ! -v "DISK_ID_TO_UUID[$DISK_ID_ROOT]" ]] \
		&& die "Missing uuid for DISK_ID_ROOT, have you made sure it is used?"

	if [[ -v "DISK_ID_EFI" ]]; then
		IS_EFI=true
	else
		IS_EFI=false
	fi

	[[ $IS_EFI == "true" ]] \
		|| die "The CRUX installer only supports EFI (UEFI) installs. Enable UEFI in your firmware or VM settings."
}

function preprocess_config() {
	apply_config_defaults
	disk_configuration

	[[ $USED_ZFS != "true" && $USED_RAID != "true" ]] \
		|| die "RAID and ZFS are not supported by the CRUX installer."

	check_config
}

function prepare_installation_environment() {
	einfo "Preparing installation environment"

	local wanted_programs=(
		hwclock
		lsblk
		partprobe
		python3
		sha256sum
		sgdisk
		tar
		uuidgen
		wget
		xz
		mount
		find
	)

	[[ $USED_BTRFS == "true" ]] \
		&& wanted_programs+=(btrfs)
	[[ $USED_ZFS == "true" ]] \
		&& wanted_programs+=(zfs)
	[[ $USED_RAID == "true" ]] \
		&& wanted_programs+=(mdadm)
	[[ $USED_LUKS == "true" ]] \
		&& wanted_programs+=(cryptsetup)

	# Check for existence of required programs
	check_wanted_programs "${wanted_programs[@]}"

	# Sync time now to prevent issues later
	sync_time
}

function check_encryption_key() {
	if [[ -z "${GENTOO_INSTALL_ENCRYPTION_KEY+set}" ]]; then
		elog "You have enabled encryption, but haven't specified a key in the environment variable GENTOO_INSTALL_ENCRYPTION_KEY."
		if ask "Do you want to enter an encryption key now?"; then
			local encryption_key_1
			local encryption_key_2

			while true; do
				flush_stdin
				IFS="" read -s -r -p "Enter encryption key: " encryption_key_1 \
					|| die "Error in read"
				echo

				[[ ${#encryption_key_1} -ge 8 ]] \
					|| { ewarn "Your encryption key must be at least 8 characters long."; continue; }

				flush_stdin
				IFS="" read -s -r -p "Repeat encryption key: " encryption_key_2 \
					|| die "Error in read"
				echo

				[[ "$encryption_key_1" == "$encryption_key_2" ]] \
					|| { ewarn "Encryption keys mismatch."; continue; }
				break
			done

			export GENTOO_INSTALL_ENCRYPTION_KEY="$encryption_key_1"
		else
			die "Please export GENTOO_INSTALL_ENCRYPTION_KEY with the desired key."
		fi
	fi

	[[ ${#GENTOO_INSTALL_ENCRYPTION_KEY} -ge 8 ]] \
		|| die "Your encryption key must be at least 8 characters long."
}

function add_summary_entry() {
	local parent="$1"
	local id="$2"
	local name="$3"
	local hint="$4"
	local desc="$5"

	local ptr
	case "$id" in
		"${DISK_ID_BIOS-__unused__}")  ptr="[1;32m← bios[m" ;;
		"${DISK_ID_EFI-__unused__}")   ptr="[1;32m← efi[m"  ;;
		"${DISK_ID_SWAP-__unused__}")  ptr="[1;34m← swap[m" ;;
		"${DISK_ID_ROOT-__unused__}")  ptr="[1;33m← root[m" ;;
		# \x1f characters compensate for printf byte count and unicode character count mismatch due to '←'
		*)                             ptr="[1;32m[m$(echo -e "\x1f\x1f")" ;;
	esac

	summary_tree[$parent]+=";$id"
	summary_name[$id]="$name"
	summary_hint[$id]="$hint"
	summary_ptr[$id]="$ptr"
	summary_desc[$id]="$desc"
}

function summary_color_args() {
	for arg in "$@"; do
		if [[ -v "arguments[$arg]" ]]; then
			printf '%-28s ' "[1;34m$arg[2m=[m${arguments[$arg]}"
		fi
	done
}

function disk_existing() {
	local new_id="${arguments[new_id]}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		add_summary_entry __root__ "$new_id" "${arguments[device]}" "(no-format, existing)" ""
	fi
	# no-op;
}

function disk_create_gpt() {
	local new_id="${arguments[new_id]}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		if [[ -v arguments[id] ]]; then
			add_summary_entry "${arguments[id]}" "$new_id" "gpt" "" ""
		else
			verify_target_device_is_disk "${arguments[device]}"
			add_summary_entry __root__ "$new_id" "${arguments[device]}" "(gpt)" ""
		fi
		return 0
	fi

	local device
	local device_desc=""
	if [[ -v arguments[id] ]]; then
		device="$(resolve_device_by_id "${arguments[id]}")"
		device_desc="$device ($id)"
	else
		device="${arguments[device]}"
		device_desc="$device"
	fi

	local ptuuid="${DISK_ID_TO_UUID[$new_id]}"

	einfo "Creating new gpt partition table ($new_id) on $device_desc"
	wipefs --quiet --all --force "$device" \
		|| die "Could not erase previous file system signatures from '$device'"
	sgdisk -Z -U "$ptuuid" "$device" >/dev/null \
		|| die "Could not create new gpt partition table ($new_id) on '$device'"
	partprobe "$device"
}

function disk_create_partition() {
	local new_id="${arguments[new_id]}"
	local id="${arguments[id]}"
	local size="${arguments[size]}"
	local type="${arguments[type]}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		add_summary_entry "$id" "$new_id" "part" "($type)" "$(summary_color_args size)"
		return 0
	fi

	if [[ $size == "remaining" ]]; then
		arg_size=0
	else
		arg_size="+$size"
	fi

	local device
	device="$(resolve_device_by_id "$id")" \
		|| die "Could not resolve device with id=$id"
	local partuuid="${DISK_ID_TO_UUID[$new_id]}"
	local extra_args=""
	case "$type" in
		'bios')  type='ef02' extra_args='--attributes=0:set:2';;
		'efi')   type='ef00' ;;
		'swap')  type='8200' ;;
		'raid')  type='fd00' ;;
		'luks')  type='8309' ;;
		'linux') type='8300' ;;
		*) ;;
	esac

	einfo "Creating partition ($new_id) with type=$type, size=$size on $device"
	# shellcheck disable=SC2086
	sgdisk -n "0:0:$arg_size" -t "0:$type" -u "0:$partuuid" $extra_args "$device" >/dev/null \
		|| die "Could not create new gpt partition ($new_id) on '$device' ($id)"
	partprobe "$device"

	# On some system, we need to wait a bit for the partition to show up.
	local new_device
	new_device="$(resolve_device_by_id "$new_id")" \
		|| die "Could not resolve new device with id=$new_id"
	for i in {1..10}; do
		[[ -e "$new_device" ]] && break
		[[ "$i" -eq 1 ]] && printf "Waiting for partition ($new_device) to appear..."
		printf " $((10 - i + 1))"
		sleep 1
		[[ "$i" -eq 10 ]] && echo
	done
}

function disk_create_raid() {
	local new_id="${arguments[new_id]}"
	local level="${arguments[level]}"
	local name="${arguments[name]}"
	local ids="${arguments[ids]}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		local id
		# Splitting is intentional here
		# shellcheck disable=SC2086
		for id in ${ids//';'/ }; do
			add_summary_entry "$id" "_$new_id" "raid$level" "" "$(summary_color_args name)"
		done

		add_summary_entry __root__ "$new_id" "raid$level" "" "$(summary_color_args name)"
		return 0
	fi

	local devices_desc=""
	local devices=()
	local id
	local dev
	# Splitting is intentional here
	# shellcheck disable=SC2086
	for id in ${ids//';'/ }; do
		dev="$(resolve_device_by_id "$id")" \
			|| die "Could not resolve device with id=$id"
		devices+=("$dev")
		devices_desc+="$dev ($id), "
	done
	devices_desc="${devices_desc:0:-2}"

	local mddevice="/dev/md/$name"
	local uuid="${DISK_ID_TO_UUID[$new_id]}"

	einfo "Creating raid$level ($new_id) on $devices_desc"
	mdadm \
			--create "$mddevice" \
			--verbose \
			--homehost="$HOSTNAME" \
			--metadata=1.2 \
			--raid-devices="${#devices[@]}" \
			--uuid="$uuid" \
			--level="$level" \
			"${devices[@]}" \
		|| die "Could not create raid$level array '$mddevice' ($new_id) on $devices_desc"
}

function disk_create_luks() {
	local new_id="${arguments[new_id]}"
	local name="${arguments[name]}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		if [[ -v arguments[id] ]]; then
			add_summary_entry "${arguments[id]}" "$new_id" "luks" "" ""
		else
			add_summary_entry __root__ "$new_id" "${arguments[device]}" "(luks)" ""
		fi
		return 0
	fi

	local device
	local device_desc=""
	if [[ -v arguments[id] ]]; then
		device="$(resolve_device_by_id "${arguments[id]}")"
		device_desc="$device ($id)"
	else
		device="${arguments[device]}"
		device_desc="$device"
	fi

	local uuid="${DISK_ID_TO_UUID[$new_id]}"

	einfo "Creating luks ($new_id) on $device_desc"
	cryptsetup luksFormat \
			--type luks2 \
			--uuid "$uuid" \
			--key-file <(echo -n "$GENTOO_INSTALL_ENCRYPTION_KEY") \
			--cipher aes-xts-plain64 \
			--hash sha512 \
			--pbkdf argon2id \
			--iter-time 4000 \
			--key-size 512 \
			--batch-mode \
			"$device" \
		|| die "Could not create luks on $device_desc"
	mkdir -p "$LUKS_HEADER_BACKUP_DIR" \
		|| die "Could not create luks header backup dir '$LUKS_HEADER_BACKUP_DIR'"
	local header_file="$LUKS_HEADER_BACKUP_DIR/luks-header-$id-${uuid,,}.img"
	[[ ! -e $header_file ]] \
		|| rm "$header_file" \
		|| die "Could not remove old luks header backup file '$header_file'"
	cryptsetup luksHeaderBackup "$device" \
			--header-backup-file "$header_file" \
		|| die "Could not backup luks header on $device_desc"
	cryptsetup open --type luks2 \
			--key-file <(echo -n "$GENTOO_INSTALL_ENCRYPTION_KEY") \
			"$device" "$name" \
		|| die "Could not open luks encrypted device $device_desc"
}

function disk_create_dummy() {
	local new_id="${arguments[new_id]}"
	local device="${arguments[device]}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		add_summary_entry __root__ "$new_id" "$device" "" ""
		return 0
	fi
}

# $3: optional "<name>:<mountpoint>;..." list of additional subvolumes to create
function init_btrfs() {
	local device="$1"
	local desc="$2"
	local subvolumes="${3:-}"
	mkdir -p /btrfs \
		|| die "Could not create /btrfs directory"
	mount "$device" /btrfs \
		|| die "Could not mount $desc to /btrfs"
	btrfs subvolume create /btrfs/root \
		|| die "Could not create btrfs subvolume /root on $desc"
	btrfs subvolume set-default /btrfs/root \
		|| die "Could not set default btrfs subvolume to /root on $desc"
	local sv
	for sv in ${subvolumes//;/ }; do
		btrfs subvolume create "/btrfs/${sv%%:*}" \
			|| die "Could not create btrfs subvolume /${sv%%:*} on $desc"
	done
	umount /btrfs \
		|| die "Could not unmount btrfs on $desc"
}

function disk_format() {
	local id="${arguments[id]}"
	local type="${arguments[type]}"
	local label="${arguments[label]}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		add_summary_entry "${arguments[id]}" "__fs__${arguments[id]}" "${arguments[type]}" "(fs)" "$(summary_color_args label)"
		return 0
	fi

	local device
	device="$(resolve_device_by_id "$id")" \
		|| die "Could not resolve device with id=$id"

	einfo "Formatting $device ($id) with $type"
	wipefs --quiet --all --force "$device" \
		|| die "Could not erase previous file system signatures from '$device' ($id)"

	case "$type" in
		'bios'|'efi')
			if [[ -v "arguments[label]" ]]; then
				mkfs.fat -F 32 -n "$label" "$device" \
					|| die "Could not format device '$device' ($id)"
			else
				mkfs.fat -F 32 "$device" \
					|| die "Could not format device '$device' ($id)"
			fi
			;;
		'swap')
			if [[ -v "arguments[label]" ]]; then
				mkswap -L "$label" "$device" \
					|| die "Could not format device '$device' ($id)"
			else
				mkswap "$device" \
					|| die "Could not format device '$device' ($id)"
			fi

			# Try to swapoff in case the system enabled swap automatically
			swapoff "$device" &>/dev/null
			;;
		'ext4')
			if [[ -v "arguments[label]" ]]; then
				mkfs.ext4 -q -L "$label" "$device" \
					|| die "Could not format device '$device' ($id)"
			else
				mkfs.ext4 -q "$device" \
					|| die "Could not format device '$device' ($id)"
			fi
			;;
		'btrfs')
			if [[ -v "arguments[label]" ]]; then
				mkfs.btrfs -q -L "$label" "$device" \
					|| die "Could not format device '$device' ($id)"
			else
				mkfs.btrfs -q "$device" \
					|| die "Could not format device '$device' ($id)"
			fi

			init_btrfs "$device" "'$device' ($id)" "${arguments[subvolumes]:-}"
			;;
		*) die "Unknown filesystem type" ;;
	esac
}

# This function will be called when a custom zfs pool type has been chosen.
# $1: either 'true' or 'false' determining if the datasets should be encrypted
# $2: either 'false' or a value determining the dataset compression algorithm
# $3: a string describing all device paths (for error messages)
# $@: device paths
function format_zfs_standard() {
	local encrypt="$1"
	local compress="$2"
	local device_desc="$3"
	shift 3
	local devices=("$@")
	local extra_args=()

	einfo "Creating zfs pool on $devices_desc"

	local zfs_stdin=""
	if [[ "$encrypt" == true ]]; then
		extra_args+=(
			"-O" "encryption=aes-256-gcm"
			"-O" "keyformat=passphrase"
			"-O" "keylocation=prompt"
			)

		zfs_stdin="$GENTOO_INSTALL_ENCRYPTION_KEY"
	fi

	# dnodesize=legacy might be needed for GRUB2, but auto is preferred for xattr=sa.
	zpool create \
		-R "$ROOT_MOUNTPOINT" \
		-o ashift=12          \
		-O acltype=posix      \
		-O atime=off          \
		-O xattr=sa           \
		-O dnodesize=auto     \
		-O mountpoint=none    \
		-O canmount=noauto    \
		-O devices=off        \
		"${extra_args[@]}"    \
		rpool                 \
		"${devices[@]}"       \
			<<< "$zfs_stdin"  \
		|| die "Could not create zfs pool on $devices_desc"

	if [[ "$compress" != false ]]; then
		zfs set "compression=$compress" rpool \
			|| die "Could enable compression on dataset 'rpool'"
	fi
	zfs create rpool/ROOT \
		|| die "Could not create zfs dataset 'rpool/ROOT'"
	zfs create -o mountpoint=/ rpool/ROOT/default \
		|| die "Could not create zfs dataset 'rpool/ROOT/default'"
	zpool set bootfs=rpool/ROOT/default rpool \
		|| die "Could not set zfs property bootfs on rpool"
}

function disk_format_zfs() {
	local ids="${arguments[ids]}"
	local pool_type="${arguments[pool_type]}"
	local encrypt="${arguments[encrypt]-false}"
	local compress="${arguments[compress]-false}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		local id
		# Splitting is intentional here
		# shellcheck disable=SC2086
		for id in ${ids//';'/ }; do
			add_summary_entry "$id" "__fs__$id" "zfs" "(fs)" "$(summary_color_args label)"
		done
		return 0
	fi

	local devices_desc=""
	local devices=()
	local id
	local dev
	# Splitting is intentional here
	# shellcheck disable=SC2086
	for id in ${ids//';'/ }; do
		dev="$(resolve_device_by_id "$id")" \
			|| die "Could not resolve device with id=$id"
		devices+=("$dev")
		devices_desc+="$dev ($id), "
	done
	devices_desc="${devices_desc:0:-2}"

	wipefs --quiet --all --force "${devices[@]}" \
		|| die "Could not erase previous file system signatures from $devices_desc"

	if [[ "$pool_type" == "custom" ]]; then
		format_zfs_custom "$devices_desc" "${devices[@]}"
	else
		format_zfs_standard "$encrypt" "$compress" "$devices_desc" "${devices[@]}"
	fi
}

function disk_format_btrfs() {
	local ids="${arguments[ids]}"
	local label="${arguments[label]}"
	local raid_type="${arguments[raid_type]}"
	if [[ ${disk_action_summarize_only-false} == "true" ]]; then
		local id
		# Splitting is intentional here
		# shellcheck disable=SC2086
		for id in ${ids//';'/ }; do
			add_summary_entry "$id" "__fs__$id" "btrfs" "(fs)" "$(summary_color_args label)"
		done
		return 0
	fi

	local devices_desc=""
	local devices=()
	local id
	local dev
	# Splitting is intentional here
	# shellcheck disable=SC2086
	for id in ${ids//';'/ }; do
		dev="$(resolve_device_by_id "$id")" \
			|| die "Could not resolve device with id=$id"
		devices+=("$dev")
		devices_desc+="$dev ($id), "
	done
	devices_desc="${devices_desc:0:-2}"

	wipefs --quiet --all --force "${devices[@]}" \
		|| die "Could not erase previous file system signatures from $devices_desc"

	# Collect extra arguments
	extra_args=()
	if [[ "${#devices}" -gt 1 ]] && [[ -v "arguments[raid_type]" ]]; then
		extra_args+=("-d" "$raid_type")
	fi

	if [[ -v "arguments[label]" ]]; then
		extra_args+=("-L" "$label")
	fi

	einfo "Creating btrfs on $devices_desc"
	mkfs.btrfs -q "${extra_args[@]}" "${devices[@]}" \
		|| die "Could not create btrfs on $devices_desc"

	init_btrfs "${devices[0]}" "btrfs array ($devices_desc)"
}

function apply_disk_action() {
	unset known_arguments
	unset arguments; declare -A arguments; parse_arguments "$@"
	case "${arguments[action]}" in
		'existing')          disk_existing         ;;
		'create_gpt')        disk_create_gpt       ;;
		'create_partition')  disk_create_partition ;;
		'create_raid')       disk_create_raid      ;;
		'create_luks')       disk_create_luks      ;;
		'create_dummy')      disk_create_dummy     ;;
		'format')            disk_format           ;;
		'format_zfs')        disk_format_zfs       ;;
		'format_btrfs')      disk_format_btrfs     ;;
		*) echo "Ignoring invalid action: ${arguments[action]}" ;;
	esac
}

function print_summary_tree_entry() {
	local indent_chars=""
	local indent="0"
	local d="1"
	local maxd="$((depth - 1))"
	while [[ $d -lt $maxd ]]; do
		if [[ ${summary_depth_continues[$d]} == "true" ]]; then
			indent_chars+='│ '
		else
			indent_chars+='  '
		fi
		indent=$((indent + 2))
		d="$((d + 1))"
	done
	if [[ $maxd -gt 0 ]]; then
		if [[ ${summary_depth_continues[$maxd]} == "true" ]]; then
			indent_chars+='├─'
		else
			indent_chars+='└─'
		fi
		indent=$((indent + 2))
	fi

	local name="${summary_name[$root]}"
	local hint="${summary_hint[$root]}"
	local desc="${summary_desc[$root]}"
	local ptr="${summary_ptr[$root]}"
	local id_name="[2m[m"
	if [[ $root != __* ]]; then
		if [[ $root == _* ]]; then
			id_name="[2m${root:1}[m"
		else
			id_name="[2m${root}[m"
		fi
	fi

	local align=0
	if [[ $indent -lt 33 ]]; then
		align="$((33 - indent))"
	fi

	elog "$indent_chars$(printf "%-${align}s %-47s %s" \
		"$name [2m$hint[m" \
		"$id_name $ptr" \
		"$desc")"
}

function print_summary_tree() {
	local root="$1"
	local depth="$((depth + 1))"
	local has_children=false

	if [[ -v "summary_tree[$root]" ]]; then
		local children="${summary_tree[$root]}"
		has_children=true
		summary_depth_continues[$depth]=true
	else
		summary_depth_continues[$depth]=false
	fi

	if [[ $root != __root__ ]]; then
		print_summary_tree_entry "$root"
	fi

	if [[ $has_children == "true" ]]; then
		local count
		count="$(tr ';' '\n' <<< "$children" | grep -c '\S')" \
			|| count=0
		local idx=0
		# Splitting is intentional here
		# shellcheck disable=SC2086
		for id in ${children//';'/ }; do
			idx="$((idx + 1))"
			[[ $idx == "$count" ]] \
				&& summary_depth_continues[$depth]=false
			print_summary_tree "$id"
			# separate blocks by newline
			[[ ${summary_depth_continues[0]} == "true" ]] && [[ $depth == 1 ]] && [[ $idx == "$count" ]] \
				&& elog
		done
	fi
}

function apply_disk_actions() {
	local param
	local current_params=()
	for param in "${DISK_ACTIONS[@]}"; do
		if [[ $param == ';' ]]; then
			apply_disk_action "${current_params[@]}"
			current_params=()
		else
			current_params+=("$param")
		fi
	done
}

function summarize_disk_actions() {
	elog "[1mCurrent lsblk output:[m"
	for_line_in <(lsblk \
		|| die "Error in lsblk") elog

	local disk_action_summarize_only=true
	declare -A summary_tree
	declare -A summary_name
	declare -A summary_hint
	declare -A summary_ptr
	declare -A summary_desc
	declare -A summary_depth_continues
	apply_disk_actions

	local depth=-1
	elog
	elog "[1mConfigured disk layout:[m"
	elog ────────────────────────────────────────────────────────────────────────────────
	elog "$(printf '%-26s %-28s %s' NODE ID OPTIONS)"
	elog ────────────────────────────────────────────────────────────────────────────────
	print_summary_tree __root__
	elog ────────────────────────────────────────────────────────────────────────────────
}

function apply_disk_configuration() {
	summarize_disk_actions

	if [[ $NO_PARTITIONING_OR_FORMATTING == true ]]; then
		elog "You have chosen an existing disk configuration. No devices will"
		elog "actually be re-partitioned or formatted. Please make sure that all"
		elog "devices are already formatted."
	else
		ewarn "Please ensure that all selected devices are fully unmounted and are"
		ewarn "not otherwise in use by the system. This includes stopping mdadm arrays"
		ewarn "and closing opened luks volumes if applicable for all relevant devices."
		ewarn "Otherwise, automatic partitioning may fail."
	fi
	ask "Do you really want to apply this disk configuration?" \
		|| die "Aborted"
	countdown "Applying in " 5

	einfo "Applying disk configuration"
	apply_disk_actions

	einfo "Disk configuration was applied successfully"
	elog "[1mNew lsblk output:[m"
	for_line_in <(lsblk \
		|| die "Error in lsblk") elog
}

function mount_efivars() {
	# Skip if already mounted
	mountpoint -q -- "/sys/firmware/efi/efivars" \
		&& return

	# Mount efivars
	einfo "Mounting efivars"
	mount -t efivarfs efivarfs "/sys/firmware/efi/efivars" \
		|| die "Could not mount efivarfs"
}

function mount_by_id() {
	local dev
	local id="$1"
	local mountpoint="$2"

	# Skip if already mounted
	mountpoint -q -- "$mountpoint" \
		&& return

	# Mount device
	einfo "Mounting device with id=$id to '$mountpoint'"
	mkdir -p "$mountpoint" \
		|| die "Could not create mountpoint directory '$mountpoint'"
	dev="$(resolve_device_by_id "$id")" \
		|| die "Could not resolve device with id=$id"
	mount "$dev" "$mountpoint" \
		|| die "Could not mount device '$dev'"
}

# Mounts the additional filesystems (separate /home partition, btrfs subvolumes, ...) below the
# root. Must run after the stage3 was extracted. Anything the stage3 already placed in a
# mountpoint is copied into the new filesystem first, so nothing is hidden.
function mount_extra_mounts() {
	[[ ${#DISK_EXTRA_MOUNTS[@]} -gt 0 ]] || return 0

	local sorted entry depth id mp fs opts dev target tmp
	# Parents first: sort by the number of path components.
	sorted="$(for entry in "${DISK_EXTRA_MOUNTS[@]}"; do
		mp="$(cut -d'|' -f2 <<< "$entry")"
		echo "$(tr -cd '/' <<< "$mp" | wc -c)|$entry"
	done | sort -t'|' -k1,1n -s)" \
		|| die "Could not sort the additional mounts"

	while IFS='|' read -r depth id mp fs opts; do
		[[ -n $id ]] || continue
		target="$ROOT_MOUNTPOINT$mp"
		mountpoint -q -- "$target" && continue
		dev="$(resolve_device_by_id "$id")" \
			|| die "Could not resolve device with id=$id"
		install -d -m 0755 "$target" \
			|| die "Could not create mountpoint directory '$target'"
		einfo "Mounting $mp ($fs, $id)"
		if [[ -n "$(ls -A "$target" 2>/dev/null)" ]]; then
			tmp="$(mktemp -d "$TMP_DIR/extra-mount-XXXXXX")" \
				|| die "Could not create a temporary directory"
			mount -t "$fs" -o "$opts" "$dev" "$tmp" \
				|| die "Could not mount '$dev' for '$mp'"
			cp -a "$target/." "$tmp/" \
				|| die "Could not copy the existing contents of '$mp'"
			umount "$tmp" \
				|| die "Could not unmount '$tmp'"
			rmdir "$tmp"
		fi
		mount -t "$fs" -o "$opts" "$dev" "$target" \
			|| die "Could not mount '$dev' to '$target'"
	done <<< "$sorted"
}

function mount_root() {
	if [[ $USED_ZFS == "true" ]] && ! mountpoint -q -- "$ROOT_MOUNTPOINT"; then
		die "Error: Expected zfs to be mounted under '$ROOT_MOUNTPOINT', but it isn't."
	else
		mount_by_id "$DISK_ID_ROOT" "$ROOT_MOUNTPOINT"
	fi
}

function bind_repo_dir() {
	# Use new location by default
	export GENTOO_INSTALL_REPO_DIR="$GENTOO_INSTALL_REPO_BIND"

	# Bind the repo dir to a location in /tmp,
	# so it can be accessed from within the chroot
	mountpoint -q -- "$GENTOO_INSTALL_REPO_BIND" \
		&& return

	# Mount root device
	einfo "Bind mounting repo directory"
	mkdir -p "$GENTOO_INSTALL_REPO_BIND" \
		|| die "Could not create mountpoint directory '$GENTOO_INSTALL_REPO_BIND'"
	mount --bind "$GENTOO_INSTALL_REPO_DIR_ORIGINAL" "$GENTOO_INSTALL_REPO_BIND" \
		|| die "Could not bind mount '$GENTOO_INSTALL_REPO_DIR_ORIGINAL' to '$GENTOO_INSTALL_REPO_BIND'"
}

# Gets the CRUX ISO (a local file or a download), mounts it and finds its package directories.
# CRUX has no stage tarball: the base system is the set of prebuilt "core" packages on the ISO.
CRUX_ISO_MOUNT=""
CRUX_CORE_DIR=""
function download_stage3() {
	cd "$TMP_DIR" \
		|| die "Could not cd into '$TMP_DIR'"

	local iso="$TMP_DIR/crux-${CRUX_RELEASE}.iso"
	if [[ -n $CRUX_ISO_FILE ]]; then
		einfo "Using the local CRUX ISO '$CRUX_ISO_FILE'"
		iso="$CRUX_ISO_FILE"
	elif [[ -e "$iso.verified" ]]; then
		einfo "CRUX ISO already downloaded and verified"
	else
		einfo "Downloading the CRUX ISO"
		download "$CRUX_ISO_URL" "$iso" \
			|| die "Could not download the CRUX ISO from '$CRUX_ISO_URL'. Download crux-${CRUX_RELEASE}.iso from https://crux.nu/Main/Download yourself and set CRUX_ISO_FILE=/path/to/it in crux.conf."
		# The checksum file sits next to the ISO (handbook: crux-3.8.sha256); a mismatch is fatal.
		local sumfile="$TMP_DIR/crux-${CRUX_RELEASE}.sha256"
		if download "${CRUX_ISO_URL%.iso}.sha256" "$sumfile"; then
			local expected actual
			expected="$(grep -o -E '[0-9a-f]{64}' "$sumfile" | head -n1)"
			actual="$(sha256sum "$iso" | awk '{print $1}')"
			[[ -n $expected && $expected == "$actual" ]] \
				|| die "Checksum mismatch for the CRUX ISO (expected '$expected', got '$actual')!"
			einfo "ISO checksum OK"
		else
			ewarn "Could not download the checksum file; the ISO was NOT verified."
		fi
		touch_or_die 0644 "$iso.verified"
	fi

	CRUX_ISO_MOUNT="$TMP_DIR/crux-iso"
	mkdir -p "$CRUX_ISO_MOUNT" || die "Could not create '$CRUX_ISO_MOUNT'"
	mountpoint -q -- "$CRUX_ISO_MOUNT" \
		|| mount -o loop,ro -- "$iso" "$CRUX_ISO_MOUNT" \
		|| die "Could not loop-mount the CRUX ISO"

	# The exact layout of the ISO is found at runtime: the directory that holds bash is the core set.
	local bash_pkg
	bash_pkg="$(find "$CRUX_ISO_MOUNT" -type f -name 'bash#*.pkg.tar*' -print -quit 2>/dev/null)"
	[[ -n $bash_pkg ]] \
		|| die "No CRUX packages (bash#*.pkg.tar.*) were found on the ISO. Is '$iso' the official CRUX installation image?"
	CRUX_CORE_DIR="$(dirname "$bash_pkg")"
	echo "$CRUX_CORE_DIR" > "$TMP_DIR/crux-core-dir"
	einfo "Found the CRUX packages in ${CRUX_CORE_DIR#"$CRUX_ISO_MOUNT"/}"
}

# Unpacks every package of the ISO's core directory into the new root. The package database is
# created afterwards, inside the chroot, by running pkgadd over the same files.
function extract_stage3() {
	mount_root

	[[ -d $CRUX_CORE_DIR ]] \
		|| die "CRUX_CORE_DIR is not set"

	cd "$ROOT_MOUNTPOINT" \
		|| die "Could not move to '$ROOT_MOUNTPOINT'"
	find . -mindepth 1 -maxdepth 1 -not -name 'lost+found' \
		| grep -q . \
		&& die "root directory '$ROOT_MOUNTPOINT' is not empty"

	einfo "Unpacking the CRUX core packages"
	local pkg count=0
	for pkg in "$CRUX_CORE_DIR"/*.pkg.tar*; do
		[[ -f $pkg ]] || continue
		tar -xpf "$pkg" --numeric-owner --exclude='./.INSTALL' --exclude='.INSTALL' \
			--exclude='./.PKGINFO' --exclude='.PKGINFO' --exclude='./.FOOTPRINT' --exclude='.FOOTPRINT' \
			--exclude='./.META' --exclude='.META' --exclude='./.MD5SUM' --exclude='.MD5SUM' \
			|| die "Could not unpack '$pkg'"
		((count++))
	done
	[[ $count -gt 0 ]] || die "No packages were unpacked"
	einfo "Unpacked $count packages"

	# Keep the package files for the chroot: pkgadd runs there and records them in /var/lib/pkg/db.
	mkdir -p "$ROOT_MOUNTPOINT/var/lib/pkg" "$ROOT_MOUNTPOINT/var/cache/forge/core" \
		|| die "Could not create the package directories"
	: >> "$ROOT_MOUNTPOINT/var/lib/pkg/db"
	cp -- "$CRUX_CORE_DIR"/*.pkg.tar* "$ROOT_MOUNTPOINT/var/cache/forge/core/" \
		|| die "Could not copy the core packages into the new system"
	# Optional packages (dracut, grub, ...) that the ISO ships are installed from here too.
	local d
	for d in "$CRUX_ISO_MOUNT"/crux/*/ "$CRUX_ISO_MOUNT"/*/; do
		[[ -d $d && $d != "$CRUX_CORE_DIR/" ]] || continue
		compgen -G "$d*.pkg.tar*" >/dev/null || continue
		mkdir -p "$ROOT_MOUNTPOINT/var/cache/forge/$(basename "$d")"
		cp -- "$d"*.pkg.tar* "$ROOT_MOUNTPOINT/var/cache/forge/$(basename "$d")/" 2>/dev/null
	done
	cd "$TMP_DIR" \
		|| die "Could not cd into '$TMP_DIR'"
}

function gentoo_umount() {
	if mountpoint -q -- "$ROOT_MOUNTPOINT"; then
		einfo "Unmounting root filesystem"
		umount -R -l "$ROOT_MOUNTPOINT" \
			|| die "Could not unmount filesystems"
	fi
}

function init_bash() {
	source /etc/profile
	umask 0022
	export PS1='(chroot) \[[0;31m\]\u\[[1;31m\]@\h \[[1;34m\]\w \[[m\]\$ \[[m\]'
}; export -f init_bash

function env_update() {
	source /etc/profile \
		|| die "Could not source /etc/profile"
	umask 0022
}

function mkdir_or_die() {
	# shellcheck disable=SC2174
	mkdir -m "$1" -p "$2" \
		|| die "Could not create directory '$2'"
}

function touch_or_die() {
	touch "$2" \
		|| die "Could not touch '$2'"
	chmod "$1" "$2" \
		|| die "Could not chmod '$2'"
}

# $1: root directory
# $@: command...
function gentoo_chroot() {
	if [[ $# -eq 1 ]]; then
		einfo "To later unmount all virtual filesystems, simply use umount -l ${1@Q}"
		gentoo_chroot "$1" /bin/bash --init-file <(echo 'init_bash')
	fi

	[[ ${EXECUTED_IN_CHROOT-false} == "false" ]] \
		|| die "Already in chroot"

	local chroot_dir="$1"
	shift

	# Bind repo directory to tmp
	bind_repo_dir

	# Copy resolv.conf
	einfo "Preparing chroot environment"
	install --mode=0644 /etc/resolv.conf "$chroot_dir/etc/resolv.conf" \
		|| die "Could not copy resolv.conf"

	# Mount virtual filesystems
	einfo "Mounting virtual filesystems"
	(
		mountpoint -q -- "$chroot_dir/proc" || mount -t proc /proc "$chroot_dir/proc" || exit 1
		mountpoint -q -- "$chroot_dir/run"  || {
			mount --rbind /run  "$chroot_dir/run" &&
			mount --make-rslave "$chroot_dir/run"; } || exit 1
		mountpoint -q -- "$chroot_dir/tmp"  || {
			mount --rbind /tmp  "$chroot_dir/tmp" &&
			mount --make-rslave "$chroot_dir/tmp"; } || exit 1
		mountpoint -q -- "$chroot_dir/sys"  || {
			mount --rbind /sys  "$chroot_dir/sys" &&
			mount --make-rslave "$chroot_dir/sys"; } || exit 1
		mountpoint -q -- "$chroot_dir/dev"  || {
			mount --rbind /dev  "$chroot_dir/dev" &&
			mount --make-rslave "$chroot_dir/dev"; } || exit 1
	) || die "Could not mount virtual filesystems"

	# Cache lsblk output, because it doesn't work correctly in chroot (returns almost no info for devices, e.g. empty uuids)
	cache_lsblk_output

	# Execute command
	einfo "Chrooting..."
	EXECUTED_IN_CHROOT=true \
		TMP_DIR="$TMP_DIR" \
		CACHED_LSBLK_OUTPUT="$CACHED_LSBLK_OUTPUT" \
		exec chroot -- "$chroot_dir" "$GENTOO_INSTALL_REPO_DIR/scripts/dispatch_chroot.sh" "$@" \
			|| die "Failed to chroot into '$chroot_dir'."
}

# CRUX starts the services listed in the SERVICES array of /etc/rc.conf (scripts in /etc/rc.d).
function enable_service() {
	local name="$1"
	[[ -e /etc/rc.conf ]] || die "/etc/rc.conf does not exist"
	if grep -E '^SERVICES=\(.*\)' /etc/rc.conf | grep -qE "[( ]${name}[) ]"; then
		return 0
	fi
	if grep -qE '^SERVICES=\(' /etc/rc.conf; then
		sed -i -E "s/^SERVICES=\((.*)\)/SERVICES=(\1 ${name})/" /etc/rc.conf \
			|| die "Could not enable the service '$name'"
	else
		echo "SERVICES=(${name})" >> /etc/rc.conf
	fi
}

# $1: KEY  $2: value (written as KEY=value, replacing an existing KEY= line)
function set_rc_conf() {
	local key="$1" value="$2"
	if grep -qE "^${key}=" /etc/rc.conf; then
		sed -i -E "s|^${key}=.*|${key}=${value}|" /etc/rc.conf \
			|| die "Could not set $key in /etc/rc.conf"
	else
		echo "${key}=${value}" >> /etc/rc.conf
	fi
}
