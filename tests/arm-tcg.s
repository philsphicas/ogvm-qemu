@ SPDX-License-Identifier: GPL-2.0-only
@ Two Cortex-A15s on virt-8.2. Each completed stage writes one byte to
@ PL011, including stores in the middle of a block. Expect exactly PASS.
@ With virtualization=on, only the stage at hyp runs and writes all four.
    .syntax unified
    .arm
    .fpu    neon
    .global _start

    .equ GIC,      0x08000000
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

    @ Change the ASID.
    .macro asid value
    mov     r1, #\value
    mcr     p15, 0, r1, c13, c0, 1   @ CONTEXTIDR
    isb
    .endm

    @ Map the page at r6 to \page, with an entry that is not global.
    .macro map_asid page
    ldr     r0, =low_pt+8
    ldr     r1, =\page+SMALL+0x800   @ nG
    str     r1, [r0]
    dsb     ishst
    isb
    .endm

    @ Remove that mapping again. The TLB may still have it.
    .macro unmap_asid
    ldr     r0, =low_pt+8
    mov     r1, #0
    str     r1, [r0]
    dsb     ish
    .endm

    @ Look at the page at r6 from both privilege levels, and run its code.
    .macro both_levels value
    ldr     r0, [r6]
    cmp     r0, #\value
    bne     fail
    probe   r6, \value, \value
    .endm

    @ Run the code at offset 36 of the page at VA 0. Depending on r3, its
    @ conditional branch goes to the page at r6 or not.
    .macro side_cross code
    add     r2, r4, #36
    mov     r3, #0
    blx     r2
    cmp     r1, #0
    bne     fail
    add     r2, r4, #36
    mov     r3, #1
    blx     r2
    add     r2, r6, #12
    cmp     r0, r2
    cmpeq   r1, #\code
    bne     fail
    .endm

    @ Run the code at offset 20 of the page at VA 0. It calls the function
    @ at r7, and returns the number of its page after that.
    .macro call_from_page number
    add     r2, r4, #20
    blx     r2
    cmp     r1, #\number
    bne     fail
    .endm

    @ Run the same code of the page at r6 three times in User mode, and
    @ check the sum of the numbers.
    .macro user_page number
    mov     r0, #0xd0                @ User mode, IRQ and FIQ masked
    msr     spsr_cxsf, r0
    ldr     lr, =user
    adr     r9, 1f
    movs    pc, lr
1:  cmp     r12, #3*\number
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

    @ Check that the D register \reg is \high:\low.
    .macro holds reg, high, low
    vmov    r2, r3, \reg
    ldr     r0, =\low
    ldr     r1, =\high
    cmp     r2, r0
    cmpeq   r3, r1
    bne     fail
    .endm

    @ Check that \routine lets a pending interrupt in at once.
    .macro unmasks routine
    ldr     r9, =\routine
    bl      interrupted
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
    ldr     r0, =GIC+0x10416
    str     r0, [r4, #(GIC >> 18)]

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

    @ The same for the words of a block transfer.
    sub     r6, r7, #8
    mov     r0, #1
    mov     r1, #2
    mov     r2, #3
    mov     r3, #4
    stm     r6, {r0-r3}
    ldr     r0, [r7, #-4]
    ldr     r1, [r7]
    cmp     r0, #2
    cmpeq   r1, #3
    bne     fail
    mov     r2, #0
    mov     r3, #0
    ldm     r6, {r0-r3}
    cmp     r0, #1
    cmpeq   r1, #2
    cmpeq   r2, #3
    cmpeq   r3, #4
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

    @ The same for a conditional branch in the middle of a block.
    side_cross 2
    side_cross 2
    remap   low_pt+4, r6, page_a+SMALL, c7
    side_cross 1
    side_cross 1
    remap   low_pt+4, r6, page_b+SMALL, c7
    side_cross 2

    @ A translation for one ASID must not be used under another one, nor
    @ after a TLBIASID.
    mov     r6, #0x2000
    asid    1
    map_asid page_a
    both_levels 1
    unmap_asid
    asid    2
    map_asid page_b
    both_levels 2
    unmap_asid
    mov     r1, #2
    mcr     p15, 0, r1, c8, c7, 2    @ TLBIASID
    dsb     ish
    isb
    map_asid page_a
    both_levels 1
    asid    0

    @ Remap the page of the caller during a call. The return goes to the
    @ same address, but to different code there. After the three calls
    @ before that, QEMU can have the address in all tables of jump targets.
    ldr     r7, =stay
    call_from_page 1
    call_from_page 1
    call_from_page 1
    ldr     r7, =swap
    call_from_page 2
    remap   low_pt, r4, page_a+SMALL, c7
    ldr     r7, =stay
    call_from_page 1
    mov     r0, #'A'
    str     r0, [r11]
    b       1f
    .ltorg
1:

    @ Change only the instruction that supplies the marker, through the
    @ identity mapping. A cached translation at VA 4 must not survive.
    probe   r4, 1, 1
    probe   r4, 1, 1
    probe   r4, 1, 1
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

    @ A literal is data: a new value counts at once, without any cache
    @ maintenance.
    ldr     r6, =literal
    mov     r3, #3
1:  str     r3, [r6, #8]
    blx     r6
    cmp     r0, r3
    bne     fail
    subs    r3, r3, #1
    bne     1b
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

    @ A jump target for one ASID must not be used under another one, nor
    @ after a TLBIASID. QEMU keeps those of User mode in tables of their own.
    mov     r6, #0x2000
    ldr     r7, =stay
    asid    1
    map_asid page_a
    user_page 1
    unmap_asid
    asid    2
    map_asid page_b
    user_page 2
    unmap_asid
    mov     r1, #2
    mcr     p15, 0, r1, c8, c7, 2    @ TLBIASID
    dsb     ish
    isb
    map_asid page_a
    user_page 1
    asid    0

    @ A block transfer that faults halfway reports the word that faulted,
    @ and leaves the base as it was. VA 0x3000 is not mapped. The page
    @ before it is, and is in the TLB after the first load.
    ldr     r6, =0x2ff8
    ldr     r0, [r6]
    mov     r7, r6
    adr     r9, 1f
    ldm     r7!, {r0-r3}
    b       fail
1:  cmp     r0, #0x3000
    cmpeq   r6, r7
    bne     fail

    @ A fault behind an untaken branch reports its own address. VA 0x4000
    @ is not mapped either.
    mov     r2, #0x4000
    adr     r9, 1f
    cmp     r4, #0
    bne     3f
2:  ldr     r0, [r2]
3:  b       fail
1:  adr     r2, 2b
    add     r2, r2, #8               @ LR of the abort
    cmp     r12, r2
    cmpeq   r0, #0x4000
    bne     fail

    @ Combine the flags of comparisons, additions and subtractions, and the
    @ conditions that use them, into one number for all pairs of operands.
    @ QEMU can test a condition that needs C or V on the operands, but not
    @ once another conditional instruction has come in between. It tests the
    @ opposite one, to skip an instruction, so use all eight.
    ldr     r6, =operands
    mov     r7, #0
    mov     r8, #20
2:  mov     r9, #20
1:  ldr     r1, [r6, r8]
    ldr     r2, [r6, r9]
    mov     r0, #0
    cmp     r1, r2
    addhi   r0, r0, #1
    cmp     r1, r2
    addge   r0, r0, #2
    cmp     r1, r2
    addgt   r0, r0, #4
    cmp     r1, r2
    addcs   r0, r0, #16
    addvs   r0, r0, #8
    addmi   r0, r0, #32
    cmp     r1, r2
    addls   r0, r0, #0x80000
    cmp     r1, r2
    addlt   r0, r0, #0x100000
    cmp     r1, r2
    addle   r0, r0, #0x200000
    cmp     r1, r2
    addcc   r0, r0, #0x400000
    cmn     r1, r2
    addhi   r0, r0, #64
    addge   r0, r0, #128
    addgt   r0, r0, #256
    addvs   r0, r0, #512
    addcs   r0, r0, #1024
    adds    r3, r1, r2
    adcs    r3, r3, r2
    mrs     r12, cpsr
    lsr     r12, r12, #28
    orr     r0, r0, r12, lsl #11
    subs    r3, r1, r2
    sbcs    r3, r3, r2
    mrs     r12, cpsr
    lsr     r12, r12, #28
    orr     r0, r0, r12, lsl #15
    eor     r7, r0, r7, ror #25
    subs    r9, r9, #4
    bpl     1b
    subs    r8, r8, #4
    bpl     2b
    ldr     r0, =0x9003ef6d
    cmp     r7, r0
    bne     fail

    @ Take each of five conditional branches in a row, and none of them.
    mov     r6, #4
2:  mov     r0, #6
1:  bl      side
    add     r1, r1, r0
    cmp     r1, #6
    bne     fail
    subs    r0, r0, #1
    bne     1b
    subs    r6, r6, #1
    bne     2b

    @ Change an instruction that all five branches lead to. Their own block
    @ stays as it is, so the jumps that have been linked must be undone.
    ldr     r1, =scratch
    ldr     r3, =side_end
    ldr     r2, =0xe2811003          @ add r1, r1, #3
    bl      patch
    mov     r0, #5
1:  bl      side
    add     r1, r1, r0
    cmp     r1, #8
    bne     fail
    subs    r0, r0, #1
    bne     1b

    @ Let a pending interrupt in: SGI 0, which this CPU sends to itself,
    @ in three ways, and then that of the UART, which is number 33. Until
    @ then, the GIC has found no shared interrupt pending.
    ldr     r7, =GIC
    mov     r0, #1
    str     r0, [r7]                 @ GICD_CTLR
    str     r0, [r7, #0x100]         @ GICD_ISENABLER0
    strb    r0, [r7, #0x821]         @ GICD_ITARGETSR
    mov     r0, #2
    str     r0, [r7, #0x104]         @ GICD_ISENABLER1
    add     r7, r7, #0x10000         @ CPU interface
    mov     r0, #0xff
    str     r0, [r7, #4]             @ GICC_PMR
    mov     r0, #1
    str     r0, [r7]                 @ GICC_CTLR
    mrs     r1, cpsr
    bic     r1, r1, #0x80
    ldr     r5, =GIC+0xf00           @ GICD_SGIR
    mov     r8, #0x2000000
    unmasks with_cps
    unmasks with_msr
    unmasks with_return
    add     r5, r11, #0x38           @ UARTIMSC
    mov     r8, #0x20                @ TXIM
    unmasks with_cps

    @ Wait for an interrupt from the other CPU in a loop with a forward
    @ jump. Nothing else ends it.
    mov     r3, #0
    mov     r6, #0xff
    mov     r0, #4
    mov     r1, #16
    bl      wait_irq

    @ MSR CPSR_c also changes the mode, and SVC saves the mask.
    mov     lr, #1
    mov     r0, #0xdf                @ System mode
    msr     cpsr_c, r0
    mov     lr, #2
    mov     r0, #0xd3                @ Supervisor mode
    msr     cpsr_c, r0
    cmp     lr, #1
    bne     fail
    svc     #0
    tst     r0, #0x80
    beq     fail
    cpsie   i
    svc     #0
    tst     r0, #0x80
    bne     fail

    @ Turn Neon on. Multiply 32-bit elements, first with an operand in the
    @ lower half of the result, and add to and subtract from the products.
    mrc     p15, 0, r0, c1, c0, 2    @ CPACR
    orr     r0, r0, #0xf00000
    mcr     p15, 0, r0, c1, c0, 2
    isb
    mov     r0, #0x40000000
    vmsr    fpexc, r0
    ldr     r9, =fail                @ for an abort that is not expected
    mvn     r0, #0
    mov     r1, #3
    vmov    d0, r0, r1
    vmov    d1, r1, r1
    vmov    d2, r1, r0
    vmull.u32 q1, d0, d2
    vmlal.s32 q1, d0, d0[0]
    vmlsl.u32 q1, d0, d0[1]
    holds   d2, 0, 1
    holds   d3, 2, 0xfffffff1

    @ Interleave 16-bit elements, first with zero.
    ldr     r0, =0x22221111
    ldr     r1, =0x44443333
    vmov    d4, r0, r1
    veor    d5, d5, d5
    vzip.16 d4, d5
    holds   d4, 0x2222, 0x1111
    holds   d5, 0x4444, 0x3333
    ldr     r0, =0x66665555
    ldr     r1, =0x88887777
    vmov    d5, r0, r1
    vzip.16 d4, d5
    holds   d4, 0x66660000, 0x55551111
    holds   d5, 0x88880000, 0x77772222

    @ Move four registers within one page, starting with an odd one. Integer
    @ instructions store what the load reads, and load what the store has
    @ written: the same wrong offset in both cannot go unnoticed.
    ldr     r6, =BOUNDARY-128
    mov     r0, #1
1:  str     r0, [r6], #4
    add     r0, r0, #1
    cmp     r0, #9
    bne     1b
    sub     r1, r6, #32
    vld1.64 {d17-d20}, [r1:128]
    holds   d17, 2, 1
    holds   d18, 4, 3
    holds   d19, 6, 5
    holds   d20, 8, 7
    vstmia  r6, {d17-d20}
    mov     r0, #1
1:  ldr     r1, [r6], #4
    cmp     r1, r0
    bne     fail
    add     r0, r0, #1
    cmp     r0, #9
    bne     1b

    @ The same with two pages that are not next to each other in memory.
    @ Only the first address has to be aligned. The code after the load must
    @ not use the zeros that it replaces.
    ldr     r6, =BOUNDARY-16
    vst1.64 {d0-d3}, [r6:128]
    veor    d16, d16, d16
    veor    d17, d17, d17
    veor    d18, d18, d18
    veor    d19, d19, d19
    vld1.64 {d16-d19}, [r6:128]
    vadd.i64 d16, d16, d18
    vadd.i64 d17, d17, d19
    holds   d16, 4, 0
    holds   d17, 5, 0xfffffff4
    ldr     r0, =0x42f00000          @ the page now mapped at BOUNDARY
    ldr     r0, [r0]
    cmp     r0, #1
    bne     fail

    @ Nothing is mapped at r6 + 16. Arm asks for the right DFAR and for a
    @ base register that stays as it is. That the first half is transferred
    @ before the fault is how QEMU does it.
    ldr     r1, =BOUNDARY-128
    vld1.64 {d17-d20}, [r1:128]
    ldr     r6, =BOUNDARY+0xffff0
    adr     r9, 1f
    vstmia  r6!, {d17-d20}
    b       fail
1:  add     r1, r6, #16
    cmp     r0, r1                   @ DFAR
    bne     fail
    ldm     r6, {r0-r3}
    cmp     r0, #1
    cmpeq   r1, #2
    cmpeq   r2, #3
    cmpeq   r3, #4
    bne     fail
    adr     r9, 1f
    vldmia  r6!, {d21-d24}
    b       fail
1:  add     r1, r6, #16
    cmp     r0, r1
    bne     fail
    holds   d22, 4, 3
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
    @ Interrupt the primary, which waits in a loop.
    wait_for 4
    ldr     r8, =GIC+0xf00           @ GICD_SGIR
    mov     r0, #0x10000             @ SGI 0 to CPU 0
    str     r0, [r8]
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

stay:
    bx      lr
swap:
    remap   low_pt, r4, page_b+SMALL, c7
    bx      lr

    @ Return 6 - r0 in r1.
side:
    mov     r1, #0
    cmp     r0, #1
    beq     1f
    cmp     r0, #2
    beq     2f
    cmp     r0, #3
    beq     3f
    cmp     r0, #4
    beq     4f
    cmp     r0, #5
    beq     5f
    bx      lr
1:  add     r1, r1, #1
2:  add     r1, r1, #1
3:  add     r1, r1, #1
4:  add     r1, r1, #1
5:
side_end:
    add     r1, r1, #1
    bx      lr

    @ In User mode, call the code at offset 20 of the page at r6 three
    @ times. Return the sum of its results in r12, and go back to r9.
user:
    mov     r12, #0
    mov     r3, #3
1:  add     r2, r6, #20
    blx     r2
    add     r12, r12, r1
    subs    r3, r3, #1
    bne     1b
    svc     #0
    .ltorg

literal:
    ldr     r0, 1f
    bx      lr
1:  .word   0

operands:
    .word   0, 1, 0x7fffffff, 0x80000000, 0x80000001, 0xffffffff

    @ Call the routine at r9 five times to unmask IRQs. The first two times
    @ nothing is pending, so that its jumps get linked. Before the others,
    @ store r8 at r5 to raise an interrupt, and leave translated code with
    @ it pending. The handler copies r3 to r6. It has to run before the
    @ routine sets r3.
    .balign 64
interrupted:
    mov     r2, lr
    mov     r12, #5
1:  cpsid   i
    mov     r3, #0
    mov     r6, #0
    cmp     r12, #3
    bhi     3f
    mov     r6, #0xff
    str     r8, [r5]
2:  ldr     r0, [r7, #0x18]          @ GICC_HPPIR
    cmp     r0, #1020
    bhs     2b
    isb
    mrc     p15, 0, r0, c14, c3, 1   @ CNTV_CTL
    cmp     r6, #0xff
    bne     fail
3:  blx     r9
    cmp     r6, #0
    bne     fail
    subs    r12, r12, #1
    bne     1b
    bx      r2

    .balign 64
with_cps:
    cpsie   i
    mov     r3, #1
    bx      lr
with_msr:
    msr     cpsr_c, r1
    mov     r3, #1
    bx      lr
with_return:
    mov     r0, lr
    adr     lr, 1f
    msr     spsr_cxsf, r1
    movs    pc, lr
1:  mov     r3, #1
    bx      r0

    @ Loop until the handler changes r6. Only ask for the interrupt, by
    @ storing r0 as the phase, when the jumps of the loop have been linked.
    .balign 64
wait_irq:
    b       1f
    b       fail
1:  subs    r1, r1, #1
    streq   r0, [r10]
    cmp     r6, #0xff
    beq     wait_irq
    bx      lr

    .balign 32
vectors:
    b       fail
    b       fail
    b       svc
    b       pabt
    b       dabt
    b       fail
    b       irq
    b       fail
svc:
    mrs     r0, spsr
    tst     r0, #0xf                 @ zero for User mode
    bxeq    r9
    movs    pc, lr
pabt:
    mrc     p15, 0, r0, c6, c0, 2    @ IFAR
    movs    pc, r9
dabt:
    mov     r12, lr
    mrc     p15, 0, r0, c6, c0, 0    @ DFAR
    movs    pc, r9
irq:                                 @ uses SP_irq, which is free
    mov     r6, r3
    ldr     sp, [r7, #0xc]           @ GICC_IAR
    str     r4, [r11, #0x38]         @ UARTIMSC = 0
    str     sp, [r7, #0x10]          @ GICC_EOIR
    subs    pc, lr, #4

    .balign 4096
page_a:
    .word   1
    mov     r0, pc
    mov     r1, #1
    bx      lr
    b       page_a+4096+4
    mov     r8, lr                   @ offset 20
    blx     r7
    mov     r1, #1
    bx      r8
    cmp     r3, #0                   @ offset 36
    bne     page_a+4096+4
    mov     r1, #0
    bx      lr
    .balign 4096
page_b:
    .word   2
    mov     r0, pc
    mov     r1, #2
    bx      lr
    .org    page_b+20
    mov     r8, lr
    blx     r7
    mov     r1, #2
    bx      r8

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
