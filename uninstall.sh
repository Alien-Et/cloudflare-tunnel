#!/system/bin/sh
MODDIR=${0%/*}
"$MODDIR/files/ctl.sh" stop >/dev/null 2>&1
if [ -f "$MODDIR/.delete_data_on_uninstall" ]; then
  rm -rf /data/adb/cloudflared
fi
