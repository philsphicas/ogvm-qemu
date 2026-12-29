@ SPDX-License-Identifier: GPL-2.0-only
@ A Cortex-A15 on virt-8.2 with idiv=off and vfpv4=off. It has to report that
@ it has neither SDIV and UDIV nor the fused multiply-add instructions of
@ VFPv4 and Neon, and each of them has to be undefined. Expect exactly PASS.
    .syntax unified
    .arm
    .fpu    neon-vfpv4
    .arch_extension idiv
    .global _start

    .equ UART,     0x09000000

    @ Run an instruction. The handler adds 1 to r9 if it is undefined. If that
    @ is not as it should be, set r10. A branch to fail would not work from
    @ Thumb state.
    .macro run undefined, insn:vararg
    mov     r9, #0
    \insn
    cmp     r9, #\undefined
    it      ne
    movne   r10, #1
    .endm

    .macro all_kinds
    run     1, sdiv r0, r1, r2
    run     1, udiv r0, r1, r2
    run     1, vfma.f32 s0, s1, s2
    run     1, vfms.f32 s0, s1, s2
    run     1, vfnma.f32 s0, s1, s2
    run     1, vfnms.f32 s0, s1, s2
    run     1, vfma.f64 d0, d1, d2
    run     1, vfms.f64 d0, d1, d2
    run     1, vfnma.f64 d0, d1, d2
    run     1, vfnms.f64 d0, d1, d2
    run     1, vfma.f32 d0, d1, d2
    run     1, vfms.f32 d0, d1, d2
    run     1, vfma.f32 q0, q1, q2
    run     1, vfms.f32 q0, q1, q2
    run     0, mls r0, r1, r2, r3
    run     0, vmla.f32 s0, s1, s2
    run     0, vmls.f32 s0, s1, s2
    run     0, vmla.f64 d0, d1, d2
    run     0, vmls.f64 d0, d1, d2
    run     0, vmla.f32 d0, d1, d2
    run     0, vmls.f32 d0, d1, d2
    run     0, vmla.f32 q0, q1, q2
    run     0, vmls.f32 q0, q1, q2
    run     0, vcvtb.f32.f16 s0, s1
    .endm

_start:
    mov     r10, #0
    mov     r11, #UART
    movw    r0, #0x101                @ UARTEN | TXE
    str     r0, [r11, #0x30]
    ldr     r0, =vectors
    mcr     p15, 0, r0, c12, c0, 0   @ VBAR
    mrc     p15, 0, r0, c1, c0, 2    @ CPACR
    orr     r0, r0, #0xf00000
    mcr     p15, 0, r0, c1, c0, 2
    isb
    mov     r0, #0x40000000
    vmsr    fpexc, r0

    run     0, mrc p15, 0, r0, c0, c2, 0 @ ID_ISAR0
    tst     r0, #0x0f000000          @ Divide
    bne     fail
    run     0, vmrs r0, mvfr1
    lsrs    r0, r0, #28              @ SIMDFMAC
    bne     fail

    all_kinds
    blx     thumb
    cmp     r10, #0
    bne     fail
    ldr     r1, =pass
1:  ldrb    r0, [r1], #1
    cmp     r0, #0
    beq     off
    str     r0, [r11]
    b       1b
fail:
    mov     r0, #'!'
    str     r0, [r11]
off:
    dsb     sy
    ldr     r0, =0x84000008          @ PSCI SYSTEM_OFF
    hvc     #0
    b       .
    .ltorg

    .thumb
    .thumb_func
thumb:
    all_kinds
    bx      lr

    .arm
    .balign 4
undefined:
    mrs     r8, spsr
    tst     r8, #0x20                @ In Thumb state, LR points into the
    addne   lr, lr, #2               @ instruction, which has 4 bytes.
    add     r9, r9, #1
    movs    pc, lr

    .balign 32
vectors:
    b       fail
    b       undefined
    b       fail
    b       fail
    b       fail
    b       fail
    b       fail
    b       fail
pass:
    .asciz  "PASS"