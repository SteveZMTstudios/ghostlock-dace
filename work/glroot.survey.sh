#!/system/bin/sh
# GhostLock root-only READ-ONLY survey.  Writes nothing outside /data.
# Run as:  /data/local/tmp/su -c 'sh /data/local/tmp/glroot.survey.sh'
echo "=== whoami ==="
id
echo "=== attr/current ==="
cat /proc/self/attr/current 2>&1
echo "=== kptr_restrict / dmesg_restrict ==="
cat /proc/sys/kernel/kptr_restrict 2>&1; cat /proc/sys/kernel/dmesg_restrict 2>&1
echo "=== kallsyms: 我们依赖的符号（活地址 vs 我们表里的链接期地址） ==="
for s in rt_mutex_adjust_prio_chain rb_erase init_cred init_task selinux_state \
         security_hook_heads selinux_enforcing slab_caches rt_mutex_top_waiter; do
  printf '%-32s %s\n' "$s" "$(grep -m1 -E " $s\$" /proc/kallsyms 2>/dev/null | cut -d' ' -f1)"
done
echo "=== kallsyms 是否整体可读（行数 + 前 2 行） ==="
wc -l < /proc/kallsyms 2>&1; head -2 /proc/kallsyms 2>&1
echo "=== mounts：/data /cache /data/local/tmp 的挂载与标志 ==="
grep -E ' /data | /cache | /data/local/tmp | /data/user' /proc/mounts 2>&1
echo "=== cmdline / 版本 ==="
cat /proc/cmdline 2>&1; uname -a
echo "=== randomize_va_space / panic 开关 ==="
cat /proc/sys/kernel/randomize_va_space 2>&1
cat /proc/sys/kernel/panic_on_oops 2>&1; cat /proc/sys/kernel/panic_on_warn 2>&1
echo "=== slabinfo：我们关心的三个 cache ==="
grep -E '^(mm_struct|cred_jar|task_struct|filp|kmalloc-1k|kmalloc-2k) ' /proc/slabinfo 2>&1
echo "=== zoneinfo：free 与 slab 计数 ==="
grep -E 'nr_free_pages|nr_slab_reclaimable|nr_slab_unreclaimable|min|low|high' /proc/zoneinfo 2>&1 | head -24
echo "=== 内核 config（只挑我们依赖的项） ==="
if [ -r /proc/config.gz ]; then
  zcat /proc/config.gz 2>/dev/null | grep -E 'CONFIG_(SECCOMP|SECURITY_SELINUX|SLUB|DEBUG_CREDENTIALS|RANDOMIZE_BASE|THREAD_INFO_IN_TASK|KALLSYMS|SECURITY)=' 
else
  echo "(no /proc/config.gz)"
fi
echo "=== 当前 root 载荷进程的 cred 与域 ==="
for p in $(ps -A -o PID,USER,NAME 2>/dev/null | awk '$2=="root" && $3=="gl225"{print $1}' | head -3); do
  echo "--- pid=$p"
  grep -E '^(Name|Uid|Gid|CapEff|Seccomp|NoNewPrivs|PPid):' /proc/$p/status 2>&1
  echo -n "  attr/current: "; cat /proc/$p/attr/current 2>&1
  echo -n "  comm: "; cat /proc/$p/comm 2>&1
done
echo "=== dmesg 尾部：本 session 的 AVC / oops 证据 ==="
dmesg 2>/dev/null | grep -aiE 'avc: *denied|Unable to handle|kernel BUG|rt_mutex_adjust' | tail -12
echo "=== END ==="
