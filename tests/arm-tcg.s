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
    .equ WALKED,   0x42f13000        @ the page that all of walks lead to
    .equ PAGE_END, 0x42401000        @ random programs: code below, data around it
    .equ REWRITTEN, 0x42600000       @ CPU 0 overwrites code while CPU 1 runs it
    .equ SPLIT,    0x42700ffe        @ a Thumb branch at the end of a page
    .equ ON,       0x40000000        @ FPEXC with VFP switched on
    .equ COUNT,    20000             @ how often each CPU adds to counter
    .equ VERSIONS, 1024+128          @ how often CPU 0 overwrites it
    .equ CHANGES,  500000            @ how often it changes the branch
    .equ MS,       62500             @ ticks of the virtual counter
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

    @ Change the first \n registers.
    .macro  busy n
    .irp    i, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
    .if     \i < \n
    add     r\i, r\i, #1
    .endif
    .endr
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

    @ The function at r7 returns 1 in r1. It has to return 2 after the word
    @ at r3 has been changed.
    .macro changed_code word
    blx     r7
    cmp     r1, #1
    bne     fail
    blx     r7
    ldr     r1, =scratch
    ldr     r2, =\word
    bl      patch
    blx     r7
    cmp     r1, #2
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

    @ Call the function at r7 with the last instruction of the page at VA
    @ 0x5000. The page behind that returns its number.
    .macro call_at_end number
    ldr     r2, =0x5ff8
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

    @ Write a function at r6 that returns \value, and call it at \run. Its
    @ second instruction has to be there. The first one is written with STR,
    @ with STRT, which is a store from PL0, or with STREX.
    .macro returns value, how=str, run=r6
    ldr     r0, =0xe3a00000+\value   @ mov r0, #value
    .ifc \how, strt
    strt    r0, [r6], #0
    .else
    .ifc \how, strex
1:  ldrex   r1, [r6]
    strex   r1, r0, [r6]
    cmp     r1, #0
    bne     1b
    .else
    str     r0, [r6]
    .endif
    .endif
    mcr     p15, 0, r6, c7, c11, 1   @ DCCMVAU
    dsb     ish
    mov     r0, #0
    mcr     p15, 0, r0, c7, c5, 0    @ ICIALLU
    dsb     ish
    isb
    blx     \run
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

    @ Run a Neon instruction in User mode, where it has to be undefined.
    .macro no_neon
    adr     r9, 1f
    ldr     lr, =user_neon
    movs    pc, lr
1:  adr     r9, 1f                   @ still in User mode
    svc     #0
1:  cmp     r1, #1
    bne     fail
    .endm

    @ Check that d0 still has all bits set, and that r5 is still in FPSCR.
    .macro unchanged
    holds   d0, 0xffffffff, 0xffffffff
    vmrs    r0, fpscr
    cmp     r0, r5
    bne     fail
    .endm

    @ Shift r7 to the left, and set its lowest bit if \insn faults.
    .macro faults insn:vararg
    mov     r0, #0
    adr     r9, 1f
    \insn
1:  cmp     r0, #1
    adc     r7, r7, r7
    .endm

    @ Compare the eight words at r1 with those at r0.
    .macro same_eight
    mov     r5, #28
1:  ldr     r2, [r0, r5]
    ldr     r3, [r1, r5]
    cmp     r2, r3
    bne     fail
    subs    r5, r5, #4
    bpl     1b
    .endm

    @ Set the registers of User mode in System mode, which shares them, and
    @ store them in \mode with STM. Then load others with LDM.
    .macro user_registers mode
    ldr     r0, =numbers
    ldr     r1, =frame
    msr     cpsr_c, #0xdf            @ System mode
    ldm     r0, {r7-r12}
    ldr     sp, [r0, #24]
    ldr     lr, [r0, #28]
    msr     cpsr_c, #\mode
    stm     r1, {r7-r14}^
    same_eight
    add     r0, r0, #4
    ldm     r0, {r7-r14}^
    msr     cpsr_c, #0xdf
    stm     r1, {r7-r12}
    str     sp, [r1, #24]
    str     lr, [r1, #28]
    same_eight
    .endm

    @ Store two words so that three calls of pair move them to the last word
    @ of the page before BOUNDARY and the first word of the one behind it.
    .macro place_pair first, second
    ldr     r5, =BOUNDARY-28
    mov     r0, #\first
    mov     r1, #\second
    stm     r5, {r0, r1}
    .endm

    @ Check that they are there.
    .macro pair_moved first, second
    ldr     r0, =0x42f00000          @ the page now mapped at BOUNDARY
    ldr     r0, [r0]
    ldr     r1, [r5]
    cmp     r0, #\second
    cmpeq   r1, #\first
    bne     fail
    .endm

    @ Wait for an interrupt while they are masked, and end it. \iar is its
    @ number, with the CPU that has sent it from bit 10 on. r7 has the
    @ address of the CPU interface of the GIC.
    .macro wait_for_sgi iar
    dsb     sy                       @ send what the other CPU waits for
1:  wfi
    ldr     r0, [r7, #0xc]           @ GICC_IAR
    movw    r1, #1023                @ nothing pending
    cmp     r0, r1
    beq     1b
    movw    r1, #\iar
    cmp     r0, r1
    bne     fail
    str     r0, [r7, #0x10]          @ GICC_EOIR
    .endm

    @ Make a random number of the last one.
    .macro random reg
    eor     \reg, \reg, \reg, lsl #13
    eor     \reg, \reg, \reg, lsr #17
    eor     \reg, \reg, \reg, lsl #5
    .endm

    @ Check that the last abort came from \insn, and that it was a write. The
    @ handler has left LR_abt in r12.
    .macro write_aborted insn
    adr     r0, \insn+8
    mrc     p15, 0, r1, c5, c0, 0    @ DFSR
    and     r1, r1, #0x800           @ WnR
    cmp     r1, #0x800
    cmpeq   r12, r0
    bne     fail
    .endm

    @ Add 1 to counter, COUNT times. The other CPU does so at the same time.
    .macro count
    ldr     r2, =counter
    ldr     r3, =COUNT
1:  ldrex   r0, [r2]
    add     r0, r0, #1
    strex   r1, r0, [r2]
    cmp     r1, #0
    bne     1b
    subs    r3, r3, #1
    bne     1b
    .endm

    @ Set r0 to the ticks since the time at stamp.
    .macro since_stamp
    dmb     ish
    isb
    mrrc    p15, 1, r0, r1, c14      @ CNTVCT
    ldr     r1, =stamp
    ldr     r1, [r1]
    sub     r0, r0, r1
    .endm


    @ Wait with \hint until the phase is r3, and count the rounds at r2. The
    @ registers have the same values at each hint, unless it changes one.
    .macro wait_with hint
    b       2f
1:  \hint
2:  ldr     r0, [r2]
    add     r0, r0, #1
    str     r0, [r2]
    ldr     r0, [r10]
    cmp     r0, r3
    mov     r0, #0
    bne     1b
    bx      lr
    .endm

    @ Check that \routine lets a pending interrupt in at once.
    .macro unmasks routine
    ldr     r9, =\routine
    bl      interrupted
    .endm

_start:
    @ Let 256 MiB from VA 0x50000000 on lead to the same megabyte.
    ldr     r4, =l1
    add     r0, r4, #0x50000000 >> 18
    ldr     r1, =0x42e00000+SECTION
    mov     r2, #256
1:  str     r1, [r0], #4
    subs    r2, r2, #1
    bne     1b
    @ Identity map RAM through the section containing BOUNDARY and the UART.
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

    @ These VAs share a slot in the ordinary TLB, but start on distinct pages.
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

    @ Program BX R9 into the flash at 0, for the start of CPU 1. QEMU does
    @ that at once.
    mov     r1, #0
    ldr     r0, =0x00400040           @ program
    str     r0, [r1]
    ldr     r0, =0xe12fff19           @ bx r9
    str     r0, [r1]
    ldr     r0, =0x00ff00ff           @ read
    str     r0, [r1]
    bl      enable_mmu

    @ Read 65,536 different pages at each privilege level, as many as QEMU
    @ notes. They lead to 256 pages of RAM, each with a number of its own.
    @ The unaligned load after that needs two more.
    mov     r2, #0x44
    mov     r3, #4096
    ldr     r6, =0x42e00000
1:  str     r2, [r6], r3
    add     r2, r2, #1
    cmp     r2, #0x144
    bne     1b
    mov     r6, #0x50000000
1:  ubfx    r2, r6, #12, #8
    add     r2, r2, #0x44
    ldr     r0, [r6]
    ldrt    r1, [r6], r3
    cmp     r0, r2
    cmpeq   r1, r2
    bne     fail
    cmp     r6, #0x60000000
    bne     1b
    ldr     r7, =BOUNDARY
    mov     r0, #0x11
    strh    r0, [r7, #-2]
    mov     r0, #0x22
    str     r0, [r7]
    sub     r6, r7, #2
    ldrt    r0, [r6], #0
    ldr     r1, =0x00220011
    cmp     r0, r1
    bne     fail

    ldrt    r0, [r7], #0
    cmp     r0, #0x22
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

    @ And it must cover a page that was read long before, and once more now.
    mov     r6, #0x50000000
    ldr     r0, [r6]
    ldrt    r1, [r6], #0
    cmp     r0, #0x44
    cmpeq   r1, #0x44
    bne     fail
    add     r8, r6, #4096
    remap   l1+(0x50000000>>18), r8, 0x42f00000+SECTION, c7
    ldr     r0, [r6]
    ldrt    r1, [r6], #0
    cmp     r0, #0x33
    cmpeq   r1, #0x33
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

    @ An access to the last address goes on at VA 0. Arm leaves this open,
    @ but QEMU does it that way. The second half has to follow the mapping
    @ of VA 0, also after that has changed.
    ldr     r0, =l1+0x3ffc           @ for VA 0xfff00000
    ldr     r1, =alias_pt+1
    str     r1, [r0]
    ldr     r0, =alias_pt+0x3fc      @ for VA 0xfffff000
    ldr     r1, =0x42eff000+SMALL
    str     r1, [r0]
    dsb     ishst
    isb
    mvn     r6, #1                   @ 0xfffffffe
    mov     r0, #0x55
    strh    r0, [r6]
    ldr     r0, [r6]
    ldr     r1, =0x00010055          @ page_a begins with 1
    cmp     r0, r1
    bne     fail
    remap   low_pt, r4, page_b+SMALL, c7
    ldr     r0, [r6]
    ldr     r1, =0x00020055          @ page_b begins with 2
    cmp     r0, r1
    bne     fail
    ldr     r0, =0x00440033
    str     r0, [r6]
    ldr     r2, =page_b
    ldrh    r1, [r6]
    ldrh    r3, [r2]
    cmp     r1, #0x33
    cmpeq   r3, #0x44
    bne     fail
    mov     r0, #2
    str     r0, [r2]
    remap   low_pt, r4, page_a+SMALL, c7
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

    @ The same with a flush of the whole TLB.
    ldr     r7, =swap_all
    call_from_page 2

    @ The same without a flush, by a call that has not run before. The code
    @ on the other page has, so QEMU finds that when the function returns.
    @ It may return to either page. But when the first one is mapped there
    @ again, it has to return to that.
    ldr     r7, =stay
    add     r2, r4, #52
    blx     r2
    remap   low_pt, r4, page_a+SMALL+0x200, c7
    ldr     r7, =swap_early
    add     r2, r4, #52
    blx     r2
    cmp     r1, #1
    cmpne   r1, #2
    bne     fail
    remap   low_pt, r4, page_a+SMALL, c7
    ldr     r7, =stay
    add     r2, r4, #52
    blx     r2
    cmp     r1, #1
    bne     fail

    @ A call at the end of a page returns to the next one. That is the same
    @ page in memory at first, and then another one.
    mov     r6, #0x5000
    remap   low_pt+5*4, r6, page_a+SMALL, c7
    mov     r6, #0x6000
    remap   low_pt+6*4, r6, page_a+SMALL, c7
    ldr     r7, =hand_over
    call_at_end 1
    call_at_end 1
    remap   low_pt+6*4, r6, page_b+SMALL, c7
    call_at_end 2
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

    @ Change the instruction that a function returns to, while it runs. The
    @ first two calls store elsewhere again.
    mov     r6, #2
1:  ldr     r1, =scratch
    mov     r3, r1
    bl      patch_behind
    cmp     r1, #1
    bne     fail
    subs    r6, r6, #1
    bne     1b
    ldr     r1, =behind
    ldr     r0, =0xe3a01002          @ mov r1, #2
    mov     r2, r0
    mov     r3, r1
    bl      patch_behind
    cmp     r1, #2
    bne     fail

    @ A function changes the byte order. The code that it returns to has to
    @ load with the new one.
    ldr     r6, =scratch
    mov     r0, #1
    str     r0, [r6]
    ldr     r7, =stay
    bl      load_behind
    bl      load_behind
    cmp     r1, #1
    bne     fail
    ldr     r7, =big_endian
    bl      load_behind
    cmp     r1, #1 << 24
    bne     fail

    @ Calls ahead, which QEMU translates in the block of the caller, calls
    @ into the other state, and 40 calls inside each other, which is more
    @ than QEMU notes. Later rounds use the calls that QEMU has linked by
    @ then.
    mov     r6, #3
1:  bl      calls
    cmp     r1, #15
    bne     fail
    ldr     r2, =calls_thumb
    blx     r2
    cmp     r1, #15
    bne     fail
    ldr     sp, =WALKED+0x4000
    mov     r0, #40
    bl      deep_add
    ldr     r0, =0xb55a1b81
    cmp     r1, r0
    bne     fail
    subs    r6, r6, #1
    bne     1b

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

    @ Change the address space while a function runs in User mode, as a
    @ switch to another process does. The function makes a system call for
    @ that, and change does the rest.
    user_page 1
    mov     r0, #0xd0                @ User mode, IRQ and FIQ masked
    msr     spsr_cxsf, r0
    ldr     r7, =call_change
    ldr     r9, =change
    ldr     lr, =user
    movs    pc, lr
changed:
    cmp     r12, #3*2
    bne     fail
    unmap_asid
    asid    0
    map_asid page_a

    @ LDRD and STRD only need the alignment of a word. Move a pair of words
    @ that is not at a multiple of 8, in Supervisor mode and in User mode.
    place_pair 5, 6
    bl      pair
    bl      pair
    bl      pair
    pair_moved 5, 6
    place_pair 7, 8
    ldr     r7, =pair
    user_page 1
    pair_moved 7, 8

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

    @ The same for LDM with the registers of User mode, the first of which
    @ is its base. It has to be able to start again.
    add     r6, r6, #4
    mov     r7, r6
    adr     r9, 1f
    ldm     r7, {r7, r8}^
    b       fail
1:  cmp     r0, #0x3000
    cmpeq   r6, r7
    bne     fail

    @ LDRD loads neither word if the second one faults, which is how QEMU
    @ does it, or if they are not even aligned to a word.
    mov     r2, #5
    mov     r3, #6
    adr     r9, 1f
    ldrd    r2, r3, [r6]
    b       fail
1:  cmp     r0, #0x3000
    bne     fail
    sub     r6, r6, #6
    adr     r9, 1f
    ldrd    r2, r3, [r6]
    b       fail
1:  cmp     r0, r6
    cmpeq   r2, #5
    cmpeq   r3, #6
    bne     fail

    @ A load that replaces its own base has to leave it as it was, too.
    ldr     r2, =frame
    ldr     r1, =0x4124
    str     r1, [r2]
    adr     r9, 1f
    ldr     r6, [r2]
    ldr     r6, [r6]
    b       fail
1:  ldr     r1, =0x4124
    cmp     r0, r1
    cmpeq   r6, r1
    bne     fail

    @ Words at any address: around the end of a page that the next one does
    @ not follow in memory, and then 16 bytes further back. Store each of
    @ them once, and read it byte by byte and as a word.
    ldr     r7, =BOUNDARY-4
    ldr     r8, =0x87654321
    mov     r3, #2
2:  mov     r6, #4
1:  str     r8, [r7, r6]
    ldr     r0, [r7, r6]
    cmp     r0, r8
    add     r2, r7, r6
    mov     r0, #0
    ldrb    r0, [r2]
    ldrb    r1, [r2, #1]
    orr     r0, r0, r1, lsl #8
    ldrb    r1, [r2, #2]
    orr     r0, r0, r1, lsl #16
    ldrb    r1, [r2, #3]
    orr     r0, r0, r1, lsl #24
    cmpeq   r0, r8
    bne     fail
    ror     r8, r8, #4
    subs    r6, r6, #1
    bpl     1b
    sub     r7, r7, #16
    subs    r3, r3, #1
    bne     2b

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

    @ The same far into a long block, which is run without a fault first.
    ldr     r2, =frame
    bl      long_block
    mov     r2, #0x4000
    adr     r9, 1f
    bl      long_block
    b       fail
1:  ldr     r2, =long_load+8
    cmp     r12, r2
    cmpeq   r0, #0x4000
    bne     fail

    @ What has changed before a load that faults counts, although the code
    @ after it replaces that again. r6 is a copy of the register that the
    @ load would have replaced.
    mov     r2, #0x4000
    mov     r3, #3
    mov     r7, #7
    adr     r9, 1f
    isb
    add     r7, r7, #1
    mov     r6, r3
    ldr     r3, [r2]
    mov     r7, #0
    add     r0, r6, #1
    mov     r6, #0
    b       fail
1:  cmp     r0, #0x4000
    cmpeq   r3, #3
    cmpeq   r6, #3
    cmpeq   r7, #8
    bne     fail

    @ Map one page in all the ways that are listed at walks, the last few of
    @ them with other settings: with SCTLR.AFE, and with TTBR1 for the upper
    @ half of the addresses.
    ldr     r6, =WALKED
    ldr     r0, =0xe3a02000          @ mov r2, #0
    ldr     r1, =0xe12fff1e          @ bx lr
    ldr     r2, =0xef000000          @ svc #0
    stmib   r6, {r0-r2}
    mov     r0, #0xd                 @ domain 0 client, 1 manager, 2 no access
    mcr     p15, 0, r0, c3, c0, 0    @ DACR
    isb
    ldr     r5, =walks
    ldr     r8, =walks_afe
    bl      walk
    mrc     p15, 0, r0, c1, c0, 0    @ SCTLR
    orr     r0, r0, #1 << 29         @ AFE
    mcr     p15, 0, r0, c1, c0, 0
    isb
    ldr     r8, =walks_ttbr1
    bl      walk
    mrc     p15, 0, r0, c1, c0, 0
    bic     r0, r0, #1 << 29
    mcr     p15, 0, r0, c1, c0, 0
    ldr     r0, =upper_l1
    mcr     p15, 0, r0, c2, c0, 1    @ TTBR1
    mov     r0, #1
    mcr     p15, 0, r0, c2, c0, 2    @ TTBCR
    isb
    ldr     r8, =walks_end
    bl      walk
    mov     r0, #0
    mcr     p15, 0, r0, c2, c0, 2
    isb
    b       1f
    .ltorg
1:

    @ Read a page and then try to write to it, at both privilege levels and
    @ with STREX. The page is read-only and has no code, so only its mapping
    @ prevents this.
    mov     r6, #0x5000
    remap   low_pt+5*4, r6, WALKED+0x2000+SMALL+0x200, c7
    ldr     r7, [r6]
    mvn     r3, r7
    adr     r9, 1f
    str     r3, [r6]
    b       fail
1:  cmp     r0, r6
    ldrteq  r1, [r6], #0
    cmpeq   r1, r7
    bne     fail
    adr     r9, 1f
    strt    r3, [r6], #0
    b       fail
1:  cmp     r0, r6
    ldreq   r1, [r6]
    cmpeq   r1, r7
    bne     fail
    mov     r2, #5
    adr     r9, 1f
    ldrex   r1, [r6]
2:  strex   r2, r3, [r6]             @ has to leave r2 alone
    b       fail
1:  cmp     r0, r6
    cmpeq   r2, #5
    ldreq   r1, [r6]
    cmpeq   r1, r7
    bne     fail
    write_aborted 2b

    @ The same with STREX in User mode, on a page that PL1 can write to and
    @ has just written to.
    remap   low_pt+5*4, r6, WALKED+0x2000+SMALL-0x10, c7
    str     r7, [r6]
    mov     r0, #0xd0                @ User mode, IRQ and FIQ masked
    msr     spsr_cxsf, r0
    adr     lr, 3f
    adr     r9, 1f
    movs    pc, lr
3:  ldrex   r1, [r6]
2:  strex   r2, r3, [r6]
    mov     r0, #0
1:  mov     r1, r0                   @ DFAR, still in User mode
    adr     r9, 1f
    svc     #0
1:  cmp     r1, r6
    cmpeq   r2, #5
    ldreq   r1, [r6]
    cmpeq   r1, r7
    bne     fail
    write_aborted 2b

    @ Write to one page of RAM through three addresses and at both privilege
    @ levels, and only then run code there. Now QEMU has to notice every
    @ write to it again, no matter how.
    mov     r6, #0x5000
    remap   low_pt+5*4, r6, WALKED+0x1000+SMALL, c7
    mov     r6, #0x6000
    remap   low_pt+6*4, r6, WALKED+0x1000+SMALL, c7
    ldr     r8, =WALKED+0x1000
    ldr     r1, =0xe12fff1e          @ bx lr
    mov     r2, #0x5000
    mov     r3, #2
1:  strt    r1, [r2], #4
    str     r1, [r2], #0xffc
    subs    r3, r3, #1
    bne     1b
    mov     r2, r8
    strt    r1, [r2], #4
    str     r1, [r2]
    mov     r6, #0x5000
    returns 10, str, r8              @ the code that the next one replaces
    returns 1, str, r8
    mov     r6, #0x6000
    returns 2, str, r8
    mov     r6, r8
    returns 3, str, r8
    mov     r6, #0x5000
    returns 4, strt, r8
    mov     r6, #0x6000
    returns 5, strt, r8
    mov     r6, r8
    returns 6, strt, r8
    returns 7, strex, r8
    mov     r6, #0x5000
    returns 8, strex, r8
    mov     r6, #0x6000
    returns 9, strex, r8

    @ FIQ mode has its own r8 to r14, and Supervisor mode its own r13 and
    @ r14. STM and LDM with ^ use those of User mode instead.
    msr     cpsr_c, #0xd1            @ FIQ mode
    .irp    reg, r8, r9, r10, r11, r12, sp, lr
    mov     \reg, #0
    .endr
    user_registers 0xd1
    msr     cpsr_c, #0xd1
    .irp    reg, r8, r9, r10, r11, r12, sp, lr
    cmp     \reg, #0
    bne     fail
    .endr
    user_registers 0xd3
    msr     cpsr_c, #0xd3            @ Supervisor mode

    @ Take the second byte of all 14 general registers while they are in
    @ use. If one of them is in the host's ECX then, that byte is CH. In an
    @ instruction, CH has the same number as RBP, which QEMU uses for the
    @ CPU state.
    .set    n, 1
    .irp    reg, r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, lr
    movw    \reg, #n*256+7
    .set    n, n+1
    .endr
    isb                              @ the next block has to load them
    .irp    reg, r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, lr
    add     \reg, \reg, #1
    .endr
    .irp    reg, r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, lr
    ubfx    \reg, \reg, #8, #8
    .endr
    cmp     r0, #1
    .set    n, 2
    .irp    reg, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, lr
    cmpeq   \reg, #n
    .set    n, n+1
    .endr
    bne     fail

    @ Compute with copies of r3 and r2 that nothing needs after that. QEMU
    @ may have a copy in the same register of the host as the original,
    @ which must not change with it.
    mov     r2, #6
    mov     r3, #7
    isb
    mov     r1, r3
    and     r4, r1, #1
    mov     r1, r2
    eor     r5, r1, #5
    mov     r1, #0
    isb
    cmp     r3, #7
    cmpeq   r2, #6
    cmpeq   r4, #1
    cmpeq   r5, #3
    bne     fail

    @ Turn Neon on.
    mrc     p15, 0, r0, c1, c0, 2    @ CPACR
    orr     r0, r0, #0xf00000
    mcr     p15, 0, r0, c1, c0, 2
    isb
    mov     r0, #0x40000000
    vmsr    fpexc, r0

    @ Run 2,048 random programs of 24 instructions, taken from kinds. They
    @ fault, at the latest behind the last one. Each instruction has a NOP
    @ behind it. Then the program runs again with an ISB there instead, so
    @ that an instruction only shares a block with up to two branches before
    @ it. Registers, flags, memory and the fault have to be the same both
    @ times. A hash of all of this finds mistakes that both of them make. It
    @ assumes that CPSR.A is 0, and that STREX works as in QEMU, where other
    @ accesses do not matter unless they change the word or the address.
    @ Then do all of this once more in User mode. The page can be written, so
    @ QEMU does not translate code there until it has run a number of times.
    msr     cpsr_c, #0xd7            @ Abort mode
    ldr     sp, =PAGE_END+264
    msr     cpsr_c, #0xd3
    ldr     r0, =program_vectors
    mcr     p15, 0, r0, c12, c0, 0   @ VBAR
    isb
    ldr     r8, =PAGE_END-256
    ldr     r0, =PAGE_END-512
programs:
    str     r0, [r8, #588]           @ how to start them
    mov     r0, #0
    str     r0, [r8, #580]           @ the hash of all programs
    ldr     lr, =0x2545f491          @ the random number
    mov     sp, #2*2048              @ the runs that are left
1:  ldr     r5, =PAGE_END-512
    tst     sp, #1
    bne     3f
    ldr     r6, =kinds
    ldr     r7, =kinds_end
    sub     r7, r7, r6
    mov     r4, #24
2:  random  lr
    lsr     r0, lr, #16
    mul     r0, r0, r7
    lsr     r0, r0, #19
    add     r0, r6, r0, lsl #3
    ldm     r0, {r1, r2}
    random  lr
    and     r1, r1, lr
    orr     r1, r1, r2
    ldr     r2, =0xe320f000          @ nop
    stm     r5!, {r1, r2}
    subs    r4, r4, #1
    bne     2b
    ldr     r1, =0xe59a0000          @ ldr r0, [r10]
    tst     sp, #4
    ldrne   r1, =0xe8aa00ff          @ stm r10!, {r0-r7}
    tstne   sp, #2
    orrne   r1, r1, #0x100000        @ ldm r10!, {r0-r7}
    .rept   4
    stm     r5!, {r1, r2}
    .endr
    b       4f
3:  ldr     r2, =0xf57ff06f          @ isb
    mov     r4, #28
2:  str     r2, [r5, #4]
    add     r5, r5, #8
    subs    r4, r4, #1
    bne     2b
4:  ldr     r5, =PAGE_END-512
    mov     r4, #14
2:  mcr     p15, 0, r5, c7, c11, 1   @ DCCMVAU
    add     r5, r5, #16
    subs    r4, r4, #1
    bne     2b
    dsb     ish
    mov     r0, #0
    mcr     p15, 0, r0, c7, c5, 0    @ ICIALLU
    dsb     ish
    isb
    mov     r12, lr
    mov     r4, #520
2:  random  r12
    subs    r4, r4, #4
    str     r12, [r8, r4]
    bne     2b
    add     r0, r8, #8
    vldm    r0!, {d0-d15}
    vldm    r0, {d16-d31}
    .irp    reg, r0, r1, r2, r3, r4, r5, r6, r7
    random  r12
    and     \reg, r12, #31
    random  r12
    asr     \reg, r12, \reg          @ often close to 0
    .endr
    random  r12
    and     r9, r12, #0xf0000000
    and     r12, r12, #0xf0000
    orr     r12, r12, r9
    msr     cpsr_fs, r12             @ NZCV and GE
    clrex
    str     lr, [r8, #584]
    add     r9, r8, #252             @ PAGE_END-4
    mov     r10, #0x4000             @ not mapped
    ldr     r11, =UART+0xfe0         @ constant registers
    add     r12, r8, #256
    ldr     pc, [r8, #588]
program_user:
    mrs     lr, cpsr
    bic     lr, lr, #3               @ User mode, IRQ and FIQ masked
    msr     spsr_cxsf, lr
    ldr     lr, =PAGE_END-512
    movs    pc, lr
program_done:
    str     lr, [r8, #572]
    ldr     r2, [r8, #588]
    ldr     r3, =program_user
    cmp     r2, r3
    addeq   r2, r8, #572
    stmeq   r2, {lr}^                @ the r14 that they used
    ldr     lr, [r8, #584]
    ldr     r3, =0x01000193
    mov     r1, #0
    mov     r4, #572
2:  ldr     r2, [r8, r4]
    mla     r1, r1, r3, r2
    subs    r4, r4, #4
    bpl     2b
    vmrs    r2, fpscr
    mla     r1, r1, r3, r2
    ldr     r4, =neon
    vstm    r4!, {d0-d15}
    vstm    r4!, {d16-d31}
    mov     r0, #64
2:  ldr     r2, [r4, #-4]!
    mla     r1, r1, r3, r2
    subs    r0, r0, #1
    bne     2b
    tst     sp, #1
    streq   r1, [r8, #576]
    beq     2f
    ldr     r0, [r8, #576]
    cmp     r0, r1
    bne     fail
    ldr     r2, [r8, #580]
    mla     r2, r2, r3, r1
    str     r2, [r8, #580]
2:  subs    sp, sp, #1
    bne     1b
    ldr     r0, [r8, #580]
    ldr     r2, [r8, #588]
    ldr     r3, =program_user
    cmp     r2, r3
    ldrne   r1, =0x96675ed5
    ldreq   r1, =0x69d6a502
    cmp     r0, r1
    bne     fail
    cmp     r2, r3
    beq     1f
    mov     r4, #UART
    remap   l1+(UART>>18), r4, UART+0x10c16, c7 @ User mode may use it
    msr     cpsr_c, #0xdf            @ System mode
    mov     lr, #0
    msr     cpsr_c, #0xd3
    ldr     r0, =program_user
    b       programs
    .ltorg
1:  mov     r4, #UART
    remap   l1+(UART>>18), r4, UART+0x10416, c7
    ldr     r0, =vectors
    mcr     p15, 0, r0, c12, c0, 0
    isb
    msr     cpsr_fs, #0              @ Q and GE may be set
    mov     r4, #0
    ldr     r10, =phase
    mov     r11, #UART
    b       1f
    .ltorg
1:

    @ Two Thumb functions return 1 and 2 in r1. Change the last instruction
    @ of a block, so that it leads to the second one instead of back.
    ldr     r6, =PAGE_END
    ldr     r0, =0x47702101          @ movs r1, #1; bx lr
    ldr     r2, =0x47702102          @ movs r1, #2; bx lr
    add     r1, r6, #16
    add     r3, r6, #24
    bl      patch
    ldr     r0, =0xe3a01001          @ mov r1, #1
    ldr     r2, =0xe12fff1e          @ bx lr
    add     r1, r6, #32
    add     r3, r6, #36
    bl      patch
    add     r7, r6, #32
    add     r5, r6, #25              @ the second function
    changed_code 0xe12fff15          @ bx r5

    @ A Thumb branch that has its second half on the next page. No other
    @ block has code in the word with that half.
    mov     r0, #0xf000
    strh    r0, [r6, #-2]
    ldr     r1, =scratch
    mov     r3, r6
    ldr     r2, =0xbf00b807          @ to the first function
    bl      patch
    sub     r7, r6, #1
    changed_code 0xbf00b80b          @ to the second function

    @ Go to Thumb code in five ways, and back, all of it in User mode.
    mov     r0, #0xd0
    msr     spsr_cxsf, r0
    adr     r9, 1f
    ldr     lr, =user_thumb
    movs    pc, lr
1:  cmp     r1, #63
    bne     fail

    @ Shift by the number in a register, and set the flags. Then divide.
    adr     r9, 1f
    ldr     lr, =user_shifts
    movs    pc, lr
1:  ldr     r0, =0x90f2ad9a
    cmp     r5, r0
    bne     fail

    @ Call a function in User mode until QEMU has translated it, and then
    @ change it with a store that QEMU interprets.
    ldr     r7, =PAGE_END+64
    ldr     r0, =0xe3a01001          @ mov r1, #1
    ldr     r2, =0xe12fff1e          @ bx lr
    mov     r1, r7
    add     r3, r7, #4
    bl      patch
    ldr     r2, =0xe3a01002          @ mov r1, #2
    adr     r9, 1f
    ldr     lr, =user_store
    movs    pc, lr
1:  cmp     r1, #1
    bne     fail
    mcr     p15, 0, r7, c7, c11, 1   @ DCCMVAU
    dsb     ish
    mcr     p15, 0, r0, c7, c5, 0    @ ICIALLU
    dsb     ish
    isb
    adr     r9, 1f
    ldr     lr, =user_call
    movs    pc, lr
1:  cmp     r1, #2
    bne     fail

    @ Run from the last word of a page into the next one, in User mode. The
    @ next one in RAM is another one.
    ldr     r6, =PAGE_END
    ldr     r0, =0xe2811001          @ add r1, r1, #1
    ldr     r2, =0xe2811002          @ add r1, r1, #2, in the wrong page
    sub     r1, r6, #4
    mov     r3, r6
    bl      patch
    ldr     r0, =0xef000000          @ svc #0
    ldr     r2, =0xe2811004          @ add r1, r1, #4
    add     r1, r6, #4
    add     r3, r6, #0x1000
    bl      patch
    ldr     r0, =0xef000000
    mov     r2, r0
    add     r1, r3, #4
    mov     r3, r1
    bl      patch
    mov     r6, #0x20000
    remap   low_pt+0x20*4, r6, PAGE_END-0x1000+SMALL, c7
    mov     r6, #0x21000
    remap   low_pt+0x21*4, r6, PAGE_END+0x1000+SMALL, c7
    mov     r1, #0
    adr     r9, 1f
    sub     lr, r6, #4
    movs    pc, lr
1:  cmp     r1, #5
    bne     fail

    @ Do this three times more, but start with a branch to that word.
    ldr     r0, =0xeaffffff          @ b to the next word
    ldr     r2, =0xea000001          @ b to the next page
    ldr     r1, =PAGE_END-8
    sub     r3, r1, #4
    bl      patch
    mov     r1, #0
    mov     r8, #3
2:  adr     r9, 1f
    sub     lr, r6, #8
    movs    pc, lr
1:  subs    r8, r8, #1
    bne     2b
    cmp     r1, #15
    bne     fail

    @ Now branch to the next page itself three times. Then map the other
    @ page there, and then forbid to run code on it.
    mov     r1, #0
    mov     r8, #3
2:  adr     r9, 1f
    sub     lr, r6, #12
    movs    pc, lr
1:  subs    r8, r8, #1
    bne     2b
    cmp     r1, #12
    bne     fail
    remap   low_pt+0x21*4, r6, PAGE_END+SMALL, c7
    mov     r1, #0
    adr     r9, 1f
    sub     lr, r6, #12
    movs    pc, lr
1:  cmp     r1, #2
    bne     fail
    remap   low_pt+0x21*4, r6, PAGE_END+SMALL+1, c7 @ XN
    adr     r9, 1f
    sub     lr, r6, #12
    movs    pc, lr
1:  mov     r1, r0                   @ IFAR, still in User mode
    adr     r9, 1f
    svc     #0
1:  cmp     r1, r6
    bne     fail

    @ Allow it for PL1 only, and run the function there that returns 2. That
    @ must not help User mode to get there.
    remap   low_pt+0x21*4, r6, PAGE_END+SMALL-0x20, c7
    add     r2, r6, #64
    blx     r2
    cmp     r1, #2
    bne     fail
    adr     r9, 1f
    sub     lr, r6, #12
    movs    pc, lr
1:  mov     r1, r0
    adr     r9, 1f
    svc     #0
1:  mrc     p15, 0, r0, c5, c0, 1    @ IFSR
    cmp     r1, r6
    cmpeq   r0, #0xf                 @ no permission
    bne     fail

    @ Take the permission to write to the first page away from User mode, as
    @ fork() does. Its code runs as before, and so does what PL1 stores there.
    remap   low_pt+0x21*4, r6, PAGE_END+SMALL, c7
    sub     r6, r6, #0x1000
    remap   low_pt+0x20*4, r6, PAGE_END-0x1000+SMALL-0x10, c7
    add     r6, r6, #0x1000
    mov     r1, #0
    mov     r8, #3
2:  adr     r9, 1f
    sub     lr, r6, #8
    movs    pc, lr
1:  subs    r8, r8, #1
    bne     2b
    cmp     r1, #9
    bne     fail
    ldr     r0, =0xe2811020          @ add r1, r1, #32
    ldr     r1, =PAGE_END-4
    mov     r2, r0
    mov     r3, r1
    bl      patch
    mov     r1, #0
    adr     r9, 1f
    sub     lr, r6, #8
    movs    pc, lr
1:  cmp     r1, #34
    bne     fail

    @ Run a word twice in ARM state, where it adds r0 and r1, and then in
    @ Thumb state, where its first half returns.
    ldr     r1, =PAGE_END+128
    ldr     r0, =0xe0814770          @ add r4, r1, r0, ror r7; or bx lr
    add     r3, r1, #4
    ldr     r2, =0xe12fff1e          @ bx lr
    bl      patch
    ldr     r3, =PAGE_END+128
    mov     r1, #1
    adr     r9, 1f
    ldr     lr, =user_both
    movs    pc, lr
1:  cmp     r5, #2
    cmpeq   r4, #0
    bne     fail

    @ Load two registers in User mode, the second one from a page that is not
    @ mapped. QEMU has loaded the first one then, also in translated code.
    ldr     r1, =PAGE_END+0xff8
    mov     r2, #21
    mov     r3, #22
    strd    r2, r3, [r1]
    mov     r0, #0
    vmov    d18, r0, r0
    vmov    d19, r0, r0
    ldr     r2, =0x21ff8
    adr     r9, 1f
    ldr     lr, =user_pair
    movs    pc, lr
1:  mov     r1, r0                   @ DFAR, still in User mode
    adr     r9, 1f
    svc     #0
1:  cmp     r1, #0x22000
    ldreq   r0, =user_pair+12
    cmpeq   r12, r0
    bne     fail
    holds   d18, 22, 21
    holds   d19, 0, 0

    @ Only two of these three loads change the address, by 24 and by 8.
    mov     r2, #0x21000
    adr     r9, 1f
    ldr     lr, =user_writeback
    movs    pc, lr
1:  sub     r2, r2, #0x21000
    cmp     r2, #32
    bne     fail

    @ Turn Neon off, and use it in User mode. Then turn it on for PL1 only.
    @ Nothing may change either time.
    ldr     r0, =neon_vectors
    mcr     p15, 0, r0, c12, c0, 0   @ VBAR
    isb
    mvn     r0, #0
    vmov    d0, r0, r0
    mov     r5, #0x60000000          @ Z and C
    vmsr    fpscr, r5
    mov     r0, #0
    vmsr    fpexc, r0
    no_neon
    mov     r0, #0x40000000
    vmsr    fpexc, r0
    unchanged
    mrc     p15, 0, r0, c1, c0, 2    @ CPACR
    bic     r0, r0, #0xa00000
    mcr     p15, 0, r0, c1, c0, 2
    isb
    no_neon
    unchanged
    mrc     p15, 0, r0, c1, c0, 2
    orr     r0, r0, #0xf00000
    mcr     p15, 0, r0, c1, c0, 2
    isb
    mov     r0, #0
    vmsr    fpscr, r0
    ldr     r0, =vectors
    mcr     p15, 0, r0, c12, c0, 0
    isb
    b       1f
    .ltorg
1:

    @ Tell the flash memory in User mode to return its ID instead of its
    @ contents. That changes the memory map, and already the next load has
    @ to notice it.
    mov     r6, #0x0a000000
    remap   l1+(0x0a000000>>18), r6, 0x10c16, c7
    adr     r9, 1f
    ldr     lr, =user_flash
    movs    pc, lr
1:  ldr     r0, =0x00890089
    ldr     r1, =0x00180018
    cmp     r4, r0
    cmpeq   r5, r1
    bne     fail
    mov     r4, #0

    @ An SVC in an IT block is run only if r0 is 0. The handler then finds
    @ the state of the next instruction in SPSR, and returns to it.
    ldr     r2, =it_svc
    mov     r0, #0
    blx     r2
    bic     r0, r0, #0x1c0           @ A, I and F
    ldr     r3, =0x64001433          @ Z and C, IT = 0x16, Thumb, mode 0x13
    cmp     r0, r3
    cmpeq   r1, #2
    bne     fail
    mov     r0, #1
    blx     r2
    cmp     r0, #1
    cmpeq   r1, #5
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

    @ Do ADCS and SBCS in blocks that need their operands and up to ten more
    @ registers again after that. If the host has no register left, it keeps
    @ parts of the flags in memory.
    mov     r11, #32
2:
    .irp    n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10
    mov     r10, #0
    mvn     r12, #0x80000000
    isb
    busy    \n
    cmp     r10, r10
    adcs    lr, r12, r10
    busy    \n
    add     r10, r10, #1
    add     r12, r12, #1
    mrs     lr, cpsr
    lsr     lr, lr, #28
    cmp     lr, #9                   @ N and V
    bne     fail
    mov     r10, #0                  @ r12 is 0x80000000
    isb
    busy    \n
    cmn     r10, r10
    sbcs    lr, r12, r10
    busy    \n
    add     r10, r10, #1
    add     r12, r12, #1
    mrs     lr, cpsr
    lsr     lr, lr, #28
    cmp     lr, #3                   @ C and V
    bne     fail
    .endr
    subs    r11, r11, #1
    bne     2b
    ldr     r10, =phase
    mov     r11, #UART
    b       1f
    .ltorg
1:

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

    @ The same in Thumb state, with CBZ, CBNZ and a B with a condition. Each
    @ is taken for one of the four values of r0 and not for others.
    ldr     r8, =side_thumb
    mov     r6, #3
2:  mov     r7, #0
    mov     r0, #0
1:  blx     r8
    add     r7, r1, r7, lsl #8
    add     r0, r0, #1
    cmp     r0, #4
    bne     1b
    ldr     r1, =0x70436107
    cmp     r7, r1
    bne     fail
    subs    r6, r6, #1
    bne     2b

    @ Follow branches ahead in Thumb state. The first one leaves its return
    @ address in LR. Then change an instruction that is skipped, and after
    @ that one behind the second branch.
    ldr     r8, =ahead
    ldr     r7, =ahead_link+1
    blx     r8
    cmp     r1, #15
    cmpeq   r0, r7
    bne     fail
    ldr     r0, =0xbf003180          @ adds r1, r1, #128; nop
    ldr     r1, =ahead_skipped
    mov     r2, r0
    mov     r3, r1
    bl      patch
    blx     r8
    cmp     r1, #15
    bne     fail
    ldr     r0, =0xbf003105          @ adds r1, r1, #5; nop
    ldr     r1, =ahead_target
    mov     r2, r0
    mov     r3, r1
    bl      patch
    blx     r8
    cmp     r1, #16
    cmpeq   r0, r7
    bne     fail

    @ Branch ahead at the end of a page, in ARM state. Nothing is mapped
    @ behind it, so the instructions before that have to run first.
    ldr     r6, =BOUNDARY+0xffff0
    ldr     r0, =0xea000000          @ b to the third instruction
    ldr     r2, =0xe2811040          @ add r1, r1, #64
    mov     r1, r6
    add     r3, r6, #4
    bl      patch
    ldr     r0, =0xe2811001          @ add r1, r1, #1
    ldr     r2, =0xe2811002          @ add r1, r1, #2
    add     r1, r6, #8
    add     r3, r6, #12
    bl      patch
    mov     r1, #0
    adr     r9, 1f
    bx      r6
1:  add     r2, r6, #16
    cmp     r0, r2                   @ IFAR
    cmpeq   r1, #3
    bne     fail

    @ Let a pending interrupt in: SGI 0, which this CPU sends to itself,
    @ in four ways, and then that of the UART, which is number 33. Until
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
    unmasks with_ldm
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

    @ Let the two CPUs wait for an interrupt from each other 200 times. If
    @ one were lost, both would wait forever.
    cpsid   i
    ldr     r5, =GIC+0xf00           @ GICD_SGIR
    mov     r0, #2
    str     r0, [r5, #-0xe00]        @ GICD_ISENABLER0
    mov     r6, #200
2:  ldr     r0, =0x20001             @ SGI 1 to CPU 1
    str     r0, [r5]
    wait_for_sgi 0x401              @ from CPU 1
    subs    r6, r6, #1
    bne     2b

    @ Let both CPUs add to the same number at the same time. CPU 1 finds
    @ phase 5 when it gets the next SGI. They wait for each other then, so
    @ that both begin together.
    signal  5
    dsb     ish
    ldr     r0, =0x20001             @ SGI 1 to CPU 1
    str     r0, [r5]
    wait_for 6
    signal  7
    count
    wait_for 8
    ldr     r0, =counter
    ldr     r0, [r0]
    ldr     r1, =2*COUNT
    cmp     r0, r1
    bne     fail

    @ Overwrite an instruction while CPU 1 runs it. ARMv7 allows that only for
    @ a few others, but QEMU makes no difference. It has to discard the old
    @ code even if CPU 1 is just translating it. MOVW returns the number of
    @ the version. At first, a function returns to it, and the page has other
    @ code as well. The last 128 times, the page only has this instruction and
    @ the return after it, and every other time that takes two stores. Both
    @ halves of it differ from the version before.
    ldr     r5, =frame
    ldr     r6, =REWRITTEN
    ldr     r0, =0xe12fff1e          @ bx lr
    str     r0, [r6]                 @ CPU 1 may get here before version 127
    str     r0, [r6, #4]
    str     r0, [r5, #8]             @ CPU 1 has not seen any version yet
    add     r6, r6, #0x2000
    str     r0, [r6]                 @ a function, and a call of it before:
    ldr     r0, =0xe1a0c00e          @ mov r12, lr
    ldr     r1, =0xeb000001          @ bl, which returns to the instruction
    ldr     r2, =0xe12fff1c          @ bx r12
    str     r0, [r6, #-16]
    str     r1, [r6, #-12]
    str     r2, [r6, #-4]
    @ If another vCPU translates code after a store has found its TLB entry,
    @ but before it writes, QEMU does not notice the store. For version 127,
    @ that can take long: its page has not been used for a while, so the host
    @ may have to look it up first. Without an entry, QEMU looks again after
    @ the store.
    ldr     r6, =REWRITTEN
    mcr     p15, 0, r6, c8, c7, 1    @ TLBIMVA
    dsb     ish
    isb
    ldr     r8, =(VERSIONS-1)*0x1001
1:  str     r8, [r5]                 @ the version that comes now
    dmb     ish
    cmp     r8, #0x80000             @ between versions 127 and 128
    ldrhs   r6, =REWRITTEN+0x1ff0
    ldrlo   r6, =REWRITTEN
    str     r6, [r5, #12]            @ what CPU 1 has to call
    addhs   r6, r6, #8
    ubfx    r0, r8, #12, #4
    ubfx    r1, r8, #0, #12
    orr     r0, r1, r0, lsl #16
    orr     r0, r0, #0xe3000000      @ movw r0, #(r8 & 0xffff)
    tstlo   r8, #1
    strne   r0, [r6]
    bne     3f
    strh    r0, [r6]
    lsr     r0, r0, #16
    lsl     r1, r1, #7               @ wait, each time a little shorter
2:  subs    r1, r1, #1
    bpl     2b
    strh    r0, [r6, #2]
3:  mcr     p15, 0, r6, c7, c11, 1   @ DCCMVAU
    dsb     ish
    mcr     p15, 0, r0, c7, c1, 0    @ ICIALLUIS
    dsb     ish
    str     r8, [r5, #4]             @ it is complete
    signal  10
2:  yield
    ldr     r0, [r5, #8]             @ the last one that CPU 1 has seen
    cmp     r0, r8
    bne     2b
    sub     r8, r8, #0x1000
    subs    r8, r8, #1
    bpl     1b

    @ Change the second half of a Thumb branch, which is on the next page, while
    @ CPU 1 calls it. ARMv7 allows that, and CPU 1 has to run the old branch or
    @ the new one. If QEMU does not read that half at once, it can translate a
    @ branch with one byte of each, to a function that returns 1. A change has
    @ to come just then, so this finds such a mistake in most runs, not in all.
    ldr     r6, =SPLIT
    add     r5, r6, #2
    mov     r0, #0xf000              @ b.w
    strh    r0, [r6]
    ldr     r9, =0xb8ff              @ to r5+0x200
    ldr     r8, =0xb903              @ to r5+0x208
    strh    r9, [r5]
    ldr     r0, =0x47702000          @ movs r0, #0; bx lr
    str     r0, [r5, #0x200]
    add     r0, r0, #1               @ movs r0, #1; bx lr
    str     r0, [r5, #0x8]           @ for 0xb803
    str     r0, [r5, #0x400]         @ for 0xb9ff
    add     r0, r0, #1               @ movs r0, #2; bx lr
    str     r0, [r5, #0x208]
    dsb     ish
    mcr     p15, 0, r0, c7, c1, 0    @ ICIALLUIS
    dsb     ish
    signal  12
    wait_for 13                      @ CPU 1 has run the old one
    ldr     r2, =2463534242
    ldr     r3, =CHANGES
1:  tst     r3, #1
    strhne  r8, [r5]
    strheq  r9, [r5]
    random  r2
    ubfx    r1, r2, #8, #6
2:  subs    r1, r1, #1
    bpl     2b
    subs    r3, r3, #1
    bne     1b
    mcr     p15, 0, r5, c7, c11, 1   @ DCCMVAU
    dsb     ish
    mcr     p15, 0, r0, c7, c1, 0    @ ICIALLUIS
    dsb     ish
    signal  14                       @ hints begins with an even phase
    b       hints
hints_done:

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

    @ Multiply 32-bit elements, first with an operand in the lower half of the
    @ result, and add to and subtract from the products.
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

    @ The forms that change their base register, by the size in both
    @ directions and by a register. The numbers are there twice, up to r6.
    sub     r8, r6, #64
    vldmia  r8!, {d28-d31}
    vst1.64 {d28-d31}, [r6]!
    ldr     r0, =BOUNDARY-32
    cmp     r6, r0
    bne     fail
    vldmdb  r6!, {d24-d27}
    holds   d24, 2, 1
    holds   d25, 4, 3
    holds   d26, 6, 5
    holds   d27, 8, 7
    mov     r0, #40
    vld1.64 {d18-d19}, [r8], r0
    holds   d18, 2, 1
    holds   d19, 4, 3
    vstmdb  r8!, {d26-d27}
    ldr     r0, =BOUNDARY-64
    cmp     r6, r0
    ldr     r0, =BOUNDARY-72
    cmpeq   r8, r0
    bne     fail
    ldm     r8, {r0-r3}
    cmp     r0, #5
    cmpeq   r1, #6
    cmpeq   r2, #7
    cmpeq   r3, #8
    bne     fail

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

    @ These would load the PC. The architecture calls that unpredictable.
    @ For QEMU, they are undefined. An assertion must not end QEMU here.
    ldr     r0, =undef_vectors
    mcr     p15, 0, r0, c12, c0, 0   @ VBAR
    isb
    ldr     r6, =BOUNDARY-128
    adr     r9, 1f
    .inst   0xe086e0df               @ ldrd r14, r15, [r6], pc
    b       fail
1:  adr     r9, 1f
    .inst   0xec51ff1e               @ mrrc p15, 1, pc, r1, c14 (CNTVCT)
    b       fail
1:  adr     r9, 1f
    .inst   0xec5f1f1e               @ mrrc p15, 1, r1, pc, c14
    b       fail
1:  ldr     r0, =BOUNDARY-128
    cmp     r6, r0
    bne     fail
    ldr     r0, =vectors
    mcr     p15, 0, r0, c12, c0, 0
    isb

    @ Run code with VFP switched on, and with VFP switched off, as Linux
    @ does it for each thread that it switches to. The first instruction
    @ that needs VFP is undefined then, and the handler switches it on. Go
    @ three times through the list at vfp_ways, so that the same translated
    @ code finds both.
    ldr     r0, =vfp_vectors
    mcr     p15, 0, r0, c12, c0, 0   @ VBAR
    isb
    mov     r11, #3
2:  ldr     r10, =vfp_ways
1:  ldm     r10!, {r0, r2, r3, r6}
    mov     r1, #0
    mov     r4, #6
    mov     r9, #0
    mov     r12, #0
    mov     r5, #0x3f800000          @ 1.0
    vmov    s0, r1
    vmov    s2, r5
    vmsr    fpexc, r2
    blx     r0
    mov     r5, #ON
    vmsr    fpexc, r5
    vmov    r5, s0
    ldm     r10!, {r0, r2, r3, r6}
    cmp     r12, r0
    cmpeq   r9, r2
    cmpeq   r1, r3
    cmpeq   r5, r6
    cmpeq   r4, #6
    bne     fail
    ldr     r0, =vfp_ways_end
    cmp     r10, r0
    bne     1b
    subs    r11, r11, #1
    bne     2b
    mov     r11, #UART
    mov     r0, #'S'
    b       finish
    .ltorg

secondary:
    @ Right after the reset, return to address 0 without a call before. The
    @ flash there leads back.
    adr     r9, 1f
    mov     lr, #0
    bx      lr
    b       fail
1:  bl      enable_mmu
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
    @ here while the primary may keep VA 0 in its victim TLB.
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
    @ Answer each SGI 1 with another one. CPU 0 sets phase 5 when it has the
    @ last answer, so read the phase before answering.
    ldr     r7, =GIC
    mov     r0, #2
    str     r0, [r7, #0x100]         @ GICD_ISENABLER0
    add     r7, r7, #0x10000         @ CPU interface
    mov     r0, #0xff
    str     r0, [r7, #4]             @ GICC_PMR
    mov     r0, #1
    str     r0, [r7]                 @ GICC_CTLR
2:  wait_for_sgi 1                   @ from CPU 0
    dmb     sy
    ldr     r0, [r10]
    cmp     r0, #5
    beq     3f
    ldr     r0, =0x10001             @ SGI 1 to CPU 0
    str     r0, [r8]
    b       2b
3:  signal  6
    wait_for 7
    count
    signal  8
    @ Run the instruction that CPU 0 overwrites. It has to be the version
    @ that was complete before, unless CPU 0 has begun with the next one.
    ldr     r2, =frame
    wait_for 10
4:  yield
    ldr     r3, [r2, #4]
    dmb     ish
    ldr     r6, [r2, #12]
    dsb     ish
    isb
    blx     r6
    dmb     ish
    ldr     r1, [r2]
    cmp     r1, r3
    bne     4b
    uxth    r1, r3
    cmp     r0, r1
    bne     fail
    str     r3, [r2, #8]
    cmp     r3, #0
    bne     4b
    @ Call the branch that CPU 0 changes. It leads to a function that returns 0
    @ before the first change, and to one that returns 2 after the last.
    wait_for 12
    ldr     r6, =SPLIT+1             @ Thumb
    blx     r6
    cmp     r0, #0
    bne     fail
    signal  13
4:  blx     r6
    cmp     r0, #1
    beq     fail
    ldr     r0, [r10]
    cmp     r0, #13
    beq     4b
    isb
    blx     r6
    cmp     r0, #2
    bne     fail
    @ Each time that CPU 0 sets another odd phase, be busy for 5 ms and note
    @ the time. Then interrupt CPU 0 if the phase has bit 8, or else set the
    @ next phase.
    ldr     r9, =stamp
    mov     r6, #0
4:  yield
    ldr     r0, [r10]
    cmp     r0, #0x200
    beq     2b
    tst     r0, #1
    cmpne   r0, r6
    beq     4b
    mov     r6, r0
    mrrc    p15, 1, r2, r3, c14      @ CNTVCT
    ldr     r3, =5*MS
5:  mov     r1, #1000
6:  subs    r1, r1, #1
    bne     6b
    mrrc    p15, 1, r0, r1, c14
    sub     r1, r0, r2
    cmp     r1, r3
    blo     5b
    str     r0, [r9]
    dsb     ish
    tst     r6, #0x100
    addeq   r0, r6, #1
    streq   r0, [r10]
    movne   r0, #0x10000             @ SGI 0 to CPU 0
    strne   r0, [r8]
    b       4b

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
    mov     r11, #UART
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
    mrc     p15, 4, r0, c1, c1, 0
    orr     r0, r0, #1 << 26         @ HCR.TVM
    mcr     p15, 4, r0, c1, c1, 0
    adr     r0, 1f
    msr     elr_hyp, r0
    mov     r0, #0xd3                @ supervisor mode, IRQ and FIQ masked
    msr     spsr_cxsf, r0
    eret
1:  returns 2
    returns 3
    mcr     p15, 0, r0, c6, c0, 0    @ DFAR, which HCR.TVM traps
    mov     r0, #0
    hvc     #0

    .balign 32
hyp_vectors:
    b       .
    b       .
    b       hyp_off                  @ HVC from Hyp mode
    b       .
    b       .
    b       hyp_call                 @ HVC or trap from supervisor mode
    b       .
    b       .
hyp_call:
    cmp     r0, #3                   @ the last call above and the trap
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

    @ Call patch, and return 1 in r1 unless that has been changed.
    .balign 32
patch_behind:
    mov     r8, lr
    bl      patch
behind:
    mov     r1, #1
    bx      r8

    @ Call the function at r7. After that, load r1 from r6.
    .balign 32
load_behind:
    mov     r8, lr
    blx     r7
    ldr     r1, [r6]
    setend  le
    bx      r8
big_endian:
    setend  be
    bx      lr

stay:
    bx      lr
swap:
    remap   low_pt, r4, page_b+SMALL, c7
    bx      lr
swap_all:
    ldr     r0, =low_pt
    mov     r1, #0
    str     r1, [r0]
    dsb     ishst
    mcr     p15, 0, r1, c8, c7, 0    @ TLBIALL
    dsb     ish
    isb
    ldr     r1, =page_b+SMALL
    str     r1, [r0]
    dsb     ishst
    isb
    bx      lr

    @ Page 0 is read-only now. For the store after the change, QEMU looks at
    @ the page table again, and then uses what it finds for code, too.
swap_early:
    ldr     r0, =low_pt
    ldr     r1, =page_b+SMALL
    str     r1, [r0]
    dsb     ishst
    isb
    str     r1, [r4, #0xf00]
    bx      lr

    @ Return, and leave the caller's own return address in LR.
hand_over:
    ldr     sp, =frame+4
    str     lr, [sp, #-4]!
    mov     lr, r8
    ldr     pc, [sp], #4

    @ In User mode, make a system call. In Supervisor mode, map the page at
    @ r6 to page_b for a new ASID, and go on.
call_change:
    svc     #0
    bx      lr
change:
    unmap_asid
    asid    3
    map_asid page_b
    ldr     r7, =stay
    ldr     r9, =changed
    movs    pc, lr
    .ltorg

    @ Return 15 in r1. The first call is ahead, the second one into Thumb
    @ state.
    .balign 64
calls:
    mov     r8, lr
    mov     r1, #1
    bl      1f
    add     r1, r1, #4
    blx     add_eight_thumb
    bx      r8
1:  add     r1, r1, #2
    bx      lr
add_eight:
    add     r1, r1, #8
    bx      lr

    @ Three functions that call each other in turn until r0 is 0. The result
    @ in r1 depends on the order in which they return.
    .macro deep name, next, op
    .balign 32
\name:
    push    {r0, lr}
    subs    r0, r0, #1
    moveq   r1, #0
    blne    \next
    ldr     r0, [sp]
    \op     r1, r0, r1, ror #5
    pop     {r0, pc}
    .endm
    deep    deep_add, deep_eor, add
    deep    deep_eor, deep_rsb, eor
    deep    deep_rsb, deep_add, rsb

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

    @ Each step adds another bit to r1, but only in Thumb state. The last bit
    @ is for the return address of BLX.
    .macro to_thumb bit, jump:vararg
    adr     r2, 1f
    add     r2, r2, #1
    str     r2, [r3]
    \jump
    .thumb
    .balign 4
1:  adds    r1, #\bit
    nop
    bx      pc
    nop
    .arm
    .endm
user_thumb:
    mov     r1, #0
    ldr     r3, =thumb_target
    to_thumb 1, bx r2
    to_thumb 2, blx r2
    sub     r0, r2, lr               @ 1, as LR has to be there, too
    add     r1, r1, r0, lsl #5
    to_thumb 4, mov pc, r2
    to_thumb 8, ldr pc, [r3]
    to_thumb 16, ldm r3, {pc}
    svc     #0
    .ltorg
thumb_target:
    .word   0

    @ Call the function at r7 often, and then store r2 there.
user_store:
    mov     r4, #120
1:  blx     r7
    subs    r4, r4, #1
    bne     1b
    ldr     r0, [r7]                 @ so that QEMU knows the page
    str     r2, [r7]
    svc     #0
user_call:
    blx     r7
    svc     #0

user_both:
    mov     r0, #0
    mov     r5, #0
    blx     r3
    add     r5, r5, r4
    blx     r3
    add     r5, r5, r4
    mov     r4, #0
    orr     r3, r3, #1
    blx     r3
    svc     #0
user_pair:
    mov     r1, #0
    vld1.64 {d18-d19}, [r2]
    svc     #0
user_writeback:
    mov     r0, #24
    vld1.64 {d18}, [r2]
    vld1.64 {d18}, [r2], r0
    vld1.64 {d18}, [r2]!
    svc     #0
user_neon:
    mov     r1, #1
    vmov.i32 d0, #1
    mov     r1, #2
    svc     #0

user_flash:
    ldr     r2, [r6]
    mov     r3, #0x90                @ return the ID
    str     r3, [r6]
    ldr     r4, [r6]
    ldr     r5, [r6, #4]
    mov     r3, #0xff                @ return the contents
    str     r3, [r6]
    svc     #0

    @ Shift two numbers by the number in a register, and combine the
    @ results and the carries. The flags are 0 at first.
    .macro shift type, n
    mov     r0, #\n
    .irp    number, r2, r3
    movs    r1, \number, \type r0
    adc     r5, r1, r5, ror #3
    .endr
    .endm
user_shifts:
    ldr     r2, =0x80000001
    mvn     r3, r2
    mov     r5, #0
    .irp    type, lsl, lsr, asr, ror
    .irp    n, 0, 1, 31, 32, 33, 64, 255
    shift   \type, \n
    .endr
    .endr

    @ The quotient of 0x80000000 and -1 does not fit, and x86 traps then.
    @ Here, it has to be 0x80000000, and the flags stay the same.
    mov     r0, #0x80000000
    mvn     r1, #0
    cmp     r0, #1                   @ sets C and V, but not N and Z
    sdiv    r0, r0, r1
    adc     r5, r0, r5, ror #3
    addvs   r5, r5, #1
    addpl   r5, r5, #2
    addne   r5, r5, #4
    svc     #0
    .ltorg

    @ Load from VA 0 many times, and then from r2.
    .balign 1024
long_block:
    .rept   128
    ldr     r1, [r4]
    .endr
long_load:
    ldr     r0, [r2]
    bx      lr

    @ Move the two words at r5 to r5 + 8, and add 8 to r5.
pair:
    ldrd    r0, r1, [r5], #8
    strd    r0, r1, [r5]
    bx      lr

    @ Go through the entries of walks from r5 to r8. Each has a descriptor,
    @ the place for it, an address that then leads to WALKED, and what the
    @ accesses there have to result in: a read and a write at PL1, the same
    @ at PL0, and running code at PL1 and at PL0. For each of them, a bit is
    @ set if it faults. Above these six bits, there are three bytes: what is
    @ in memory at the end, and what the reads at PL0 and at PL1 return, or
    @ 0 if they fault. It is 0x5a at first. PL1 writes 0x5b and PL0 0x5c.
walk:
    mov     r10, lr
2:  ldm     r5!, {r1-r2, r6}
    ldr     r3, =WALKED
    mov     r0, #0x5a
    str     r0, [r3]
    mov     r0, #0
    str     r0, [r2]
    dsb     ishst
    mcr     p15, 0, r6, c8, c7, 1    @ TLBIMVA
    dsb     ish
    isb
    str     r1, [r2]
    dsb     ishst
    isb
    mov     r1, #0
    mov     r7, #0
    faults  ldr r1, [r6]
    mov     r3, #0x5b
    faults  str r3, [r6]
    mov     r3, #0
    faults  ldrt r3, [r6], #0
    add     r1, r3, r1, lsl #8
    mov     r3, #0x5c
    faults  strt r3, [r6], #0
    ldr     r2, =WALKED
    ldr     r3, [r2]
    add     r3, r3, r1, lsl #8
    add     r2, r6, #4
    adr     r9, 1f
    blx     r2                       @ sets r2 to 0, if it is run
1:  cmp     r2, #1
    adc     r7, r7, r7
    mov     r0, #0xd0                @ User mode, IRQ and FIQ masked
    msr     spsr_cxsf, r0
    add     lr, r6, #12
    adr     r9, 1f
    movs    pc, lr
1:  mov     r1, r0                   @ IFAR after a fault, still in User mode
    adr     r9, 1f
    svc     #0
1:  add     r2, r6, #12
    cmp     r1, r2
    mov     r7, r7, lsl #1
    orreq   r7, r7, #1
    orr     r7, r7, r3, lsl #8
    ldr     r0, [r5], #4
    cmp     r7, r0
    bne     fail
    cmp     r5, r8
    bne     2b
    mov     lr, r10
    ldr     r10, =phase
    bx      lr
    .ltorg

    @ The entries for walk. AP is the field AP[2:0] of the descriptor. The
    @ value 4 is reserved, and QEMU gives no access then.
    .macro result bits
    .set    pl1, 0x5a
    .set    pl0, 0x5b
    .set    last, 0x5c
    .if \bits & 0b010000
    .set    pl0, 0x5a
    .endif
    .if \bits & 0b000100
    .set    last, pl0
    .endif
    .if \bits & 0b001000
    .set    pl0, 0
    .endif
    .if \bits & 0b100000
    .set    pl1, 0
    .endif
    .word   pl1<<24|pl0<<16|last<<8|\bits
    .endm
    .macro small ap, bits, more=0
    .word   WALKED+0x44e+((\ap&3)<<4)+((\ap&4)<<7)+\more, low_pt+5*4, 0x5000
    result  \bits
    .endm
    .macro section ap, bits, more=0
    .word   0x42f1100e+((\ap&3)<<10)+((\ap&4)<<13)+\more
    .word   l1+0x200*4, 0x20013000
    result  \bits
    .endm
walks:
    small   0, 0b111111
    small   1, 0b001101
    small   2, 0b000100
    small   3, 0b000000
    small   4, 0b111111
    small   5, 0b011101
    small   6, 0b010100
    small   7, 0b010100
    section 0, 0b111111
    section 1, 0b001101
    section 2, 0b000100
    section 3, 0b000000
    section 4, 0b111111
    section 5, 0b011101
    section 6, 0b010100
    section 7, 0b010100
    section 3, 0b000011, 1<<4        @ XN
    section 3, 0b000010, 1           @ PXN
    section 0, 0b000000, 1<<5        @ domain 1
    section 3, 0b111111, 2<<5        @ domain 2
    small   3, 0b000011, 1           @ XN
    small   3, 0b000000
    @ Small pages have PXN and the domain in the first-level descriptor.
    .word   low_pt+1+(1<<2), l1, 0x5000
    result  0b000010
    .word   low_pt+1+(2<<5), l1, 0x5000
    result  0b111111
    small   0, 0b111111
    .word   low_pt+1+(1<<5), l1, 0x5000
    result  0b000000
    .word   low_pt+1, l1, 0x5000
    result  0b111111
    @ A large page and a supersection. QEMU reads only one of the 16 entries
    @ that they need.
    .word   0x42f1143d, low_pt+0x53*4, 0x53000
    result  0b000000
    .word   0x42051c0e, l1+0x2f*4, 0x2f13000
    result  0b000000
walks_afe:
    small   2, 0b111111              @ the access flag is clear
    small   3, 0b000000
    section 6, 0b111111
walks_ttbr1:
    @ The first entry is for the same address as the second one, but in the
    @ table of TTBR0, where it must not be used.
    .word   0x42e11c0e, l1+0xa00*4, 0x5000
    result  0b000000
    .word   0x42f11c0e, upper_l1+0xa00*4, 0xa0013000
    result  0b000000
    small   3, 0b000000
walks_end:

numbers:
    .word   1, 2, 3, 4, 5, 6, 7, 8, 9

literal:
    ldr     r0, 1f
    bx      lr
1:  .word   0

    @ Three routines that use VFP. All of them count in r1 how far they are.
    @ The write to FPEXC may switch VFP off again in the middle of a block.
    .balign 64
vfp_arm:
    mov     r4, #0
    cmp     r6, #0
    add     r1, r1, #1
    vmoveq  s0, r1                   @ needs no VFP if r6 is not 0
    add     r1, r1, #2
    vmov    d1, r1, r6
    add     r1, r1, #4
    vmsr    fpexc, r3
    add     r1, r1, #8
    vadd.i32 d1, d1, d1
    add     r1, r1, #16
    vmov    r4, r5, d1               @ 6 in r4
    bx      lr
    @ With a length other than 0 in FPSCR, this VADD is undefined, too.
vfp_length:
    vmsr    fpscr, r3
    add     r1, r1, #1
    vadd.f32 s0, s2, s2
    add     r1, r1, #2
    bx      lr

    @ How to run them: with this FPEXC, r3 and r6. Then come the number of
    @ undefined instructions, r1 at the last of them, and r1 and s0 at the
    @ end. s0 is 0 at first, and s2 is 1.0.
    .equ    LEN2, 0x10000            @ vectors of two registers
    .equ    TWO, 0x40000000          @ 2.0
    .macro way routine, fpexc, r3, r6, undefined, at, end, s0
    .word   \routine, \fpexc, \r3, \r6, \undefined, \at, \end, \s0
    .endm
vfp_ways:
    way     vfp_arm, ON, ON, 0, 0, 0, 31, 1
    way     vfp_arm, 0, ON, 0, 1, 1, 31, 1
    way     vfp_arm, 0, ON, 1, 1, 3, 31, 0
    way     vfp_arm, 0, 0, 1, 2, 15, 31, 0
    way     vfp_arm, ON, 0, 0, 1, 15, 31, 1
    way     vfp_thumb, ON, 0, 0, 0, 0, 3, 3
    way     vfp_thumb, 0, 0, 0, 1, 3, 3, 3
    way     vfp_thumb, 0, 0, 1, 0, 0, 5, 0
    way     vfp_length, ON, 0, 0, 0, 0, 3, TWO
    way     vfp_length, ON, LEN2, 0, 1, 1, 3, TWO
    way     vfp_length, 0, LEN2, 0, 2, 1, 3, TWO
vfp_ways_end:

operands:
    .word   0, 1, 0x7fffffff, 0x80000000, 0x80000001, 0xffffffff

    @ The instructions of the random programs: which bits are random, the
    @ other bits, and how often to list them. They use r0 to r7 for data.
    @ Stores below PAGE_END and accesses across it take QEMU's slow path,
    @ because there is code on that page, and so do those to the UART.
    .macro kind random, fixed, count=1
    .rept   \count
    .word   \random, \fixed
    .endr
    .endm
kinds:
    kind    0x00f77007, 0xe0000000, 5 @ AND to RSC
    kind    0x00f77fe7, 0xe0000000, 2 @ the same with a shift
    kind    0x00577fe7, 0xe1800000   @ ORR, BIC with a shift
    kind    0x00f77067, 0xe0000000, 2 @ AND to RSC with LSR 32, ASR 32, RRX
    kind    0x00107007, 0xe1a00000, 5 @ MOV
    kind    0x00507fe7, 0xe1a00000, 2 @ MOV, MVN with a shift
    kind    0x00670007, 0xe1100000, 2 @ TST, TEQ, CMP, CMN
    kind    0x00670fe7, 0xe1100000   @ the same with a shift
    kind    0x00f77fff, 0xe2000000, 4 @ AND to RSC with a constant
    kind    0x00670fff, 0xe3100000, 2 @ TST, TEQ, CMP, CMN
    kind    0x00507fff, 0xe3a00000, 2 @ MOV, MVN
    kind    0x000070c0, 0xe3a00020   @ MOV of 32, 96, 160 or 224
    kind    0x004f7fff, 0xe3000000   @ MOVW, MOVT
    kind    0x00f77767, 0xe0000010, 3 @ AND to RSC, shifted by a register
    kind    0x00177707, 0xe0200090   @ MLA
    kind    0x00733707, 0xe0840090   @ UMULL, UMLAL, SMULL, SMLAL
    kind    0x00407c07, 0xe7a70050   @ SBFX, UBFX
    kind    0x00007407, 0xe7cf0010   @ BFI
    kind    0x00007007, 0xe16f0f10   @ CLZ
    kind    0x00007007, 0xe6ff0f30, 3 @ RBIT
    kind    0x00407087, 0xe6bf0f30, 2 @ REV, REV16, REVSH, RBIT
    kind    0x00507c07, 0xe6af0070   @ SXTB, SXTH, UXTB, UXTH
    kind    0x00577c07, 0xe6a00070   @ the same with an addition
    kind    0x00070707, 0xe780f010, 3 @ USAD8
    kind    0x00677007, 0xe1000050   @ QADD, QSUB, QDADD, QDSUB
    kind    0x00270707, 0xe710f010   @ SDIV, UDIV
    kind    0x00007000, 0xe10f0000   @ MRS from CPSR
    kind    0x00000007, 0xe128f000   @ MSR to CPSR_f
    kind    0xe0f77fe7, 0x00000000, 2 @ AND to RSC with a condition
    kind    0x60f77fe7, 0x10000000
    kind    0x20f77fe7, 0x90000000
    kind    0xe0507fff, 0x03a00000   @ MOV, MVN with a condition
    kind    0xe1000006, 0x0a000000, 2 @ B, BL forwards with a condition
    kind    0x61000006, 0x1a000000, 2
    kind    0x21000006, 0x9a000000
    kind    0x01000006, 0xea000000, 4 @ B, BL forwards
    kind    0x005071ff, 0xe5880000, 4 @ LDR, STR, LDRB, STRB in all of the data
    kind    0x00507007, 0xe5890000, 3 @ the same around PAGE_END
    kind    0x00d07004, 0xe52c0000, 2 @ the same through r12, and change it
    kind    0x00d07004, 0xe40c0000, 2
    kind    0x019000fb, 0xe80c0004, 2 @ LDM, STM
    kind    0x01900003, 0xe82c0004, 2 @ the same, and change r12
    kind    0x00806024, 0xe14c00d0   @ LDRD, STRD
    kind    0x00006f2e, 0xe1c800d0   @ the same, every other one not aligned
    kind    0x00107f0e, 0xe1c800b0, 2 @ LDRH, STRH in all of the data
    kind    0x00007f2f, 0xe1d800d0   @ LDRSB, LDRSH
    kind    0x0000701c, 0xe59b0000, 2 @ LDR from the UART
    kind    0x00007000, 0xe50b0fc0   @ STR to UARTILPR, which nothing uses
    kind    0x00077007, 0xe6500f90, 2 @ UADD8
    kind    0x00077007, 0xe6800fb0, 2 @ SEL
    kind    0x00007000, 0xe19c0f9f, 3 @ LDREX through r12
    kind    0x00003003, 0xe18c0f94, 3 @ STREX there
    kind    0x0061f0d0, 0xf408070f, 2 @ VLD1, VST1 of one register, some not
    kind    0x0060f0d0, 0xf40c070f, 2 @ aligned as they have to be
    kind    0x0021f0d0, 0xf4080a0f, 2 @ the same with two registers
    kind    0x0020e0d0, 0xf44c0a0f, 2
    kind    0x002060d0, 0xf4481a0f
    kind    0x0060e0c0, 0xf4080a2f
    kind    0x0060e0c0, 0xf40c0a2f, 2
    kind    0x0147ef0e, 0xf2800051   @ VMOV, VORR with a constant that is not 0,
    kind    0x0147ef0d, 0xf2800052   @ as a shifted 0 is unpredictable
    kind    0x0147ff0d, 0xf2800012
    kind    0x0147e70e, 0xf2800071   @ VMVN, VBIC with such a constant
    kind    0x0147f70d, 0xf2800032
    kind    0x0147e00f, 0xf2800e70   @ VMOV of 64 bits
    kind    0x017ee0ae, 0xf2000150, 4 @ VAND, VBIC, VORR, VORN, VEOR, VBSL, VBIT
    kind    0x017ff0af, 0xf2000110, 2 @ and VBIF
    kind    0x00107ffc, 0xe5aa0000, 5 @ LDR, STR that fault, and leave r10
kinds_end:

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
with_ldm:
    mov     r0, lr
    adr     lr, 1f
    ldr     sp, =frame
    str     lr, [sp]
    msr     spsr_cxsf, r1
    ldm     sp, {pc}^
1:  mov     r3, #1
    bx      r0
    .ltorg

    @ Loop until the handler changes r6. Only ask for the interrupt, by
    @ storing r0 as the phase, when the jumps of the loop have been linked.
    .balign 64
wait_irq:
    cmp     r11, #0                  @ it is not, so the block ends here
    bne     1f
    b       fail
1:  subs    r1, r1, #1
    streq   r0, [r10]
    cmp     r6, #0xff
    beq     wait_irq
    bx      lr

    @ Guests run WFE and YIELD in loops that wait for another CPU. When such
    @ a wait has taken 0.1 ms, QEMU sleeps for another 0.1 ms at each hint.
hints:
    @ Registers and flags survive all ARM forms, also those that are skipped.
    mov     r12, #0
1:  msr     apsr_nzcvq, r12
    .irp    n, 0, 1, 2, 3, 4, 5, 6, 8, 9
    add     r\n, r12, #\n
    .endr
    wfe
    yieldeq
    wfene
    yieldcs
    wfemi
    yieldvc
    mrs     lr, apsr
    .irp    n, 0, 1, 2, 3, 4, 5, 6, 8, 9
    sub     r\n, r\n, r12
    cmp     r\n, #\n
    bne     fail
    .endr
    and     lr, lr, #0xf0000000
    cmp     lr, r12
    bne     fail
    adds    r12, r12, #0x10000000
    bcc     1b
    mov     r4, #0                   @ for irq

    @ Wait for CPU 1 with each routine at waits, while it is busy for 5 ms.
    @ Before that, do the same with wait_counting. It changes a register in
    @ each round, so QEMU never sleeps there. If it did not sleep in the other
    @ one either, both would have about as many rounds. Allow 5/8 as many, and
    @ 20,480 more in case the host had little time for the first one. If the
    @ host is busy, QEMU may not get to sleep for several tries in a row. So
    @ go on until more than a fifth of them are good, or many are bad.
    ldr     r6, =waits
1:  mov     r5, #0                   @ bad tries, minus four for a good one
2:  ldr     r1, =wait_counting
    bl      rounds
    mov     r9, r0
    ldr     r1, [r6]
    bl      rounds
    lsr     r9, r9, #3
    add     r9, r9, r9, lsl #2
    add     r9, r9, #20480
    cmp     r0, r9
    addhi   r5, r5, #1
    subls   r5, r5, #4
    cmp     r5, #200
    beq     fail
    cmp     r5, #0
    bge     2b
    add     r6, r6, #4
    ldr     r0, =waits_end
    cmp     r6, r0
    bne     1b

    @ Let CPU 1 interrupt 16 such waits. They have 256 hints in a row, which
    @ usually are in one block, and QEMU takes an interrupt only between
    @ blocks. If it slept at the hints that are left then, most of these waits
    @ would end more than 4 ms late. A few may, because of the host.
    mov     r8, #0
    mov     r9, #16
    ldr     r5, [r10]
    add     r5, r5, #0x100
    add     r5, r5, #1
1:  mov     r3, #0
    mov     r6, #0xff
    str     r5, [r10]
    cpsie   i
    bl      many_hints
    cpsid   i
    since_stamp
    ldr     r1, =4*MS
    cmp     r0, r1
    addhi   r8, r8, #1
    add     r5, r5, #2
    subs    r9, r9, #1
    bne     1b
    cmp     r8, #8
    bhs     fail

    @ QEMU must not take short waits, or a loop that does something useful,
    @ for one long wait. The first 15 loops have two hints in each round, and
    @ change one of r0 to r14 after them. In the last loop, the hints are at
    @ least 5 us apart. If QEMU slept in one of them, that would take about
    @ 0.4 s or more. Two of three tries have to be faster, because the host
    @ may stop QEMU for a while.
    ldr     r2, =scratch
    mov     r0, #0
    str     r0, [r2]
4:  ldr     r2, =stamp
    mrrc    p15, 1, r0, r1, c14
    str     r0, [r2]
    .irp    n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14
    mov     r\n, #8000
1:  subs    r\n, r\n, #1
    wfe
    yield
    bne     1b
    .endr
    ldr     r2, =counter
    mov     r0, #4000
    str     r0, [r2]
1:  mrrc    p15, 1, r0, r1, c14
    add     r3, r0, #MS/200
2:  mov     r1, #100
3:  subs    r1, r1, #1
    bne     3b
    mrrc    p15, 1, r0, r1, c14
    cmp     r0, r3
    bmi     2b
    ldr     r0, [r2]
    subs    r0, r0, #1
    str     r0, [r2]
    mov     r0, #0
    mov     r1, #0
    mov     r3, #0
    wfe
    bne     1b
    since_stamp
    ldr     r1, =300*MS
    cmp     r0, r1
    ldr     r2, =scratch
    ldr     r0, [r2]
    addlo   r0, r0, #1
    addhs   r0, r0, #16
    str     r0, [r2]
    tst     r0, #32                  @ slow twice
    bne     fail
    tst     r0, #2                   @ fast twice
    beq     4b

    @ CPU 1 has nothing left to do.
    ldr     r7, =GIC+0x10000
    ldr     r10, =phase
    mov     r11, #UART
    mov     r0, #0x200
    str     r0, [r10]
    b       hints_done
    .ltorg

    @ Wait with the routine at r1 while CPU 1 is busy. Return the rounds.
rounds:
    mov     r12, lr
    ldr     r2, =counter
    mov     r0, #0
    str     r0, [r2]
    ldr     r3, [r10]
    and     r3, r3, #0x7e            @ stay below 0x100 with many tries
    add     r3, r3, #1               @ odd: CPU 1 begins
    str     r3, [r10]
    add     r3, r3, #1               @ CPU 1 is done
    blx     r1
    ldr     r0, [r2]
    bx      r12
    .ltorg

wait_counting:
    wait_with "wfe; add r1, r1, #1"
wait_wfe:
    wait_with wfe
wait_wfene:
    wait_with wfene
wait_yield:
    wait_with yield
wait_yieldne:
    wait_with yieldne
waits:
    .word   wait_wfe, wait_wfene, wait_yield, wait_yieldne
    .word   thumb_wfe, thumb_wfene, thumb_wfe_w, thumb_wfene_w
    .word   thumb_yield, thumb_yieldne, thumb_yield_w, thumb_yieldne_w
waits_end:

    @ Loop until the handler changes r6.
    .balign 2048
many_hints:
    .rept   256
    wfe
    .endr
    cmp     r6, #0xff
    beq     many_hints
    bx      lr

    @ An undefined instruction: count it in r12 and note r1 in r9. Switch
    @ VFP on, clear FPSCR, and run the instruction again.
undef:                               @ uses SP_und, which is free
    add     r12, r12, #1
    mov     r9, r1
    mov     sp, #ON
    vmsr    fpexc, sp
    mov     sp, #0
    vmsr    fpscr, sp
    mrs     sp, spsr
    tst     sp, #0x20                @ Thumb
    subeq   lr, lr, #4
    subne   lr, lr, #2
    movs    pc, lr

    .balign 32
vfp_vectors:
    b       fail
    b       undef
    b       fail
    b       fail
    b       fail
    b       fail
    b       fail
    b       fail

    .balign 32
program_vectors:
    b       fail
    b       fail
    b       fail
    b       fail
    b       program_end
    b       fail
    b       fail
    b       fail
program_end:
    cmp     r10, #0x4000             @ the base of the access that faults
    bne     fail
    stm     sp, {r0-r7, r12}
    mrs     r0, spsr
    mrc     p15, 0, r1, c6, c0, 0    @ DFAR
    mrc     p15, 0, r2, c5, c0, 0    @ DFSR
    add     r4, sp, #36
    stm     r4, {r0-r2, lr}
    ldr     lr, =program_done
    msr     spsr_c, #0xd3            @ in Supervisor mode
    movs    pc, lr
    .ltorg

    .balign 32
undef_vectors:
    b       fail
    b       undef_ok
    b       fail
    b       fail
    b       fail
    b       fail
    b       fail
    b       fail
    @ Go on at r9 after an undefined instruction. That counts only once: the
    @ next one fails, unless r9 has been set again.
undef_ok:
    mov     lr, r9
    ldr     r9, =fail
    cmp     lr, r9
    beq     fail
    movs    pc, lr
    .ltorg

    .balign 32
neon_vectors:
    b       fail
    b       undef_ok
    b       svc
    b       fail
    b       fail
    b       fail
    b       fail
    b       fail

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
    @ Go on at r9 after an abort. That counts only once: the next abort
    @ fails, unless r9 has been set again. Only PL1 can use the UART.
pabt:
    mrc     p15, 0, r0, c6, c0, 2    @ IFAR
    b       1f
dabt:
    mov     r12, lr
    mrc     p15, 0, r0, c6, c0, 0    @ DFAR
1:  mov     lr, r9
    ldr     r9, =fail
    cmp     lr, r9
    beq     fail
    movs    pc, lr
irq:                                 @ uses SP_irq, which is free
    mov     r6, r3
    ldr     sp, [r7, #0xc]           @ GICC_IAR
    str     r4, [r11, #0x38]         @ UARTIMSC = 0
    str     sp, [r7, #0x10]          @ GICC_EOIR
    subs    pc, lr, #4
    .ltorg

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
    mov     r8, lr                   @ offset 52
    blx     r7
    mov     r1, #1
    bx      r8
    .org    page_a+4088
    mov     r8, lr
    blx     r7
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
    .org    page_b+52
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

    @ Return 0x70, 0x43, 0x61 or 7 in r1 for r0 = 0 to 3.
    .thumb_func
side_thumb:
    movs    r1, #0
    cbz     r0, 1f
    adds    r1, r1, #1
    cmp     r0, #2
    beq     2f
    adds    r1, r1, #2
    subs    r2, r0, #3
    cbnz    r2, 3f
    adds    r1, r1, #4
    bx      lr
1:  adds    r1, r1, #16
2:  adds    r1, r1, #32
3:  adds    r1, r1, #64
    bx      lr

    @ Three branches ahead. Return 15 in r1 and the LR of the first in r0.
    .balign 4
    .thumb_func
ahead:
    mov     r3, lr
    movs    r1, #1
    bl      1f
ahead_link:
    nop
    .balign 4
ahead_skipped:
    adds    r1, r1, #64
    nop
1:  adds    r1, r1, #2
    b       2f
    adds    r1, r1, #64
    nop
    .balign 4
2:
ahead_target:
    adds    r1, r1, #4
    nop
    b       3f
    adds    r1, r1, #64
3:  adds    r1, r1, #8
    mov     r0, lr
    bx      r3

    @ See calls.
    .balign 64
    .thumb_func
calls_thumb:
    mov     r3, lr
    movs    r1, #1
    bl      1f
    adds    r1, r1, #4
    blx     add_eight
    bx      r3
1:  adds    r1, r1, #2
    bx      lr
    .balign 4
    .thumb_func
add_eight_thumb:
    adds    r1, r1, #8
    bx      lr

    @ See hints. Each instruction has 16 or 32 bits.
    .balign 4
    .thumb_func
thumb_wfe:
    wait_with wfe.n
    .thumb_func
thumb_wfene:
    wait_with "it ne; wfene.n"
    .thumb_func
thumb_wfe_w:
    wait_with wfe.w
    .thumb_func
thumb_wfene_w:
    wait_with "it ne; wfene.w"
    .thumb_func
thumb_yield:
    wait_with yield.n
    .thumb_func
thumb_yieldne:
    wait_with "it ne; yieldne.n"
    .thumb_func
thumb_yield_w:
    wait_with yield.w
    .thumb_func
thumb_yieldne_w:
    wait_with "it ne; yieldne.w"

    @ If r0 is 0, make a system call. Return 2 in r1 after that, or else 5.
    @ Both would be 7 if the state of the IT block were lost.
    .thumb_func
it_svc:
    mov     r3, lr                   @ SVC changes it
    movs    r1, #0
    cmp     r0, #0
    itete   eq
    svceq   #0
    addne   r1, r1, #1
    addeq   r1, r1, #2
    addne   r1, r1, #4
    bx      r3

    @ See vfp_arm. The state of the IT block has to survive the exception.
    .thumb_func
vfp_thumb:
    adds    r1, r1, #1
    cmp     r6, #0
    itte    eq
    addeq   r1, r1, #2
    vmoveq  s0, r1
    addne   r1, r1, #4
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
upper_l1: .space 16384
low_pt:   .space 1024
alias_pt: .space 1024
phase:    .space 4
scratch:  .space 4
counter:  .space 4
stamp:    .space 4
frame:    .space 32
    .balign 8
neon:     .space 256
