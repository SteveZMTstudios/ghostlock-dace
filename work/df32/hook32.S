    .syntax unified
    .arch armv7-a
    .thumb
    .text

    /* b.w from sentry's first byte to the payload landing site.  Both are in the
       same file page (0x43), so the relative distance is the same in vaddr space
       and on disk. */
    .set HOOK_VADDR,    0x442c0
    .set PAYLOAD_VADDR, 0x43890

    .global hook_start
hook_start:
    b.w     hook_start + (PAYLOAD_VADDR - HOOK_VADDR)
