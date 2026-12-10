#!/bin/sh

TAG=$0

log() {
	logger -t "$TAG" "$1"
	echo "$TAG $1"
}

exists() {
	command -v "$1" >/dev/null 2>&1 || { log "ERROR: $1 not found"; return 1; }
}

power_on_selftest() {
	log "[STARTED] power on self test started!"
	exists systemctl || return 1
	for tool in nginx WebInterfaceServer swupdate count_von_count i6ls irma-monitoring; do
		for attempt in 1 2 3 4 5; do
			if state=$(systemctl show "$tool.service" -p ActiveState -p SubState \
				-p ActiveEnterTimestampMonotonic) &&
				printf '%s\n' "$state" | awk -F= '
					$1 == "ActiveState" { active = ($2 == "active") }
					$1 == "SubState" { running = ($2 == "running") }
					$1 == "ActiveEnterTimestampMonotonic" { started = $2 }
					END {
						getline uptime < "/proc/uptime"
						split(uptime, seconds, " ")
						now = seconds[1] * 1000000
						exit !(active && running && started > 0 && now - started >= 2000000)
					}'; then
				break
			fi
			if [ "$attempt" -eq 5 ]; then
				log "[FAILED] $tool is not running stably for at least 2 seconds"
				return 1
			fi
			log "Retry $attempt waiting for $tool to run for at least 2 seconds"
			sleep 1
		done
		log "[PASSED] $tool"
	done
	log "[PASSED] power on self test"
	return 0
}

get_firmware_bootpath() {
	if grep -q 'linuxboot_b\|firmware_b' /proc/cmdline; then
		CUR_FITIMAGE_DEV=/dev/mmcblk2p3
		ALT_FITIMAGE_DEV=/dev/mmcblk2p2
		CUR_FW_SUFFIX="b"
		ALT_FW_SUFFIX="a"
	else
		CUR_FITIMAGE_DEV=/dev/mmcblk2p2
		ALT_FITIMAGE_DEV=/dev/mmcblk2p3
		CUR_FW_SUFFIX="a"
		ALT_FW_SUFFIX="b"
	fi
}

update_alternative_firmware() {
	err=0
	log "Start updating alternative firmware: $ALT_FW_SUFFIX"

	# Update alternative fitImage partition
	mkdir /tmp/cur_fitimage_dev /tmp/alt_fitimage_dev
	mount -t vfat -o ro "$CUR_FITIMAGE_DEV" /tmp/cur_fitimage_dev
	mount -t vfat -o noatime "$ALT_FITIMAGE_DEV" /tmp/alt_fitimage_dev
	cp /tmp/cur_fitimage_dev/fitImage.signed /tmp/alt_fitimage_dev/fitImage.signed || \
		{ log "Error: Failed to copy alternative fitImage"; err=1; }
	umount /tmp/cur_fitimage_dev /tmp/alt_fitimage_dev
	rm -r /tmp/cur_fitimage_dev /tmp/alt_fitimage_dev
	[ "$err" -eq 0 ] || return "$err"

	# Resize the rootfs volume before copying
	# Read new volume size from current rootfs volume (trim leading spaces from lvs output), compare with size of alternative rootfs volume
	new_size=$(lvs "/dev/mapper/irma6lvm-rootfs_${CUR_FW_SUFFIX}" -o LV_SIZE --noheadings --units B --nosuffix | sed 's/^ *//g')
	alt_size=$(lvs "/dev/mapper/irma6lvm-rootfs_${ALT_FW_SUFFIX}" -o LV_SIZE --noheadings --units B --nosuffix | sed 's/^ *//g')

	# Resize alternate rootfs volume
	if [ "$new_size" != "$alt_size" ]; then
		lvresize --autobackup n --force --yes --quiet -L "$new_size"B "/dev/mapper/irma6lvm-rootfs_${ALT_FW_SUFFIX}" 2> /dev/null || \
			{ log "Error: Failed to resize alternative rootfs volume"; err=1; }
	fi
	vgmknodes

	[ "$err" -eq 0 ] || return "$err"

	# Update alternative rootfs and rootfs hashtree volumes
	dd if="/dev/mapper/irma6lvm-rootfs_${CUR_FW_SUFFIX}" of="/dev/mapper/irma6lvm-rootfs_${ALT_FW_SUFFIX}" bs=10M >/dev/null 2>&1 || \
		{ log "Error: Failed to copy alternative rootfs"; err=1; return "$err"; }
	dd if="/dev/mapper/irma6lvm-rootfs_${CUR_FW_SUFFIX}_hash" of="/dev/mapper/irma6lvm-rootfs_${ALT_FW_SUFFIX}_hash" bs=10M >/dev/null 2>&1 || \
		{ log "Error: Failed to copy alternative rootfs hash device"; err=1; return "$err"; }

	# Update alternative roothash.signature
	mount -t vfat -o noatime /dev/mapper/irma6lvm-keystore /mnt/keystore
	cp "/mnt/keystore/rootfs_${CUR_FW_SUFFIX}_roothash.signature" "/mnt/keystore/rootfs_${ALT_FW_SUFFIX}_roothash.signature" || \
		{ log "Error: Failed to copy alternative roothash.signature"; err=1; }

	# Update lastly the roothash, which is used as parameter verify if the alt rootfs needs to be updated
	cp "/mnt/keystore/rootfs_${CUR_FW_SUFFIX}_roothash" "/mnt/keystore/rootfs_${ALT_FW_SUFFIX}_roothash" || \
		{ log "Error: Failed to copy alternative roothash"; err=1; }
	umount /mnt/keystore
	sync

	return "$err";
}

# open userdata A or B
# $1: "a" or "b"
decrypt_userdata_volume(){
	keyctl link @us @s # link user session key to session for systemd dmsetup
	dmsetup create decrypted-irma6lvm-userdata_"$1" --table \
		"0 $(blockdev --getsz /dev/mapper/irma6lvm-userdata_"$1") \
		crypt capi:tk(cbc(aes))-plain :64:logon:logkey: 0 /dev/mapper/irma6lvm-userdata_$1 0 1 sector_size:4096"
	return "$?"
}

# close userdata A or B
# $1: "a" or "b"
close_userdata_volume(){
	sleep 1 # workaround for removing without busy errors
	dmsetup remove decrypted-irma6lvm-userdata_"$1"
}

update_alternative_userdata(){
	log "Synchronizing config from ${CUR_FW_SUFFIX} to ${ALT_FW_SUFFIX}"

	if ! decrypt_userdata_volume ${ALT_FW_SUFFIX}; then
		return 1
	fi

	err=0
	# sync userdata A and B
	USERDATA_MOUNTP="/tmp/userdata_${ALT_FW_SUFFIX}"
	mkdir -p $USERDATA_MOUNTP
	mount -t ext4 /dev/mapper/decrypted-irma6lvm-userdata_${ALT_FW_SUFFIX} $USERDATA_MOUNTP || err=1
	rsync -a --delete /mnt/iris/ $USERDATA_MOUNTP || err=1
	sync
	umount $USERDATA_MOUNTP
	rm -rf $USERDATA_MOUNTP

	close_userdata_volume ${ALT_FW_SUFFIX}

	return "$err"
}

# return values
# 0: update required
# 1: update not required
is_alt_fw_update_required() {
	ret=1

	# Alternative firmware needs an update if roothash differs
	mount -t vfat -o ro /dev/mapper/irma6lvm-keystore /mnt/keystore
	if ! cmp -s /mnt/keystore/rootfs_a_roothash /mnt/keystore/rootfs_b_roothash; then
		ret=0
	fi
	umount /mnt/keystore
	return "$ret"
}

reset_uboot_envs() {
	TMP_ENV_FILE="/tmp/reset_update_envs"

	# Always set firmware to the current one
	# Default to firmware=0 if value is invalid
	grep -q 'linuxboot_b\|firmware_b' /proc/cmdline && firmware=1 || firmware=0
	printf "bootcount=0\nupgrade_available=\nustate=\nfirmware=%s\n" "$firmware" > "$TMP_ENV_FILE"

	# Use a temp file to write u-boot-env's in one go
	fw_setenv -s "$TMP_ENV_FILE"
	rm "$TMP_ENV_FILE"
}

update_security_report(){
	# update the security report since synced A/B partitions are a security requirement
	/usr/bin/security-check.sh
	log "Security report updated"
}

revert_update(){
	if [ -z "$BOOTLIMIT" ]; then
		BOOTLIMIT=$(fw_printenv bootlimit | awk -F'=' '{print $2}')
	fi
	fw_setenv bootcount "$BOOTLIMIT" # bootcount will be bootlimit + 1 after reboot and fallback
}

start_confirmation_test(){
	configuration="/mnt/iris/irma6webserver/enable_update_test"

	if [ -f "$configuration" ] && ! wait_for_confirmation; then
		revert_update; /sbin/reboot; exit 0;
	fi

	finalize_update
}

wait_for_confirmation(){
	CONFIRMATION_PIPE="/tmp/update_confirmation"
	rm -f "$CONFIRMATION_PIPE" # clean pipe
	mkfifo "$CONFIRMATION_PIPE"
	chown irma_webserver "$CONFIRMATION_PIPE" # share pipe with webserver
	log "Waiting for update response..."
	while true
	do
		if read -r line <$CONFIRMATION_PIPE; then
			log "Response received: $line"
			if [ "$line" = 'confirmed' ]; then
				rm -f "$CONFIRMATION_PIPE"
				return 0
			elif [ "$line" = 'rejected' ]; then
				rm -f "$CONFIRMATION_PIPE"
				return 1
			fi
		fi
	done
	return 0
}

finalize_update(){
	# Run reset_uboot_envs first to avoid switching back 
	# to the old firmware in the case of a perfectly timed power cut
	# start_alt_fw_update can be executed on the following boots
	reset_uboot_envs

	remove_userdata_sync_flag
	start_alt_fw_update
}

start_alt_fw_update(){
	if is_alt_fw_update_required; then
		if update_alternative_firmware; then
			sync
			log "Alternative firmware update successful"
		else
			log "Alternative firmware update failed"
		fi
	fi

	# config/userdata is always synced, in case of rootfs with the same roothash
	# copy only necessary files using rsync 
	if update_alternative_userdata; then
		log "Alternative config update successful"
	else
		log "Alternative config update failed"
	fi

	# clear lock file
	rm -f "$LOCK_FILE"

	update_security_report
}

remove_userdata_sync_flag(){
	# allow A/B config synchronization in initramfs
	SYNC_FILE="/mnt/iris/userdata_synced"
	rm -f $SYNC_FILE
}


# skip on NFS boot to avoid unecessary reboots
if findmnt / -t nfs4 > /dev/null; then
	log "skipped because of NFS boot"
	exit 0
fi

get_firmware_bootpath

# Check if everything is still ok after update on reboot
PENDING_UPDATE=$(fw_printenv upgrade_available | awk -F'=' '{print $2}')

LOCK_FILE="/tmp/power_on_selftest.lock"
touch "$LOCK_FILE" # lock file is removed in start_alt_fw_update() or by reboot

if [ "$PENDING_UPDATE" = "1" ]; then
	BOOTCOUNT=$(fw_printenv bootcount | awk -F'=' '{print $2}')
	BOOTLIMIT=$(fw_printenv bootlimit | awk -F'=' '{print $2}')
	USTATE=$(fw_printenv ustate | awk -F'=' '{print $2}')

	if [ "$BOOTCOUNT" -le "$BOOTLIMIT" ] && [ "$USTATE" = 2 ] ; then
		# test new firwmare
		power_on_selftest || { /sbin/reboot; exit 1; }
		start_confirmation_test &
	else
		# on fallback always reset
		log "Update failed: booted on fallback firmware: $CUR_FW_SUFFIX"
		finalize_update &
	fi
else
	# Check if alternative firmware update is needed
	start_alt_fw_update &
fi
