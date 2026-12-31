#!/bin/bash

set -e

# 避免 chroot 内 apt/dpkg 时 debconf 弹 Dialog/Readline 前端导致：
#   debconf: unable to initialize frontend: Dialog/Readline
#   Can not write log (Is /dev/pts mounted?) - posix_openpt (19: No such device)
# 这两个变量会被 chroot 继承，apt/dpkg/debconf 全部走非交互模式。
export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true

UUID=7dec5069-3524-4a8f-b838-ee00613cd30b

TARGET=target/burn
OUTPUT=output
mkdir -p ${OUTPUT}

# 烧录 U 盘也使用 5.15 内核：USB/SCSI/SD/MMC/ext4 全部内置，
# 不依赖 initrd 里的模块，也不需要识别厂商 4.3.3 的 UUID 逻辑。
KERNEL_DEB=${KERNEL_DEB:-assets/linux-image-5.15.227-ws215i_7_amd64.deb}
KERNEL_PKG=${KERNEL_PKG:-linux-image-5.15.227-ws215i}
KREL=${KREL:-5.15.227-ws215i}
INITRAMFS=${INITRAMFS:-assets/initramfs-empty.gz}
[ -f "$KERNEL_DEB" ] || { echo "缺少内核包 $KERNEL_DEB"; exit 1; }
[ -f "$INITRAMFS" ] || { echo "缺少 initramfs $INITRAMFS"; exit 1; }
KDEB=$(basename "$KERNEL_DEB")


# 上次运行若在卸载前失败，会残留挂载的 /dev /proc /sys；
# 先卸载再删除，否则 rm -rf 会遍历已挂载的 proc/sys 报 Operation not permitted
umount -R ${TARGET}/dev 2>/dev/null || true
umount -R ${TARGET}/proc 2>/dev/null || true
umount -R ${TARGET}/sys 2>/dev/null || true

rm -rf ${TARGET}
mkdir -p ${TARGET}/wisnuc

# 基于 Debian 13 (trixie) 构建烧录 U 盘的最小文件系统。
# USB 烧录盘本身也是一个包含完整 rootfs 的 Debian 运行系统，不只是 ramdisk。
# 国内镜像源（清华大学 TUNA HTTPS）：
#   - stage 1 在宿主机上下载 .deb，依赖宿主机自带 ca-certificates 做 TLS 校验；
#   - --include=ca-certificates 把 CA 包一并装进 chroot，这样后续 chroot 内
#     apt update / apt install 走 HTTPS 时不会因为 chroot 缺 CA 而握手失败。
debootstrap --variant=minbase --arch=amd64 --include=ca-certificates \
  trixie ${TARGET} https://mirrors.tuna.tsinghua.edu.cn/debian/

cp "$KERNEL_DEB" "${TARGET}/$KDEB"
cp "$INITRAMFS" ${TARGET}/initramfs-empty.gz

cp assets/imageburn.sh ${TARGET}/wisnuc

# debootstrap 会按命令行 URL 写一份 legacy /etc/apt/sources.list（只有 main 组件），
# 我们用 DEB822 格式的完整源（含 updates / security / non-free 等）覆盖它，
# 因此先删掉 debootstrap 写的那份，避免双源重复。
rm -f ${TARGET}/etc/apt/sources.list
mkdir -p ${TARGET}/etc/apt/sources.list.d
cat <<EOF > ${TARGET}/etc/apt/sources.list.d/debian.sources
Types: deb
URIs: https://mirrors.tuna.tsinghua.edu.cn/debian
Suites: trixie trixie-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: https://mirrors.tuna.tsinghua.edu.cn/debian-security
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

# 非交互安装：conffile 冲突时保留本地版本，避免 dpkg 停下来等输入
cat > ${TARGET}/etc/apt/apt.conf.d/99force-confold <<'EOF'
Dpkg::Options {
  "--force-confdef";
  "--force-confold";
};
EOF

# minbase 基础系统不会预建 /etc/systemd/network，需先创建
mkdir -p ${TARGET}/etc/systemd/network
cat <<EOF > ${TARGET}/etc/systemd/network/wired.network
[Match]
Name=en*
[Network]
DHCP=ipv4
EOF

# 临时 DNS（chroot 期间使用）：chroot 共享宿主网络命名空间，
# 直接复制宿主的 /etc/resolv.conf，避免硬编码 127.0.1.1 导致无法解析镜像源。
cp /etc/resolv.conf ${TARGET}/etc/resolv.conf

cat <<EOF > ${TARGET}/etc/hosts
127.0.0.1 localhost
127.0.1.1 wisnuc

# The following lines are desirable for IPv6 capable hosts
::1     localhost ip6-localhost ip6-loopback
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters
EOF

cat <<EOF > ${TARGET}/etc/hostname
wisnuc
EOF

cat <<EOF > ${TARGET}/lib/systemd/system/wisnuc-imageburn.service
[Unit]
Description=wisnuc ws215i imageburn

[Service]
Type=oneshot
ExecStart=/wisnuc/imageburn.sh

[Install]
WantedBy=multi-user.target
EOF

# chroot_setup
# bind /dev 只带过来 /dev/null /dev/console 等静态节点，不带 /dev/pts；
# 不挂 devpts 时个别包脚本会调 posix_openpt 报 (19: No such device)。
mkdir -p ${TARGET}/dev/pts
mount -o bind   /dev  ${TARGET}/dev
mount -t devpts devpts ${TARGET}/dev/pts
mount -t proc   proc  ${TARGET}/proc
mount -t sysfs  sys   ${TARGET}/sys

# chroot 构建期间禁止通过 invoke-rc.d 启动/重载系统服务。
# 否则 dbus / avahi-daemon 等包的 postinst 会尝试连 /run/dbus/system_bus_socket，
# 在 chroot 里打印 "Failed to connect to socket ..." 这种无害但吓人的日志。
# exit 101 = Debian Policy 规定的 "policy denied"，invoke-rc.d 看到就跳过。
# 注意：只拦截 invoke-rc.d，不影响 chroot 里的 `systemctl enable`（enable 只是写符号链接）。
cat <<EOF > ${TARGET}/usr/sbin/policy-rc.d
#!/bin/sh
exit 101
EOF
chmod +x ${TARGET}/usr/sbin/policy-rc.d

chroot ${TARGET} /bin/bash -c "apt update"
# systemd-sysv 提供 /sbin/init（-> /lib/systemd/systemd）。Debian 13 的 minbase
# 只装 systemd 本体、不装 systemd-sysv，缺了它内核会报
#   run-init: can't execute '/sbin/init': No such file or directory
# 导致烧录 U 盘根本无法启动。
# 烧录环境需要 fdisk / mkfs.ext4：Debian 13 minbase 不再包含它们，
# 缺了会导致 imageburn.sh 一执行就失败（旧版镜像刷机失败的原因之一）。
# udev 提供 udevadm，partprobe 通知内核重读分区表时要用到（缺失只是告警，
# 脚本会自己等待分区节点，但装上更干净）。
chroot ${TARGET} /bin/bash -c "apt -y install fdisk e2fsprogs parted systemd-sysv udev"
chroot ${TARGET} /bin/bash -c "dpkg -i $KDEB"
chroot ${TARGET} /bin/bash -c "apt-mark hold $KERNEL_PKG"

# this is not necessary, install kernel will update initramfs automatically
# chroot ${TARGET} /bin/bash -c "update-initramfs -u -k all"

if [ "$1" == "--debug" ] || [ "$1" == "-d" ]; then
  echo "install extra packages"
  # debug 模式下 enable systemd-resolved，需显式安装该子包（minbase 不默认装）
  chroot ${TARGET} /bin/bash -c "apt -y install sudo openssh-server net-tools iputils-ping parted vim systemd-resolved"
  chroot ${TARGET} /bin/bash -c "useradd wisnuc -b /home -m -s /bin/bash"
  chroot ${TARGET} /bin/bash -c "echo wisnuc:wisnuc | chpasswd"
  chroot ${TARGET} /bin/bash -c "adduser wisnuc sudo"
  chroot ${TARGET} /bin/bash -c "systemctl enable systemd-networkd"
  chroot ${TARGET} /bin/bash -c "systemctl enable systemd-resolved"
  # debug 镜像只用于启动调试（netconsole/SSH），绝不能自动刷机
  chroot ${TARGET} /bin/bash -c "systemctl disable wisnuc-imageburn 2>/dev/null || true"
else
  echo "skip extra packages and enable auto-burn"
  chroot ${TARGET} /bin/bash -c "systemctl enable wisnuc-imageburn"
fi

cp -f ${TARGET}/initramfs-empty.gz ${TARGET}/boot/initrd.img-$KREL
# u-boot 直接读 /boot/bzImage、/boot/ramdisk：保持软链形式，
# 与内核包 /etc/kernel/postinst.d 钩子的做法一致（相对软链，只在 /boot 内指来指去）
# 这样装好系统后 apt 升级内核时钩子只改指向即可，不会与真实文件副本脱节
ln -sfn vmlinuz-$KREL ${TARGET}/boot/bzImage
ln -sfn initrd.img-$KREL ${TARGET}/boot/ramdisk
# 5.15 内核 USB/SCSI/SD/MMC/ext4 全内置，root 直接用设备路径；
# 注意：没有 initramfs 时内核不认 root=UUID=，会一直停在
#   Waiting for root device UUID=...
# 板子上除 eMMC(mmcbblk0) 外只有这个 U 盘，固定为 /dev/sda1。
# 8250.nr_uarts=0 防止 8250 占用 0x3e8 与 PM51 vUART 冲突（imageburn 要写 /proc/BOARD_io）。
echo "console=tty0 console=ttyS0,115200 root=/dev/sda1 rootwait rw pci=nocrs panic=10 8250.nr_uarts=0" > ${TARGET}/boot/cmdline
echo "UUID=${UUID} / ext4 errors=remount-ro 0 1" > ${TARGET}/etc/fstab

chroot ${TARGET} /bin/bash -c "apt clean"

umount ${TARGET}/sys
umount ${TARGET}/proc
umount ${TARGET}/dev/pts
umount ${TARGET}/dev

rm -f ${TARGET}/"$KDEB" ${TARGET}/initramfs-empty.gz
rm -f ${TARGET}/etc/apt/apt.conf.d/99force-confold
# 移除 chroot 期间用的 policy-rc.d，避免最终镜像里带着它导致首次启动时服务无法被 init 脚本拉起
rm -f ${TARGET}/usr/sbin/policy-rc.d

if [ "$1" == "--debug" ] || [ "$1" == "-d" ]; then
  TARNAME=ws215i-debian13-rootfs-burn-base-debug.tar.gz
else
  TARNAME=ws215i-debian13-rootfs-burn-base.tar.gz
fi

echo "tar $OUTPUT/$TARNAME"
tar czf $OUTPUT/$TARNAME -C ${TARGET} .
 
echo "done"
