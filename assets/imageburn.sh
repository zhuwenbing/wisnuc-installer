#!/bin/bash
# ws215i 自动刷机脚本：把 /wisnuc 下的 eMMC rootfs 写入板载 eMMC
# 运行环境：从 U 盘启动的 Debian（5.15 内核，PM51 驱动提供 /proc/BOARD_io）
#
# 电源灯：0=灭 1=常亮 2=慢闪 3=快闪（PM51 固件实现）
# 普通开机一直慢闪，所以刷机脚本一开始就切到 3 快闪，用来判断脚本是否真的执行。
# 刷完常亮(1)，失败熄灭(0)。

IMGFILE=/wisnuc/ws215i-debian13-rootfs-emmc-base.tar.gz
LOG=/wisnuc/burn.log
MNT=/run/mmc

[ -w /wisnuc ] && exec >>"$LOG" 2>&1

led() { echo "PWR_LED $1" > /proc/BOARD_io 2>/dev/null || true; }
msg() { echo "[$(date '+%F %T')] $*"; echo "$*" > /dev/kmsg 2>/dev/null || true; }
fail() { msg "BURN FAILED: $*"; led 0; exit 1; }

# 同一张 U 盘刷成功后 tar 会被改名为 .done；再次从这张盘启动时保持常亮并退出，
# 避免出现“快闪后熄灭”，让人误以为刷机失败。
if [ -f "$IMGFILE.done" ] && [ ! -f "$IMGFILE" ]; then
	msg "=== already burned, nothing to do ==="
	led 1
	exit 0
fi

msg "=== burn start ==="
led 3

[ -f "$IMGFILE" ] || fail "tarball not found: $IMGFILE"

# 安全保护：当前根分区绝不能位于 eMMC，否则会写坏正在运行的系统
ROOTSRC=$(awk '$2=="/"{print $1}' /proc/mounts)
case "$ROOTSRC" in
	/dev/mmcblk*) fail "root is on eMMC ($ROOTSRC), refusing" ;;
esac
msg "root=$ROOTSRC"

for c in fdisk mkfs.ext4 partprobe tar dd; do
	command -v "$c" >/dev/null 2>&1 || fail "missing command: $c"
done

# 等 eMMC 枚举（5.15 全内置，通常 <1s，留足 30s）
i=0
while [ $i -lt 30 ] && [ ! -b /dev/mmcblk0 ]; do
	sleep 1
	i=$((i + 1))
done
[ -b /dev/mmcblk0 ] || fail "no /dev/mmcblk0"

msg "eMMC size: $(cat /sys/block/mmcblk0/size 2>/dev/null) sectors"

# 先把 142M 的镜像整块读到内存并校验，避免边读坏 U 盘边写 eMMC：
#  - U 盘不稳定时能在动 eMMC 之前就明确失败，而不是解包到一半卡住/刷坏
#  - 后续 mkfs/tar 不再与 U 盘 I/O 争用
MEM=/run/burnimg
msg "copy image to RAM"
mkdir -p "$MEM"
# 256M 对当前 170M 的 rootfs 足够；这里给到 384M，留出后续增大的余量
mount -t tmpfs -o size=384M tmpfs "$MEM" || fail "tmpfs mount failed"
timeout 300 cp "$IMGFILE" "$MEM/" || fail "read image from USB failed/timeout (USB stick unstable?)"
if [ -f /wisnuc/emmc.sha256 ]; then
	( cd "$MEM" && sha256sum -c /wisnuc/emmc.sha256 ) || fail "image sha256 mismatch (USB read corrupted)"
fi
TAR="$MEM/$(basename "$IMGFILE")"
msg "image loaded to RAM ok"

(
	set -e
	umount "$MNT" 2>/dev/null || true
	msg "wipe partition table"
	dd if=/dev/zero of=/dev/mmcblk0 bs=512 count=1024 conv=fsync
	partprobe /dev/mmcblk0 || true

	msg "create partition"
	(
		echo o
		echo n
		echo p
		echo 1
		echo
		echo
		echo w
	) | fdisk /dev/mmcblk0
	partprobe /dev/mmcblk0

	# fdisk 返回后分区节点可能稍有延迟
	i=0
	while [ $i -lt 10 ] && [ ! -b /dev/mmcblk0p1 ]; do
		sleep 1
		i=$((i + 1))
	done
	[ -b /dev/mmcblk0p1 ] || { msg "no /dev/mmcblk0p1"; exit 1; }

	msg "mkfs.ext4"
	# 必须关闭 64bit/metadata_csum 等新特性：设备自带的 u-boot（2015）不识别，
	# 否则刷完重启 u-boot 读不了新文件系统，会回落到旧系统或无法启动。
	mkfs.ext4 -F -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file /dev/mmcblk0p1
	mkdir -p "$MNT"
	mount /dev/mmcblk0p1 "$MNT"

	msg "untar rootfs onto eMMC"
	# 板子没有 RTC 电池，刷机系统时间可能早于 rootfs 文件的 mtime，
	# tar 会为每个文件打印 "time stamp ... is ... s in the future"，静音即可。
	tar xzf "$TAR" -C "$MNT" --warning=no-timestamp

	# 校验关键文件，避免解包不完整却当成成功
	[ -x "$MNT/sbin/init" ] || { msg "rootfs incomplete: no /sbin/init"; exit 1; }
	[ -f "$MNT/boot/cmdline" ] || { msg "rootfs incomplete: no /boot/cmdline"; exit 1; }

	sync
	umount "$MNT"
)

if [ $? -ne 0 ]; then
	fail "flash failed, see $LOG"
fi

msg "burn success"
led 1
# 防止同一张 U 盘再次启动时重复刷机
mv -f "$IMGFILE" "$IMGFILE.done" 2>/dev/null || true
sync
# 保持常亮，让人明确看到“刷完了”；需要断电时手动断电即可
