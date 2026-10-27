/* 5.15.144-android13-8-gc8ae98590581-ab151 -- Mobvoi dace / TicWatch Pro 5 (SW5100)
 *
 * Generated OFFLINE from the device's own artifacts:
 *   - kallsyms recovered from the boot.img kernel in the matching OTA package
 *     (155,922 symbols; base _text = 0xffffffc008000000, cross-checked against
 *      the linux_banner file offset and against ghostlock-extract's own recovery)
 *   - BTF embedded in that same image for every struct field below
 *
 * Cross-validation of the three independent sources agrees exactly:
 *   task_pi_lock 0x884 / task_pi_blocked_on 0x8B0 were first read straight out of
 *   remove_waiter()'s machine code, then confirmed by BTF, then by the offsets here.
 *
 * Layout family: compact waiter (BTF: tree_entry@0x00 pi_tree_entry@0x18
 * task@0x30 lock@0x38 wake_state@0x40 prio@0x44 deadline@0x48 ww_ctx@0x50,
 * size 0x58) -- byte-identical to the upstream STRUCT_OFFSETS_6_1 waiter words,
 * so fops.c's compact fd_set table applies unchanged.
 *
 * Route: compact_waiter=1 => tcp_route_selected() defaults to the
 * getsockopt(TCP_ZEROCOPY_RECEIVE) frame route, which does not need
 * pselect_waiter_shift (whose derivation is unreliable on this build).
 *
 * kernel_phys_load MEASURED = 0x40000000, from the XBL memory map (the same
 * source ghostlock-extract's recover_kernel_phys_load() uses): the first
 * AddMem region in xbl.img is
 *   0x40000000, 0x05700000, "Kernel", AddMem, SYS_MEM, SYS_MEM_CAP, Reserv
 * i.e. the Kernel region base == the DRAM base == memstart_addr, and the
 * arm64 Image header carries text_offset = 0x0, so _text is placed at the
 * region base.  Corroborated by /proc/zoneinfo (start_pfn=262144 => 0x40000000)
 * and the region (91 MB) comfortably holding the image+bss (0x2d70000 = 47.6 MB).
 * target.h's P0_PHYS_OFFSET must equal this (both 0x40000000 => delta 0).
 * (An earlier run used the wrong Qualcomm default 0xa8000000, i.e. delta
 *  0x28000000, and both this and the task_struct offsets were wrong.)
 */

OFFSETS_ENTRY(
    "5.15.144-android13-8-gc8ae98590581-ab151",
    .kernel_phys_load = 0x40000000,
    .compact_waiter = 1,
    .mm_struct_sz = 0x400,
    .pselect_waiter_shift = -2,
    /* mm_struct SLUB order MEASURED = 2, read straight off the device:
     *   /proc/slabinfo: "mm_struct 202 240 1024 16 4"
     *   -> objsize 0x400, 16 objects per slab, 4 pages per slab = 16 KB.
     * The generic MM_ORDER 3 upstream derives from the *skb* side
     * (unix_stream_sendmsg passes max_page_order=3, so a 0x10000 send gets a
     * 32 KB frag page) does not describe this cache, and the reclaim only
     * works when the freed slab block is one whole allocation of the same
     * order the frag page asks for. SW5100 has 4 possible CPUs, so SLUB's
     * min_objects = 4*(fls(4)+1) = 16 -> get_order(16*0x400) = 2; the
     * 8-CPU devices upstream supports land on 20 objects -> order 3.
     * Corroborated by /sys/devices/system/cpu/possible = 0-3. */
    .mm_slab_order = 2,
    /* Multicast-waiter route geometry, derived from this image's own
     * disassembly (see fops.c do_multicast_fake_lock_route).  Everything is
     * measured from sp0 = the sp seen by __arm64_sys_<name>, which is identical
     * for both syscalls (same el0t_64_sync -> invoke_syscall entry path), so the
     * whole pt_regs / entry-frame overhead cancels out of the difference:
     *
     *   setsockopt: __arm64_sys_setsockopt (stp -0x10) 0x10
     *             + __sys_setsockopt            sub 0x80
     *             + sock_common_setsockopt      sub 0x40
     *             + udp_setsockopt         (stp -0x10) 0x10
     *             + ip_setsockopt      (stp -0x60 + sub 0x230) = 0x290
     *             => ip_setsockopt sp = sp0 - 0x370
     *             => greqs ("add x0, sp, #0x18" feeding the 0x108-byte
     *                copy_from_user) = sp0 - 0x358
     *
     *   futex:   __arm64_sys_futex        sub 0xa0
     *          + do_futex                 sub 0x140
     *          + futex_wait_requeue_pi    sub 0x1b0, rt_waiter @ sp+0x98
     *            => rt_waiter = sp0 - 0x390 + 0x98 = sp0 - 0x2f8
     *
     *   => off = waiter - greqs = (sp0 - 0x2f8) - (sp0 - 0x358) = 0x60
     *
     * Independent cross-checks:
     *  - upstream's own 5.15.189 profile ships waiter_off = 96 (0x60) as well.
     *  - crash anchor: x28 = waiter = 0xffffffc00ff03b18 on the r38 boot, so with
     *    off = 0x60 the stamped lock word lands at 0xffffffc00ff03b50 =
     *    waiter+0x38 exactly.  The previous 0xB0 placed it at 0xffffffc00ff03ba0,
     *    i.e. 0x50 past waiter->lock -- which is precisely why r37/r38 still read
     *    the stale (freed futex_pi_state) lock value 0xffffff8013a08f00 there.
     *    (The old derivation simply dropped futex_wait_requeue_pi's own 0x1b0
     *    frame: it added 0x98 instead of 0x1b0-0x98 = 0x118.) */
    .mcast_waiter_off = 0x60,
    .mcast_buffer_size = 264,
    .off_init_task = 0x02BC26C0,
    .off_init_cred = 0x02B7CAB8,
    .off_root_task_group = 0x02CD1AC0,
    .off_selinux_enforcing = 0x02D240F8,
    .off_selinux_blob_sizes = 0x02107358,
    .off_security_hook_heads = 0x02104F00,
    .off_slide_nfulnl_logger = 0x02A81E00,
    .off_slide_loggers_0_1 = 0x02A81D38,
    .off_slide_boot_id = 0x02D3FB91,
    .task_prio = 0x7C,
    .task_normal_prio = 0x84,
    .task_sched_task_group = 0x400,
    .task_pi_lock = 0x884,
    .task_pi_waiters = 0x898,
    .task_pi_top_task = 0x8A8,
    .task_pi_blocked_on = 0x8B0,
    .task_pid = 0x5D8,
    .task_tgid = 0x5DC,
    .task_atomic_flags = 0x598,
    .task_real_cred = 0x790,
    .task_cred = 0x798,
    .task_comm = 0x7A8,
    .task_tasks = 0x4D0,
    .task_seccomp = 0x860,
),
