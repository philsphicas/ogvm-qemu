@ SPDX-License-Identifier: GPL-2.0-only
@ One Cortex-M3 on mps2-an385. It divides by zero and traps that. The frame
@ on the stack has to hold the registers as of the division, whether the
@ block of the division has changed them or the block before it. The block
@ gives them other values after that, so nothing else needs these. Expect
@ exactly PASS on the first UART, and a reset. After FAIL come two bytes,
@ one for each case: 0x40 and a bit for each wrong word of the frame, from
@ r0, r1, r2, r3 and r12 to LR. If only the PC is wrong, the byte is 0x7f,
@ and 0x40 alone means that the other case has failed, or that something
@ else than a division by zero has been trapped. There are no such bytes if
@ only the number of exceptions is wrong.
    .syntax unified
    .thumb
    .global _start

    .equ UART,     0x40004000
    .equ WANT,     0x20000000        @ the expected frame
    .equ STACK,    0x20010000
    .equ SHCSR,    0xe000ed24
    .equ CFSR,     0xe000ed28
    .equ ROUNDS,   200

    .text
    .word   STACK, _start, bad, bad, bad, bad, usage

    @ Change r0-r3, r12 and LR in a block of their own, and note them.
    .macro change div
    lsls    r0, r7, #3
    str     r0, [r8]
    add     r1, r0, #1
    str     r1, [r8, #4]
    add     r1, r0, #2
    str     r1, [r8, #8]
    add     r1, r0, #3
    str     r1, [r8, #12]
    add     r1, r0, #4
    str     r1, [r8, #16]
    add     r1, r0, #5
    str     r1, [r8, #20]
    ldr     r1, =\div
    str     r1, [r8, #24]
    b       9f
    nop
9:  lsls    r0, r7, #3
    add     r1, r0, #1
    add     r2, r0, #2
    add     r3, r0, #3
    add     r12, r0, #4
    add     lr, r0, #5
    .endm

    .macro spoil
    mov     r0, #0
    mov     r1, #0
    mov     r2, #0
    mov     r3, #0
    mov     r12, #0
    mov     lr, #0
    .endm

    .thumb_func
_start:
    ldr     r0, =SHCSR
    mov     r1, #1 << 18             @ usage faults have a handler
    str     r1, [r0]
    mov     r1, #0x210               @ trap divisions by zero
    str     r1, [r0, #0xd14 - 0xd24]
    dsb
    isb
    ldr     r8, =WANT
    mov     r5, #77
    mov     r6, #0
    mov     r11, #0                  @ how many have been trapped

    mov     r9, #0
    mov     r7, #ROUNDS
1:  change  2f
2:  udiv    r4, r5, r6
    spoil
    subs    r7, r7, #1
    bne     1b
    mov     r10, r9

    mov     r9, #0
    mov     r7, #ROUNDS
3:  change  5f
    b       4f
    nop
4:
5:  sdiv    r4, r5, r6
    spoil
    subs    r7, r7, #1
    bne     3b

    ldr     r4, =UART
    mov     r0, #16
    str     r0, [r4, #16]            @ the least divisor
    mov     r0, #1
    str     r0, [r4, #8]             @ transmit
    adr     r1, pass
    orrs    r0, r9, r10
    bne     6f
    cmp     r11, #2 * ROUNDS
    beq     7f
6:  adr     r1, wrong
7:  ldrb    r0, [r1], #1
    cbz     r0, 8f
    bl      put
    b       7b
8:  orrs    r0, r9, r10
    beq     reset
    mov     r0, r10
    bl      code
    mov     r0, r9
    bl      code
reset:
    ldr     r0, =0xe000ed0c
    ldr     r1, =0x05fa0004          @ SYSRESETREQ
    str     r1, [r0]
    dsb
    b       .

code:
    cmp     r0, #0x40
    it      eq
    moveq   r0, #0x3f
    and     r0, r0, #0x3f
    orr     r0, r0, #0x40
put:
    ldr     r2, [r4, #4]
    tst     r2, #1                   @ the buffer is full
    bne     put
    str     r0, [r4]
    bx      lr

    @ Check why it was trapped, compare the frame, and go on after the
    @ division. Take its address from WANT, in case that in the frame is wrong.
    .thumb_func
usage:
    ldr     r0, =CFSR
    ldr     r1, [r0]
    str     r1, [r0]                 @ clears what is set
    cmp     r1, #1 << 25             @ it was a division by zero
    it      ne
    orrne   r9, r9, #0x80
    mov     r2, #0
1:  mov     r1, sp
    ldr     r0, [r1, r2, lsl #2]
    ldr     r1, [r8, r2, lsl #2]
    cmp     r0, r1
    beq     2f
    mov     r1, #1
    lsls    r1, r1, r2
    orr     r9, r9, r1
2:  adds    r2, r2, #1
    cmp     r2, #7
    bne     1b
    add     r11, r11, #1
    ldr     r0, [r8, #24]
    adds    r0, r0, #4
    str     r0, [sp, #24]
    bx      lr

    .thumb_func
bad:
    b       .
    .ltorg
pass:
    .asciz  "PASS"
    .balign 4
wrong:
    .asciz  "FAIL"
    .balign 4
