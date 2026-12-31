#!/bin/bash

set -e

# 避免 chroot 内 apt/dpkg 时 debconf 弹 Dialog/Readline 前端导致：
#   debconf: unable to initialize frontend: Dialog/Readline
#   Can not write log (Is /dev/pts mounted?) - posix_openpt (19: No such device)
# 这两个变量会被 chroot 继承，apt/dpkg/debconf 全部走非交互模式。
export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true

TARGET=target/emmc
OUTPUT=output
mkdir -p ${OUTPUT}

# ws215i 5.15 内核（自编，见 https://github.com/zhuwenbing/ws215i-kernel-5.15）
# 可用环境变量覆盖，便于升级内核版本
KERNEL_DEB=${KERNEL_DEB:-assets/linux-image-5.15.227-ws215i_7_amd64.deb}
KERNEL_PKG=${KERNEL_PKG:-linux-image-5.15.227-ws215i}
KREL=${KREL:-5.15.227-ws215i}
INITRAMFS=${INITRAMFS:-assets/initramfs-boot.gz}
[ -f "$KERNEL_DEB" ] || { echo "缺少内核包 $KERNEL_DEB"; exit 1; }
[ -f "$INITRAMFS" ] || { echo "缺少 initramfs $INITRAMFS"; exit 1; }
KDEB=$(basename "$KERNEL_DEB")

# 上次运行若在卸载前失败，会残留挂载的 /dev /proc /sys；
# 先卸载再删除，否则 rm -rf 会遍历已挂载的 proc/sys 报 Operation not permitted
umount -R ${TARGET}/dev 2>/dev/null || true
umount -R ${TARGET}/proc 2>/dev/null || true
umount -R ${TARGET}/sys 2>/dev/null || true

rm -rf ${TARGET}
mkdir -p ${TARGET}

# 基于 Debian 13 (trixie) 构建 ws215i 的基础 rootfs。
# debootstrap 会在 ${TARGET} 内创建最小基础系统（含 systemd），
# 随后 chroot 安装其余软件包和 ws215i 定制内核。
# 国内镜像源（清华大学 TUNA HTTPS）：
#   - stage 1 在宿主机上下载 .deb，依赖宿主机自带 ca-certificates 做 TLS 校验；
#   - --include=ca-certificates 把 CA 包一并装进 chroot，这样后续 chroot 内
#     apt update / apt install 走 HTTPS 时不会因为 chroot 缺 CA 而握手失败。
debootstrap --variant=minbase --arch=amd64 --include=ca-certificates \
  trixie ${TARGET} https://mirrors.tuna.tsinghua.edu.cn/debian/
cp "$KERNEL_DEB" "${TARGET}/$KDEB"
cp "$INITRAMFS" ${TARGET}/initramfs-boot.gz

# debootstrap 会按命令行 URL 写一份 legacy /etc/apt/sources.list（只有 main 组件），
# 我们用 DEB822 格式的完整源（含 updates / security / non-free 等）覆盖它，
# 因此先删掉 debootstrap 写的那份，避免双源重复。
rm -f ${TARGET}/etc/apt/sources.list
mkdir -p ${TARGET}/etc/apt/sources.list.d
cp assets/debian.sources ${TARGET}/etc/apt/sources.list.d/debian.sources

# 非交互安装：遇到 conffile 冲突时自动保留本地版本，否则 dpkg 会停下来等输入
# （例如本脚本预先写好的 /etc/systemd/timesyncd.conf 与包内版本冲突）
cat > ${TARGET}/etc/apt/apt.conf.d/99force-confold <<'EOF'
Dpkg::Options {
  "--force-confdef";
  "--force-confold";
};
EOF

touch ${TARGET}/etc/firstboot

# 镜像默认主机名都是 wisnuc，多台设备在同一网络会重名。
# 首次启动按第一块有线网卡 MAC 后 4 位生成唯一主机名，如 ws215i-a1b2。
mkdir -p ${TARGET}/usr/local/sbin
cat <<'EOF' > ${TARGET}/usr/local/sbin/wisnuc-set-hostname.sh
#!/bin/bash
IFACE=eth0
[ -e /sys/class/net/$IFACE ] || IFACE=$(ls /sys/class/net | grep -E '^(eth|enp|eno)' | head -n1)
[ -z "$IFACE" ] && exit 0
SUFFIX=$(tr -d ':' < /sys/class/net/$IFACE/address | tail -c 5)
[ -z "$SUFFIX" ] && exit 0
NEW="ws215i-$SUFFIX"
hostnamectl set-hostname "$NEW"
if grep -q '^127.0.1.1' /etc/hosts; then
  sed -i "s/^127\.0\.1\.1.*/127.0.1.1 $NEW/" /etc/hosts
else
  echo "127.0.1.1 $NEW" >> /etc/hosts
fi
EOF
chmod 755 ${TARGET}/usr/local/sbin/wisnuc-set-hostname.sh

cat <<EOF > ${TARGET}/lib/systemd/system/wisnuc-firstboot.service
[Unit]
Description=Wisnuc First Boot
Conflicts=shutdown.target
ConditionPathExists=/etc/firstboot

[Service]
Type=oneshot
# 首次启动生成唯一主机名（ws215i-<MAC 后 4 位>）
ExecStartPre=/usr/local/sbin/wisnuc-set-hostname.sh
# localectl does not work even in login shell
ExecStartPre=/usr/bin/timedatectl set-timezone "Asia/Shanghai"
ExecStart=/usr/bin/timedatectl set-ntp true
ExecStartPost=/bin/rm /etc/firstboot

[Install]
WantedBy=multi-user.target
EOF

cat <<EOF > ${TARGET}/etc/systemd/timesyncd.conf
#  This file is part of systemd.
#
#  systemd is free software; you can redistribute it and/or modify it
#  under the terms of the GNU Lesser General Public License as published by
#  the Free Software Foundation; either version 2.1 of the License, or
#  (at your option) any later version.
#
# Entries in this file show the compile time defaults.
# You can change settings by editing this file.
# Defaults can be restored by simply deleting this file.
#
# See timesyncd.conf(5) for details.

[Time]
# 板子没有 RTC 电池（RTC 停在 2013），开机后靠 NTP 校正时间。
# 默认的 ntp.debian.org 在部分网络不可达，这里显式配国内源。
NTP=ntp.aliyun.com ntp1.aliyun.com ntp2.aliyun.com cn.pool.ntp.org
FallbackNTP=ntp.aliyun.com cn.pool.ntp.org ntp.debian.org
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
# 直接复制宿主的 /etc/resolv.conf，避免硬编码 127.0.1.1
# （那是 Ubuntu 16.04 的 systemd-resolved stub，现代宿主上不生效）。
# 该文件在脚本末尾会被替换为 systemd-resolved 的符号链接（用于最终镜像）。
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
# Debian 13 中 systemd-resolved / systemd-timesyncd 是独立子包，minbase 不默认安装，需显式装上
# （否则 systemd-resolved.service unit 不存在，enable 会失败；timesyncd 供 firstboot 的 set-ntp 使用）
# systemd-sysv 提供 /sbin/init（-> /lib/systemd/systemd）。Debian 13 的 minbase
# 不保证安装它，显式安装以免 eMMC rootfs 缺少 init 无法启动。
# 统一使用 --no-install-recommends：本机是精简 NAS 系统，Recommends 里的
# xauth、libnss-mdns、udisks2-* 等插件用不到，装进来只占空间和内存。
chroot ${TARGET} /bin/bash -c "apt -y --no-install-recommends install sudo initramfs-tools openssh-server parted tzdata net-tools iputils-ping systemd-resolved systemd-timesyncd systemd-sysv"
chroot ${TARGET} /bin/bash -c "apt -y --no-install-recommends install avahi-daemon avahi-utils udisks2"
# dialog / libterm-readline-perl-perl：提供 debconf 的 Dialog 和 Readline 前端。
# 精简系统缺它们时，每次 apt 升级都会打印
#   debconf: unable to initialize frontend: Dialog/Readline ...
# 虽然不是错误，但容易被误认为失败。
chroot ${TARGET} /bin/bash -c "apt -y --no-install-recommends install dialog libterm-readline-perl-perl"
# zram：用压缩内存做 swap，避免 eMMC 承受 swap 的 4K 随机写。
# 内核已开启 CONFIG_ZRAM/CONFIG_ZSMALLOC。
# 注意：本项目内核只编了 lzo/lzo-rle 后端（CONFIG_ZRAM_BACKEND_FORCE_LZO=y），
# 这里写 zstd 会让 zram-generator 在启动时报 "algorithm not recognised" 警告。
chroot ${TARGET} /bin/bash -c "apt -y --no-install-recommends install systemd-zram-generator"
cat > ${TARGET}/etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = min(ram / 2, 1024)
compression-algorithm = lzo-rle
swap-priority = 100
EOF
cat > ${TARGET}/etc/sysctl.d/99-zram.conf <<'EOF'
# zram 场景用高 swappiness，优先压缩内存而不是丢弃页缓存
vm.swappiness = 100
EOF
# 日志只由 journald 负责（不再安装 rsyslog，避免重复写 /var/log/syslog）：
# 预建 /var/log/journal 并显式 Storage=persistent，否则 journald 默认按 auto
# 判断，没有该目录时只写内存，重启后历史日志全丢（journalctl -b -1 查不到上次启动）。
mkdir -p ${TARGET}/var/log/journal
cat > ${TARGET}/etc/systemd/journald.conf <<'EOF'
[Journal]
Storage=persistent
SystemMaxUse=100M
SystemMaxFileSize=10M
EOF
# fake-hwclock：关机时保存时间、开机时恢复。板子没有 RTC 电池，
# 否则每次开机时间都回到 2013，NTP 同步前会出现
#   mount: your fstab has been modified ...
chroot ${TARGET} /bin/bash -c "apt -y install fake-hwclock"

chroot ${TARGET} /bin/bash -c "useradd wisnuc -b /home -m -s /bin/bash"
chroot ${TARGET} /bin/bash -c "echo wisnuc:wisnuc | chpasswd"
chroot ${TARGET} /bin/bash -c "adduser wisnuc sudo"

# 安装自编 ws215i 5.15 内核并 hold，避免被后续 apt 升级/替换掉。
# Debian 13 没有 Ubuntu 的 linux-image-generic/linux-headers-generic meta 包
# （debootstrap minbase 也不安装 meta 内核），因此直接 hold 定制内核包本身。
chroot ${TARGET} /bin/bash -c "dpkg -i $KDEB"
chroot ${TARGET} /bin/bash -c "apt-mark hold $KERNEL_PKG"

# This does not work in chroot-ed environment.
# chroot ${TARGET} /bin/bash -c "timedatectl timedatectl set-timezone Asia/Shanghai"
# see https://wiki.archlinux.org/index.php/time
# This does not work either.
# chroot ${TARGET} /bin/bash -c "ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime"

chroot ${TARGET} /bin/bash -c "systemctl enable systemd-networkd"
chroot ${TARGET} /bin/bash -c "systemctl enable systemd-resolved"
chroot ${TARGET} /bin/bash -c "systemctl enable fake-hwclock 2>/dev/null || true"
chroot ${TARGET} /bin/bash -c "systemctl enable wisnuc-firstboot"

# 风扇/电源灯温控 + 硬件看门狗（PM51）
mkdir -p ${TARGET}/usr/local/sbin ${TARGET}/etc/systemd/system
install -m 0755 assets/ws215i-fan.sh ${TARGET}/usr/local/sbin/ws215i-fan.sh
install -m 0644 assets/ws215i-fan.service ${TARGET}/etc/systemd/system/ws215i-fan.service
mkdir -p ${TARGET}/etc/systemd/system.conf.d
install -m 0644 assets/10-watchdog.conf ${TARGET}/etc/systemd/system.conf.d/10-watchdog.conf
chroot ${TARGET} /bin/bash -c "systemctl enable ws215i-fan"
# coretemp 是模块，开机自动加载后才能读 CPU 温度供风扇守护使用
echo coretemp >> ${TARGET}/etc/modules
# samba/minidlna 不再安装，故无需（也无法）禁用其服务

# 用最小的 busybox initramfs 覆盖 deb postinst 生成的大 initrd：
# MMC/SATA/ext4 均编译进内核，这个 initrd 已在实机验证。
cp -f ${TARGET}/initramfs-boot.gz ${TARGET}/boot/initrd.img-$KREL
# u-boot 直接读 /boot/bzImage、/boot/ramdisk：保持软链形式，
# 与内核包 /etc/kernel/postinst.d 钩子的做法一致（相对软链，只在 /boot 内指来指去）
# 这样装好系统后 apt 升级内核时钩子只改指向即可，不会与真实文件副本脱节
ln -sfn vmlinuz-$KREL ${TARGET}/boot/bzImage
ln -sfn initrd.img-$KREL ${TARGET}/boot/ramdisk
# rw pci=nocrs 必需；8250.nr_uarts=0 防止 8250 占用 0x3e8 与 PM51 vUART 冲突
echo "console=tty0 console=ttyS0,115200 root=/dev/mmcblk0p1 rootwait rw pci=nocrs panic=10 8250.nr_uarts=0" > ${TARGET}/boot/cmdline
echo "/dev/mmcblk0p1 / ext4 noatime,errors=remount-ro 0 1" > ${TARGET}/etc/fstab

# 首次开机的 fake-hwclock 没有历史时间可恢复，预先写入构建时间，
# 避免系统时间停在 2013；之后由 timesyncd 校正。
date '+%Y-%m-%d %H:%M:%S' > ${TARGET}/etc/fake-hwclock.data

chroot ${TARGET} /bin/bash -c "apt clean"

umount ${TARGET}/sys
umount ${TARGET}/proc
umount ${TARGET}/dev/pts
umount ${TARGET}/dev

rm -f ${TARGET}/"$KDEB" ${TARGET}/initramfs-boot.gz
rm -f ${TARGET}/etc/apt/apt.conf.d/99force-confold
# 移除 chroot 期间用的 policy-rc.d，避免最终镜像里带着它导致首次启动时服务无法被 init 脚本拉起
rm -f ${TARGET}/usr/sbin/policy-rc.d

# remove resolv.conf used in chroot
rm ${TARGET}/etc/resolv.conf
# create symbolic link as systemd-resolved requires.
ln -sf /run/systemd/resolve/resolv.conf ${TARGET}/etc/resolv.conf

tar czf ${OUTPUT}/ws215i-debian13-rootfs-emmc-base.tar.gz -C ${TARGET} .

echo done
