#!/system/bin/sh
MODDIR=${0%/*}

# 等开机完成（1 秒轮询）
while [ "$(getprop sys.boot_completed)" != "1" ]; do
  sleep 1
done

# 等网络就绪，最多 15 秒；超时也直接启动，cloudflared 自身有重连逻辑
i=0
while [ "$i" -lt 15 ]; do
  [ -n "$(getprop net.dns1)" ] && break
  sleep 1
  i=$((i + 1))
done

"$MODDIR/files/ctl.sh" start >/dev/null 2>&1
