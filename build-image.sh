#!/bin/bash

# this cannot be used for fdisk will fail
# set -e

UUID=7dec5069-3524-4a8f-b838-ee00613cd30b
MNT=tmp/mnt
TMP=tmp/imagify
OUTPUT=output
mkdir -p ${OUTPUT}

# --- 自愈 /dev（VMware/精简环境可能未正确填充 /dev 设备节点）---
# build-image 依赖 /dev/zero（dd 建镜像）与 loop 设备（losetup/mount），
# 以下在 root 下自动补齐，避免依赖手工操作。
# 1) /dev/zero 缺失则补建（/dev 支持设备节点时 mknod 即可；否则尝试挂 devtmpfs）
if [ ! -e /dev/zero ]; then
  echo "WARN: /dev/zero 缺失，尝试自动补建设备节点"
  mknod /dev/zero c 1 5 2>/dev/null || true
  if [ ! -e /dev/zero ]; then
    mount -t devtmpfs none /dev 2>/dev/null || true
    [ -e /dev/zero ] || mknod /dev/zero c 1 5 2>/dev/null || true
  fi
fi
# 2) 加载 loop 模块（max_part 使分区节点 /dev/loopNpM 自动出现）
modprobe loop max_part=8 2>/dev/null || true
# 3) 确保 losetup 依赖的设备节点存在
[ -e /dev/loop-control ] || mknod /dev/loop-control c 10 237 2>/dev/null || true
[ -e /dev/loop0 ] || mknod /dev/loop0 b 7 0 2>/dev/null || true
[ -e /dev/loop1 ] || mknod /dev/loop1 b 7 1 2>/dev/null || true

# 前置检查：build-image 硬性依赖 loop device、完整 /dev 和 mount 能力，
# 在容器/受限宿主上不可用，提前给出明确报错而不是一路失败。
if [ ! -e /dev/zero ]; then
  echo "ERROR: /dev/zero 不存在，当前 /dev 不完整。" >&2
  echo "  build-image.sh 需要 loop device 和 mount 能力，" >&2
  echo "  请在物理机/虚拟机（或 --privileged 且加载 loop 模块的容器）上运行。" >&2
  exit 1
fi
if ! losetup -f >/dev/null 2>&1; then
  echo "ERROR: 无法分配 loop 设备，当前环境不支持。" >&2
  echo "  build-image.sh 依赖 loop device（losetup）创建镜像，" >&2
  echo "  请在物理机/虚拟机（或 --privileged 且加载 loop 模块的容器）上运行。" >&2
  exit 1
fi
command -v tree >/dev/null 2>&1 || echo "WARN: 未安装 tree，仅影响最后的目录树打印（可选：apt install tree）"

mkdir -p tmp
rm -rf $TMP
mkdir $TMP

echo "argument $1"

if [ "$1" == "--debug" ] || [ "$1" == "-d" ]; then
  COUNT=2048
  IMAGEFILE=tmp/imagefile-debug
else
  COUNT=1024
  IMAGEFILE=tmp/imagefile
fi

losetup -d /dev/loop0 2>/dev/null || true

rm -rf $TMP
mkdir -p $TMP
mkdir -p $MNT

echo "create $IMAGEFILE"
rm -rf $IMAGEFILE
dd if=/dev/zero of=$IMAGEFILE bs=1M count=${COUNT}

echo "set up loop device"
losetup /dev/loop0 $IMAGEFILE 

echo "fdisk"
(
echo o # Create a new empty DOS partition table
echo n # Add a new partition
echo p # Primary partition
echo 1 # Partition number
echo   # First sector (Accept default: 1)
echo   # Last sector (Accept default: varies)
echo w # Write changes
) | fdisk /dev/loop0

echo "partprobe"
partprobe /dev/loop0

echo "make ext4 file system"
# -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file：关闭现代 e2fsprogs(>=1.47)
# 默认开启、但 2015 年的 u-boot ext4 驱动不识别的新特性（64bit / metadata_csum 等）。
# 否则 u-boot 会认为分区“不是文件系统”，U 盘启动失败并回落到 eMMC。
mkfs.ext4 -U $UUID -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file /dev/loop0p1

echo "mount"
mount -t ext4 /dev/loop0p1 $MNT

if [ "$1" == "--debug" ] || [ "$1" == "-d" ]; then
  echo "untar $OUTPUT/ws215i-debian13-rootfs-burn-base-debug.tar.gz" 
  tar xzf $OUTPUT/ws215i-debian13-rootfs-burn-base-debug.tar.gz -C $MNT
else
  echo "untar $OUTPUT/ws215i-debian13-rootfs-burn-base.tar.gz" 
  tar xzf $OUTPUT/ws215i-debian13-rootfs-burn-base.tar.gz -C $MNT
fi

echo "cp $OUTPUT/ws215i-debian13-rootfs-emmc-base.tar.gz" 
cp $OUTPUT/ws215i-debian13-rootfs-emmc-base.tar.gz ${MNT}/wisnuc
# 供 imageburn.sh 在写 eMMC 前校验从 U 盘读入内存的镜像完整性
( cd ${MNT}/wisnuc && sha256sum ws215i-debian13-rootfs-emmc-base.tar.gz > emmc.sha256 )

sync
umount $MNT || { echo "ERROR: 卸载 ${MNT} 失败，镜像可能未完全同步，已中止（请勿烧录未校验镜像）" >&2; exit 1; }
losetup -d /dev/loop0 2>/dev/null || true

# 成品校验：重新挂载镜像根分区并跑 e2fsck，确保烧录出去的 ext4 干净一致。
# 避免因卸载/loop 时序问题把“未完全同步”的镜像烧到 U 盘后被识别为损坏。
echo "verify image filesystem (e2fsck -fp)"
losetup /dev/loop0 $IMAGEFILE || { echo "ERROR: 无法重新绑定 loop 做校验，已中止" >&2; exit 1; }
partprobe /dev/loop0 2>/dev/null || true
[ -e /dev/loop0p1 ] || partx -a /dev/loop0 2>/dev/null || true
sleep 1
if e2fsck -fp /dev/loop0p1; then
  echo "OK: 根分区文件系统干净一致，可安全烧录"
else
  echo "WARN: e2fsck 返回非 0，请检查上方输出（文件系统存在需要手动修复的问题）" >&2
fi
losetup -d /dev/loop0 2>/dev/null || true
sync

# for append build timestamp
# date +"%y%m%d-%H%M%S" -> 180104-164540
TIMESTAMP=$(date +"%y%m%d-%H%M%S")

if [ "$1" == "--debug" ] || [ "$1" == "-d" ]; then
  FILENAME=ws215i-debian13-build-${TIMESTAMP}-debug.img
else
  FILENAME=ws215i-debian13-build-${TIMESTAMP}.img
fi

mv $IMAGEFILE $OUTPUT/$FILENAME

echo "$OUTPUT/$FILENAME successfully created"

tree $OUTPUT -L 3
