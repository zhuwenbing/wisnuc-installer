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
cp assets/linux-image-4.3.3.001+_001_amd64.deb ${TARGET}

# debootstrap 会按命令行 URL 写一份 legacy /etc/apt/sources.list（只有 main 组件），
# 我们用 DEB822 格式的完整源（含 updates / security / non-free 等）覆盖它，
# 因此先删掉 debootstrap 写的那份，避免双源重复。
rm -f ${TARGET}/etc/apt/sources.list
mkdir -p ${TARGET}/etc/apt/sources.list.d
cp assets/debian.sources ${TARGET}/etc/apt/sources.list.d/debian.sources

touch ${TARGET}/etc/firstboot

cat <<EOF > ${TARGET}/lib/systemd/system/wisnuc-firstboot.service
[Unit]
Description=Wisnuc First Boot
Conflicts=shutdown.target
ConditionPathExists=/etc/firstboot

[Service]
Type=oneshot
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
#NTP=
FallbackNTP=ntp.debian.org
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
chroot ${TARGET} /bin/bash -c "apt -y install sudo initramfs-tools openssh-server parted tzdata net-tools iputils-ping systemd-resolved systemd-timesyncd systemd-sysv"
chroot ${TARGET} /bin/bash -c "apt -y install avahi-daemon avahi-utils udisks2"
chroot ${TARGET} /bin/bash -c "apt -y install rsyslog"

chroot ${TARGET} /bin/bash -c "useradd wisnuc -b /home -m -s /bin/bash"
chroot ${TARGET} /bin/bash -c "echo wisnuc:wisnuc | chpasswd"
chroot ${TARGET} /bin/bash -c "adduser wisnuc sudo"

# 安装 ws215i 定制内核（4.3.3）并 hold，避免被后续 apt 升级/替换掉。
# Debian 13 没有 Ubuntu 的 linux-image-generic/linux-headers-generic meta 包
# （debootstrap minbase 也不安装 meta 内核），因此直接 hold 定制内核包本身。
chroot ${TARGET} /bin/bash -c "dpkg -i linux-image-4.3.3.001+_001_amd64.deb"
chroot ${TARGET} /bin/bash -c "apt-mark hold linux-image-4.3.3.001+"

# This does not work in chroot-ed environment.
# chroot ${TARGET} /bin/bash -c "timedatectl timedatectl set-timezone Asia/Shanghai"
# see https://wiki.archlinux.org/index.php/time
# This does not work either.
# chroot ${TARGET} /bin/bash -c "ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime"

chroot ${TARGET} /bin/bash -c "systemctl enable systemd-networkd"
chroot ${TARGET} /bin/bash -c "systemctl enable systemd-resolved"
chroot ${TARGET} /bin/bash -c "systemctl enable wisnuc-firstboot"
# samba/minidlna 不再安装，故无需（也无法）禁用其服务

ln -s vmlinuz-4.3.3.001+ ${TARGET}/boot/bzImage
ln -s initrd.img-4.3.3.001+ ${TARGET}/boot/ramdisk
echo "console=tty0 console=ttyS0,115200 root=/dev/mmcblk0p1 rootwait" > ${TARGET}/boot/cmdline
echo "/dev/mmcblk0p1 / ext4 errors=remount-ro 0 1" > ${TARGET}/etc/fstab

chroot ${TARGET} /bin/bash -c "apt clean"

umount ${TARGET}/sys
umount ${TARGET}/proc
umount ${TARGET}/dev/pts
umount ${TARGET}/dev

rm -rf ${TARGET}/linux-image-4.3.3.001+_001_amd64.deb
# 移除 chroot 期间用的 policy-rc.d，避免最终镜像里带着它导致首次启动时服务无法被 init 脚本拉起
rm -f ${TARGET}/usr/sbin/policy-rc.d

# remove resolv.conf used in chroot
rm ${TARGET}/etc/resolv.conf
# create symbolic link as systemd-resolved requires.
ln -sf /run/systemd/resolve/resolv.conf ${TARGET}/etc/resolv.conf

tar czf ${OUTPUT}/ws215i-debian13-rootfs-emmc-base.tar.gz -C ${TARGET} .

echo done
