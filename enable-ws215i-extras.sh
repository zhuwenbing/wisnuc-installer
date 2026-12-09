#!/usr/bin/env bash
# ws215i 一键补齐刷机镜像默认启用的功能
# 适用于「已升级 ws215i 内核、但没有重新刷机」的系统（Ubuntu 16.04 / Debian 13 均可）
#
# 用法：
#   sudo bash enable-ws215i-extras.sh                  # zram / swappiness / noatime / journald / coretemp
#   sudo bash enable-ws215i-extras.sh --with-watchdog  # 额外启用 PM51 硬件看门狗（20s）
#
# 说明：
#   - 幂等，可重复执行；
#   - 修改 /etc/fstab、/etc/systemd/journald.conf 前会保留 .bak 备份；
#   - ws215i-fan 脚本/服务不在范围内（按需自行维护）。
set -uo pipefail

if [ "$(id -u)" -ne 0 ]; then
	echo "请用 root 运行：sudo bash $0" >&2
	exit 1
fi

WITH_WD=0
[ "${1:-}" = "--with-watchdog" ] && WITH_WD=1

echo "== 1/5 zram swap（压缩内存，避免 eMMC 承受 swap 随机写） =="
if modprobe zram 2>/dev/null; then
	cat > /usr/local/sbin/ws215i-zram.sh <<'EOS'
#!/bin/sh
# 容量 min(RAM/2, 1024M)，zstd 压缩，优先级 100
set -e
modprobe zram 2>/dev/null || true
if [ ! -e /dev/zram0 ] && [ -w /sys/class/zram-control/hot_add ]; then
	echo 1 > /sys/class/zram-control/hot_add 2>/dev/null || true
fi
[ -e /dev/zram0 ] || exit 0
# 已初始化过则跳过
[ "$(cat /sys/block/zram0/disksize 2>/dev/null || echo 0)" = "0" ] || exit 0
MEMKB=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
SIZE_MB=$((MEMKB / 2048))
[ "$SIZE_MB" -gt 1024 ] && SIZE_MB=1024
[ "$SIZE_MB" -lt 128 ] && SIZE_MB=128
if grep -qw zstd /sys/block/zram0/comp_algorithm 2>/dev/null; then
	echo zstd > /sys/block/zram0/comp_algorithm
fi
echo "${SIZE_MB}M" > /sys/block/zram0/disksize
mkswap /dev/zram0 >/dev/null
swapon -p 100 /dev/zram0
EOS
	chmod 0755 /usr/local/sbin/ws215i-zram.sh

	cat > /etc/systemd/system/ws215i-zram.service <<'EOS'
[Unit]
Description=ws215i zram swap
After=systemd-modules-load.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/ws215i-zram.sh

[Install]
WantedBy=multi-user.target
EOS
	systemctl daemon-reload >/dev/null 2>&1
	systemctl enable ws215i-zram.service >/dev/null 2>&1
	/usr/local/sbin/ws215i-zram.sh || echo "  警告：zram 初始化失败"
	swapon --show 2>/dev/null | sed 's/^/  /'
else
	echo "  跳过：内核没有 zram 模块（CONFIG_ZRAM）"
fi

echo "== 2/5 vm.swappiness=100 =="
cat > /etc/sysctl.d/99-ws215i-zram.conf <<'EOS'
# zram 场景优先压缩匿名页，而不是丢弃页缓存
vm.swappiness = 100
EOS
sysctl -q -w vm.swappiness=100 2>/dev/null || true

echo "== 3/5 根分区 noatime（减少 eMMC 写入） =="
if command -v python3 >/dev/null 2>&1; then
	python3 - <<'PY'
import shutil, sys
p = '/etc/fstab'
try:
    lines = open(p).read().splitlines()
except OSError:
    sys.exit(2)
changed = False
out = []
for ln in lines:
    f = ln.split()
    if len(f) >= 4 and not ln.lstrip().startswith('#') and f[1] == '/' and f[2] == 'ext4':
        if 'noatime' not in f[3].split(','):
            f[3] = f[3] + ',noatime'
            ln = ' '.join(f)
            changed = True
    out.append(ln)
if changed:
    shutil.copy2(p, p + '.bak')
    open(p, 'w').write('\n'.join(out) + '\n')
sys.exit(0 if changed else 1)
PY
	case $? in
		0) mount -o remount / 2>/dev/null && echo "  已添加 noatime 并重新挂载" ;;
		1) echo "  已是 noatime，跳过" ;;
		*) echo "  警告：未找到根分区 fstab 条目" ;;
	esac
else
	echo "  跳过：没有 python3"
fi

echo "== 4/5 journald 限制 100M =="
if ! grep -q '^SystemMaxUse=100M' /etc/systemd/journald.conf 2>/dev/null; then
	cp -a /etc/systemd/journald.conf /etc/systemd/journald.conf.bak 2>/dev/null || true
	printf '\nSystemMaxUse=100M\n' >> /etc/systemd/journald.conf
	systemctl restart systemd-journald 2>/dev/null || true
	echo "  已设置"
else
	echo "  已设置，跳过"
fi

echo "== 5/5 coretemp 模块（风扇守护读取温度） =="
grep -qx 'coretemp' /etc/modules 2>/dev/null || echo 'coretemp' >> /etc/modules
if modprobe coretemp 2>/dev/null; then
	echo "  coretemp 已加载"
else
	echo "  警告：coretemp 加载失败，风扇脚本可能读不到温度"
fi

if [ "$WITH_WD" = 1 ]; then
	echo "== 额外：PM51 硬件看门狗（20s） =="
	mkdir -p /etc/systemd/system.conf.d
	cat > /etc/systemd/system.conf.d/10-watchdog.conf <<'EOS'
[Manager]
RuntimeWatchdogSec=20s
EOS
	echo "  已写入 /etc/systemd/system.conf.d/10-watchdog.conf，重启后生效"
	echo "  若出现异常重启，删除该文件并重启即可恢复"
fi

echo "== 完成 =="
free -m 2>/dev/null | awk 'NR==1 || /Swap/'
sysctl vm.swappiness 2>/dev/null || true
