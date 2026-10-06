#!/system/bin/sh
# Reduce same-class interference before firing at AFU.
#
# The step that fails at AFU is the free->reclaim handoff: the target slab's
# pages are freed onto the per-CPU list and our very next frag allocation has
# to be the thing that pops them.  ANY same-class (order-2, UNMOVABLE, skb
# frag) allocation landing in that window steals the block, and our process
# being pinned does not help because softirqs and other CPUs run regardless.
# At AFU the radios are up and ~500 processes are alive; at BFU the framework
# is not running.  That is the only measured difference between the two, so the
# direct test is to take the interference away and see if the chain holds.
svc wifi disable 2>/dev/null
svc bluetooth disable 2>/dev/null
cmd bluetooth_manager disable 2>/dev/null
am kill-all 2>/dev/null
sleep 4
echo "wifi_on=$(settings get global wifi_on) bt_on=$(settings get global bluetooth_on)"
echo "procs=$(ls /proc | grep -c '^[0-9]') $(grep -E '^MemFree' /proc/meminfo)"
