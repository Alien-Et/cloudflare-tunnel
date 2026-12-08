#!/system/bin/sh
MODDIR=${0%/*}

# 等开机完成
while [ "$(getprop sys.boot_completed)" != "1" ]; do
  sleep 3
done

# 等网络就绪，最多 120 秒
i=0
while [ "$i" -lt 24 ]; do
  if [ -n "$(getprop net.dns1)" ]; then
    break
  fi
  if ping -c1 -W2 223.5.5.5 >/dev/null 2>&1; then
    break
  fi
  sleep 5
  i=$((i + 1))
done

"$MODDIR/files/ctl.sh" start >/dev/null 2>&1
