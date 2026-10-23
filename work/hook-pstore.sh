#!/system/bin/sh
O=/data/local/tmp/pstore_dump
mkdir -p $O
id > $O/meta.txt 2>&1
cat /proc/uptime >> $O/meta.txt 2>&1
ls -lZ /sys/fs/pstore > $O/ls.txt 2>&1
for f in /sys/fs/pstore/*; do [ -f "$f" ] && cat "$f" > "$O/$(basename $f).txt" 2>&1; done
dmesg > $O/dmesg.txt 2>&1
echo done > $O/done.txt
