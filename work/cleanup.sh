#!/system/bin/sh
echo "=== relabel + remove our leftovers in /data/local/tmp ==="
restorecon -v /data/local/tmp/su /data/local/tmp/glroot.info /data/local/tmp/fix.log /data/local/tmp/ho2.sh /data/local/tmp/ho3.sh 2>&1 | head -8
rm -f /data/local/tmp/su /data/local/tmp/glroot.sock /data/local/tmp/glroot.info /data/local/tmp/fix.log \
      /data/local/tmp/ho2.sh /data/local/tmp/ho3.sh /data/local/tmp/r.log /data/local/tmp/r2.log /data/local/tmp/r3.log \
      /data/local/tmp/.ghostlock_root.sh /data/local/tmp/bt*.sh /data/local/tmp/extent.sh /data/local/tmp/rr*.log
echo "=== leftovers gone? (unlabeled entries should be zero) ==="
ls -laZ /data/local/tmp/ 2>&1 | grep -c unlabeled
echo "=== bt config labels (must both be bluetooth_data_file) ==="
ls -laZ /data/misc/bluedroid/
