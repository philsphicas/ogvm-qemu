@ SPDX-License-Identifier: GPL-2.0-only
@ Two Cortex-A15s on virt-8.2. Each completed stage writes one byte to
@ PL011, including stores in the middle of a block. Expect exactly PASS.
@ With virtualization=on, only the stage at hyp runs and writes all four.
    .syntax unified
    .arm
    .global _start

    .equ UART,     0x09000000
    .equ ALIAS,    0x10000000
    .equ EXEC_A,   0x42100000
    .equ EXEC_B,   0x42200000
    .equ BOUNDARY, 0x43000000
    @ ARMv7 short descriptors: shareable normal memory, RW at both PLs.
    .equ SECTION,  0x11c0e
    .equ SMALL,    0x47e

    @ Break before make. c7 invalidates locally, c3 inner-shareable.
    .macro remap pte, va, descriptor, scope
    ldr     r0, =\pte
    mov     r1, #0
    str     r1, [r0]
    dsb     ishst
    mcr     p15, 0, \va, c8, \scope, 1
    dsb     ish
    isb
    ldr     r1, =\descriptor
    str     r1, [r0]
    dsb     ishst
    isb
    .endm

    @ LDRT accesses PL0 from supervisor mode. Each page also contains
    @ a function at +4 returning its virtual PC (+12) and a code marker.
    .macro probe va, data, code
    ldrt    r0, [\va], #0
    cmp     r0, #\data
    bne     fail
    add     r2, \va, #4
    blx     r2
    add     r2, \va, #12
    cmp     r0, r2
    cmpeq   r1, #\code
    bne     fail
    .endm

    .macro signal phase
    dmb     ish
    mov     r0, #\phase
    str     r0, [r10]
    .endm

    .macro wait_for phase
1:  yield
    ldr     r0, [r10]
    cmp     r0, #\phase
    bne     1b
    dmb     ish
    isb
    .endm

    @ Call VA 16, which jumps directly to offset 4 of the page at r6.
    .macro cross code
    add     r2, r4, #16
    blx     r2
    add     r2, r6, #12
    cmp     r0, r2
    cmpeq   r1, #\code
    bne     fail
    .endm

    @ Branch to a misaligned ARM PC. The architecture leaves this open;
    @ QEMU takes a prefetch abort, and pabt returns IFAR in r0.
    .macro misaligned pc
    adr     r9, 1f
    bx      \pc
1:  cmp     r0, \pc
    bne     fail
    .endm

    @ Call a Thumb function so that it runs a conditional system register
    @ access, and then so that it skips it. It must return 1 both times.
    .macro both_paths fn
    ldr     r2, =\fn
    mov     r0, #0
    blx     r2
    cmp     r0, #1
    bne     fail
    mov     r0, #1
    blx     r2
    cmp     r0, #1
    bne     fail
    .endm

    @ Write a function at r6 that returns \value, and call it.
    .macro returns value
    ldr     r0, =0xe3a00000+\value   @ mov r0, #value
    str     r0, [r6]
    mcr     p15, 0, r6, c7, c11, 1   @ DCCMVAU
    dsb     ish
    mov     r0, #0
    mcr     p15, 0, r0, c7, c5, 0    @ ICIALLU
    dsb     ish
    isb
    blx     r6
    cmp     r0, #\value
    bne     fail
    .endm

_start:
    @ Identity map RAM through the section containing BOUNDARY and the UART.
    ldr     r4, =l1
    add     r0, r4, #0x1000
    ldr     r1, =0x40000000+SECTION
    ldr     r2, =BOUNDARY+SECTION
1:  str     r1, [r0], #4
    cmp     r1, r2
    add     r1, r1, #0x100000
    blo     1b
    ldr     r0, =UART+0x10416          @ shareable device, XN
    str     r0, [r4, #(UART >> 18)]

    @ These VAs collide in the PL0 table, but start on distinct pages.
    ldr     r0, =low_pt+1
    str     r0, [r4]
    ldr     r0, =alias_pt+1
    str     r0, [r4, #(ALIAS >> 18)]
    ldr     r0, =low_pt
    ldr     r1, =page_a+SMALL
    str     r1, [r0]
    ldr     r0, =alias_pt
    ldr     r1, =page_b+SMALL
    str     r1, [r0]
    mov     r11, #UART
    movw    r0, #0x101                @ UARTEN | TXE
    str     r0, [r11, #0x30]
    mrs     r0, cpsr
    and     r0, r0, #0x1f
    cmp     r0, #0x1a                 @ Hyp mode
    beq     hyp
    bl      enable_mmu

    @ Fill 8192 different slots. The second half of the unaligned load
    @ needs slot 8193: eviction must not lose the first translation.
    ldr     r7, =BOUNDARY
    mov     r0, #0x11
    strh    r0, [r7, #-2]
    mov     r0, #0x22
    strh    r0, [r7]
    ldr     r6, =BOUNDARY-0x2000000
    mov     r1, #4096
1:  ldrt    r0, [r6], r1
    cmp     r6, r7
    blo     1b
    sub     r6, r7, #2
    ldrt    r0, [r6], #0
    ldr     r1, =0x00220011
    cmp     r0, r1
    bne     fail

    @ A TLBI anywhere in the same 1 MiB section must cover the cached
    @ second page of that load, even immediately after log overflow.
    ldr     r0, =0x42f00000
    mov     r1, #0x33
    str     r1, [r0]
    add     r6, r7, #4096
    remap   l1+(BOUNDARY>>18), r6, 0x42f00000+SECTION, c7
    ldrt    r0, [r7], #0
    cmp     r0, #0x33
    bne     fail

    @ After remapping, the halves of a split store must reach two
    @ non-contiguous physical pages. Read both back independently.
    sub     r6, r7, #2
    ldr     r0, =0x00aa0055
    strt    r0, [r6], #0
    ldrh    r0, [r6]
    ldrh    r1, [r7]
    cmp     r0, #0x55
    cmpeq   r1, #0xaa
    bne     fail
    mov     r0, #'P'
    str     r0, [r11]

    @ Prime executable code in a 1 MiB section, then change its mapping.
    @ Offset 4 hashes to jump-cache row 4; TLBI at +0x2000 normally
    @ clears only rows 6 and 5. The entire section must be invalidated.
    ldr     r6, =EXEC_A
    ldr     r7, =EXEC_B
    ldr     r8, =page_a
    ldm     r8, {r0-r3}
    stm     r6, {r0-r3}
    ldr     r8, =page_b
    ldm     r8, {r0-r3}
    stm     r7, {r0-r3}
    dsb     sy
    isb
    probe   r6, 1, 1
    probe   r6, 1, 1
    add     r8, r6, #0x2000
    remap   l1+(EXEC_A>>18), r8, EXEC_B+SECTION, c7
    probe   r6, 2, 2

    ldr     r0, =0x84000003           @ PSCI CPU_ON
    mov     r1, #1
    ldr     r2, =secondary
    mov     r3, #0
    hvc     #0
    cmp     r0, #0
    bne     fail
    probe   r4, 1, 1
    probe   r5, 2, 2
    probe   r4, 1, 1
    probe   r5, 2, 2
    wait_for 1
    remap   low_pt, r4, page_b+SMALL, c3
    add     r8, r6, #0x2000
    remap   l1+(EXEC_A>>18), r8, EXEC_A+SECTION, c3
    signal  2
    probe   r6, 1, 1
    probe   r4, 2, 2
    probe   r5, 2, 2
    probe   r4, 2, 2
    wait_for 3
    remap   low_pt, r4, page_a+SMALL, c7
    probe   r4, 1, 1

    @ A direct jump to another page must follow the mapping of that page,
    @ even if the jump has been linked before.
    mov     r6, #0x1000
    remap   low_pt+4, r6, page_b+SMALL, c7
    cross   2
    cross   2
    remap   low_pt+4, r6, page_a+SMALL, c7
    cross   1
    cross   1
    remap   low_pt+4, r6, page_b+SMALL, c7
    cross   2
    mov     r0, #'A'
    str     r0, [r11]

    @ Change only the instruction that supplies the marker, through the
    @ identity mapping. A cached translation at VA 4 must not survive.
    ldr     r0, =page_b+8
    ldr     r1, [r0]
    ldr     r0, =page_a+8
    str     r1, [r0]
    mcr     p15, 0, r0, c7, c11, 1   @ DCCMVAU
    dsb     ish
    mov     r0, #0
    mcr     p15, 0, r0, c7, c5, 0    @ ICIALLU
    dsb     ish
    isb
    probe   r4, 1, 2

    @ Overwrite a running block, and then the code after its ISB. The
    @ first two calls store elsewhere, so that the blocks get linked.
    mov     r6, #2
1:  ldr     r1, =scratch
    mov     r3, r1
    bl      patch
    cmp     r0, #1
    bne     fail
    subs    r6, r6, #1
    bne     1b
    ldr     r1, =patch
    ldr     r0, [r1]                 @ the same instruction again
    ldr     r3, =patched
    ldr     r2, =0xe3a00002          @ mov r0, #2
    bl      patch
    cmp     r0, #2
    bne     fail
    mov     r0, #'S'
    str     r0, [r11]

    @ Re-enter a two-page Thumb block after dropping the jump cache.
    ldr     r2, =thumb_fn
    mov     r0, #0
    blx     r2
    cmp     r1, #3
    bne     fail
    mov     r3, #0
    mcr     p15, 0, r3, c8, c7, 0    @ TLBIALL
    dsb     ish
    isb
    blx     r2
    cmp     r1, #4
    bne     fail

    @ An access that may raise an exception must not leave its IT state to
    @ the code after the IT block, whether it was run or skipped.
    both_paths it_read
    both_paths it_write

    @ Branch to offset 6 of page_a in both of its mappings. Each fault has
    @ to report the address that the branch used.
    ldr     r0, =vectors
    mcr     p15, 0, r0, c12, c0, 0   @ VBAR
    isb
    ldr     r6, =page_a
    probe   r6, 1, 2
    probe   r4, 1, 2
    add     r6, r6, #6
    add     r7, r4, #6
    misaligned r6
    misaligned r7
    mov     r0, #'S'
    b       finish

secondary:
    bl      enable_mmu
    @ The intervening TLBI in another section (rows 8 and 7) drops
    @ large-page tracking. It must not leave our old code in row 4.
    ldr     r6, =EXEC_A
    probe   r6, 2, 2
    probe   r6, 2, 2
    ldr     r8, =0x40008000
    ldrt    r0, [r8], #0
    mcr     p15, 0, r8, c8, c7, 1
    dsb     ish
    isb
    @ Both functions hash to the same jump-cache slot. Leave VA 4 hot
    @ here while the primary keeps VA 0 in its victim TLB.
    probe   r5, 2, 2
    probe   r4, 1, 1
    signal  1
    wait_for 2
    probe   r4, 2, 2
    probe   r6, 1, 1
    signal  3
1:  wfi
    b       1b

enable_mmu:
    dsb     sy
    mov     r0, #0
    mcr     p15, 0, r0, c2, c0, 2    @ TTBCR
    ldr     r0, =l1
    mcr     p15, 0, r0, c2, c0, 0    @ TTBR0
    mov     r0, #1
    mcr     p15, 0, r0, c3, c0, 0    @ domain 0 client
    isb
    mrc     p15, 0, r0, c1, c0, 0
    orr     r0, r0, #1
    mcr     p15, 0, r0, c1, c0, 0
    isb
    mov     r4, #0
    mov     r5, #ALIAS
    ldr     r10, =phase
    mov     r11, #UART
    bx      lr

fail:
    mov     r0, #'!'
finish:
    str     r0, [r11]
off:
    dsb     sy
    ldr     r0, =0x84000008           @ PSCI SYSTEM_OFF
    hvc     #0
    b       .
    .ltorg

    @ EXEC_A is one address for two pages: for itself in Hyp mode, where
    @ the MMU is off, and for EXEC_B in supervisor mode. Overwriting the
    @ only translated code on EXEC_B must not keep QEMU from noticing that
    @ the code on EXEC_A is overwritten next.
hyp:
    ldr     r0, =l1+(EXEC_A>>18)
    ldr     r1, =EXEC_B+SECTION
    str     r1, [r0]
    bl      enable_mmu               @ for supervisor mode; flushes the TLB
    ldr     r0, =hyp_vectors
    mcr     p15, 4, r0, c12, c0, 0   @ HVBAR
    ldr     r6, =EXEC_A
    ldr     r7, =EXEC_B
    ldr     r1, =0xe12fff1e          @ bx lr
    str     r1, [r6, #4]
    str     r1, [r7, #4]
    returns 1
    adr     r0, 1f
    msr     elr_hyp, r0
    mov     r0, #0xd3                @ supervisor mode, IRQ and FIQ masked
    msr     spsr_cxsf, r0
    eret
1:  returns 2
    returns 3
    hvc     #0

    .balign 32
hyp_vectors:
    b       .
    b       .
    b       hyp_off                  @ HVC from Hyp mode
    b       .
    b       .
    b       hyp_call                 @ HVC from supervisor mode
    b       .
    b       .
hyp_call:
    cmp     r0, #3                   @ the last call above came back
    bne     hyp_off
    returns 4
    ldr     r1, =0x53534150          @ PASS
1:  str     r1, [r11]
    lsrs    r1, r1, #8
    bne     1b
    b       off
hyp_off:
    smc     #0                       @ the PSCI call at off; SMC is needed here
    b       .
    .ltorg

    @ Store r0 at r1 and r2 at r3, and make both stores visible to
    @ instruction fetches. Then return the constant at patched.
    .balign 64
patch:
    str     r0, [r1]
    str     r2, [r3]
    mcr     p15, 0, r1, c7, c11, 1   @ DCCMVAU
    mcr     p15, 0, r3, c7, c11, 1
    dsb     ish
    mov     r0, #0
    mcr     p15, 0, r0, c7, c5, 0    @ ICIALLU
    dsb     ish
    isb
patched:
    mov     r0, #1
    bx      lr

    .balign 32
vectors:
    b       fail
    b       fail
    b       fail
    b       pabt
    b       fail
    b       fail
    b       fail
    b       fail
pabt:
    mrc     p15, 0, r0, c6, c0, 2    @ IFAR
    movs    pc, r9

    .balign 4096
page_a:
    .word   1
    mov     r0, pc
    mov     r1, #1
    bx      lr
    b       page_a+4096+4
    .balign 4096
page_b:
    .word   2
    mov     r0, pc
    mov     r1, #2
    bx      lr

    .org    page_b+4094
    .thumb
    .thumb_func
thumb_fn:
    add.w   r0, r0, #1
    cmp     r0, #1
    ite     eq
    moveq   r1, #3
    movne   r1, #4
    bx      lr

    @ The access has a check that may raise an exception. After it, movs
    @ has to set NE, which it would not do in an IT block, and the code
    @ that the branch leads to must not depend on EQ.
    .thumb_func
it_read:
    movs    r3, #0
    cmp     r0, #0
    it      eq
    mrceq   p15, 0, r1, c14, c0, 0   @ CNTFRQ
    movs    r1, #1
    bne     1f
    movs    r0, #0
    bx      lr
1:  add.w   r3, r3, #1
    mov     r0, r3
    bx      lr

    @ The same for a write, which ends the translated block by itself.
    .thumb_func
it_write:
    movs    r1, #0
    cmp     r0, #0
    it      eq
    mcreq   p15, 0, r1, c14, c3, 1   @ CNTV_CTL
    movs    r1, #1
    ite     ne
    movne   r0, #1
    moveq   r0, #0
    bx      lr

    .bss
    .balign 16384
l1:       .space 16384
low_pt:   .space 1024
alias_pt: .space 1024
phase:    .space 4
scratch:  .space 4
