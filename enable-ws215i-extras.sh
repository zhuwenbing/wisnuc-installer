#!/usr/bin/env bash
# ws215i 一键补齐刷机镜像默认启用的功能
# 适用于「已升级 ws215i 内核、但没有重新刷机」的系统（Ubuntu 16.04 / Debian 13 均可）
#
# 用法：
#   sudo bash enable-ws215i-extras.sh                  # zram / swappiness / noatime / journald / coretemp / 风扇
#   sudo bash enable-ws215i-extras.sh --with-watchdog  # 额外启用 PM51 硬件看门狗（20s）
#
# 说明：
#   - 幂等，可重复执行；
#   - 修改 /etc/fstab、/etc/systemd/journald.conf 前会保留 .bak 备份；
#   - 只用 shell/awk/systemctl，不依赖 python3。
set -uo pipefail

if [ "$(id -u)" -ne 0 ]; then
	echo "请用 root 运行：sudo bash $0" >&2
	exit 1
fi

WITH_WD=0
[ "${1:-}" = "--with-watchdog" ] && WITH_WD=1

echo "== 1/6 zram swap（压缩内存，避免 eMMC 承受 swap 随机写） =="
ZRAM_GEN=0
if [ -x /usr/lib/systemd/system-generators/zram-generator ] ||
   [ -x /lib/systemd/system-generators/zram-generator ] ||
   [ -x /usr/lib/systemd/system-generators/systemd-zram-generator ] ||
   dpkg -s systemd-zram-generator >/dev/null 2>&1; then
	ZRAM_GEN=1
fi
if modprobe zram 2>/dev/null; then
	if [ "$ZRAM_GEN" = 1 ]; then
		# 与刷机镜像一致：优先用 systemd-zram-generator
		cat > /etc/systemd/zram-generator.conf <<'EOS'
[zram0]
zram-size = min(ram / 2, 1024)
compression-algorithm = lzo-rle
swap-priority = 100
EOS
		systemctl daemon-reload >/dev/null 2>&1
		ZRAM_OK=0
		if swapon --show=NAME --noheadings 2>/dev/null | grep -q zram0; then
			ZRAM_OK=1
		else
			# 清掉残留设备后重建；generator 的 swap 由 dev-zram0.swap 单元激活
			swapoff /dev/zram0 2>/dev/null || true
			if [ -w /sys/block/zram0/reset ]; then
				echo 1 > /sys/block/zram0/reset 2>/dev/null || true
			fi
			systemctl restart systemd-zram-setup@zram0.service >/dev/null 2>&1 || true
			systemctl start dev-zram0.swap >/dev/null 2>&1 || true
			i=0
			while [ "$i" -lt 10 ]; do
				swapon --show=NAME --noheadings 2>/dev/null | grep -q zram0 && break
				sleep 0.3
				i=$((i + 1))
			done
			swapon --show=NAME --noheadings 2>/dev/null | grep -q zram0 && ZRAM_OK=1
		fi
		if [ "$ZRAM_OK" = 1 ]; then
			echo "  已使用 systemd-zram-generator"
			# 成功接管后移除旧的自建回退服务，避免下次开机抢设备
			if [ -f /etc/systemd/system/ws215i-zram.service ]; then
				systemctl disable ws215i-zram.service >/dev/null 2>&1 || true
				systemctl stop ws215i-zram.service >/dev/null 2>&1 || true
				rm -f /etc/systemd/system/ws215i-zram.service /usr/local/sbin/ws215i-zram.sh
				systemctl daemon-reload >/dev/null 2>&1
			fi
		else
			echo "  generator 未能生效，回退自建服务"
			ZRAM_GEN=0
		fi
	fi
	if [ "$ZRAM_GEN" = 0 ]; then
		# 老系统（如 Ubuntu 16.04）没有 zram-generator，用自建服务
		cat > /usr/local/sbin/ws215i-zram.sh <<'EOS'
#!/bin/sh
# 容量 min(RAM/2, 1024M)，压缩算法优先 zstd（内核支持时），否则用默认 lzo-rle；优先级 100
set -e
modprobe zram 2>/dev/null || true
if [ ! -e /dev/zram0 ] && [ -w /sys/class/zram-control/hot_add ]; then
	echo 1 > /sys/class/zram-control/hot_add 2>/dev/null || true
fi
[ -e /dev/zram0 ] || exit 0
# 已在用作 swap 则跳过；有残留 disksize 但未启用则重置后重建
grep -q '^/dev/zram0 ' /proc/swaps 2>/dev/null && exit 0
if [ "$(cat /sys/block/zram0/disksize 2>/dev/null || echo 0)" != "0" ]; then
	echo 1 > /sys/block/zram0/reset 2>/dev/null || true
fi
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
	fi
	swapon --show 2>/dev/null | sed 's/^/  /'
else
	echo "  跳过：内核没有 zram 模块（CONFIG_ZRAM）"
fi

echo "== 2/6 vm.swappiness=100 =="
rm -f /etc/sysctl.d/99-ws215i-zram.conf
cat > /etc/sysctl.d/99-zram.conf <<'EOS'
# zram 场景优先压缩匿名页，而不是丢弃页缓存
vm.swappiness = 100
EOS
sysctl -q -w vm.swappiness=100 2>/dev/null || true

echo "== 3/6 根分区 noatime（减少 eMMC 写入） =="
awk '
BEGIN { changed = 0 }
{
	line = $0
	if (line !~ /^[[:space:]]*#/ && NF >= 4 && $2 == "/" && $3 == "ext4") {
		n = split($4, opts, ",")
		found = 0
		for (i = 1; i <= n; i++)
			if (opts[i] == "noatime") found = 1
		if (!found) {
			$4 = $4 ",noatime"
			line = $1
			for (i = 2; i <= NF; i++) line = line " " $i
			changed = 1
		}
	}
	print line
}
END { exit changed ? 0 : 1 }
' /etc/fstab > /tmp/fstab.new
rc=$?
if [ "$rc" = 0 ]; then
	cp -a /etc/fstab /etc/fstab.bak
	cat /tmp/fstab.new > /etc/fstab
	rm -f /tmp/fstab.new
	mount -o remount / 2>/dev/null && echo "  已添加 noatime 并重新挂载"
elif [ "$rc" = 1 ]; then
	rm -f /tmp/fstab.new
	echo "  已是 noatime，跳过"
else
	rm -f /tmp/fstab.new
	echo "  警告：未找到根分区 fstab 条目"
fi

echo "== 4/6 journald 持久化 + 体积上限 =="
# 日志只由 journald 负责（rsyslog 已禁用）：
# - Storage=persistent + /var/log/journal，否则重启后历史日志丢失；
# - SystemMaxUse 限制总量，SystemMaxFileSize 限制单个归档文件，避免一次性大文件。
J=/etc/systemd/journald.conf
mkdir -p /var/log/journal 2>/dev/null || true
j_changed=0
for kv in 'Storage=persistent' 'SystemMaxUse=100M' 'SystemMaxFileSize=10M'; do
	k=${kv%%=*}
	if ! grep -q "^${k}=" "$J" 2>/dev/null; then
		if [ "$j_changed" = 0 ]; then
			cp -a "$J" "$J.bak" 2>/dev/null || true
		fi
		printf '%s\n' "$kv" >> "$J"
		j_changed=1
	fi
done
if [ "$j_changed" = 1 ]; then
	systemctl restart systemd-journald 2>/dev/null || true
	echo "  已设置"
else
	echo "  已设置，跳过"
fi

echo "== 5/6 coretemp 模块（风扇守护读取温度） =="
grep -qx 'coretemp' /etc/modules 2>/dev/null || echo 'coretemp' >> /etc/modules
if modprobe coretemp 2>/dev/null; then
	echo "  coretemp 已加载"
else
	echo "  警告：coretemp 加载失败，风扇脚本可能读不到温度"
fi

echo "== 6/6 风扇/电源灯温控（ws215i-fan） =="
if [ -e /proc/FAN_io ]; then
	cat > /usr/local/sbin/ws215i-fan.sh <<'EOS'
#!/bin/bash
# ws215i 风扇/电源灯温控守护（阈值来自原厂 fan-led-control.sh）
T=/sys/class/hwmon/hwmon0
while true; do
  if [ -r "$T/temp2_input" ] && [ -r "$T/temp3_input" ]; then
    t1=$(cat "$T/temp2_input" 2>/dev/null || echo 0)
    t2=$(cat "$T/temp3_input" 2>/dev/null || echo 0)
    max=$t1
    [ "$t2" -gt "$max" ] && max=$t2
    c=$((max / 1000))
    if [ "$c" -ge 60 ]; then
      echo 100 > /proc/FAN_io 2>/dev/null
      echo "PWR_LED 3" > /proc/BOARD_io 2>/dev/null
    elif [ "$c" -ge 50 ]; then
      echo 75 > /proc/FAN_io 2>/dev/null
      echo "PWR_LED 2" > /proc/BOARD_io 2>/dev/null
    elif [ "$c" -ge 40 ]; then
      echo 50 > /proc/FAN_io 2>/dev/null
      echo "PWR_LED 1" > /proc/BOARD_io 2>/dev/null
    else
      echo 25 > /proc/FAN_io 2>/dev/null
      echo "PWR_LED 0" > /proc/BOARD_io 2>/dev/null
    fi
  else
    # 温度不可用时给出安全值
    echo 50 > /proc/FAN_io 2>/dev/null
    echo "PWR_LED 1" > /proc/BOARD_io 2>/dev/null
  fi
  sleep 5
done
EOS
	chmod 0755 /usr/local/sbin/ws215i-fan.sh

	# 统一放在 /etc/systemd/system，清掉旧镜像可能留在 /lib 下的同名 unit
	rm -f /lib/systemd/system/ws215i-fan.service /usr/lib/systemd/system/ws215i-fan.service
	cat > /etc/systemd/system/ws215i-fan.service <<'EOS'
[Unit]
Description=WS215i fan and power LED thermal control
After=systemd-modules-load.service
ConditionPathExists=/proc/FAN_io

[Service]
Type=simple
ExecStart=/usr/local/sbin/ws215i-fan.sh
Restart=always
RestartSec=5
Nice=10

[Install]
WantedBy=multi-user.target
EOS
	systemctl daemon-reload >/dev/null 2>&1
	systemctl enable ws215i-fan.service >/dev/null 2>&1
	systemctl restart ws215i-fan.service >/dev/null 2>&1 || true
	echo "  已安装并启动 ws215i-fan.service"
else
	echo "  跳过：/proc/FAN_io 不存在（PM51 驱动未加载）"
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
