| SPDX-License-Identifier: BSD-2-Clause
|
| probe.S - try a RAMSEY control register value on the fast RAM, 68030 only
|
| ramsey.c copies the code between _probe_start and _probe_end into chip RAM
| and runs it there in supervisor mode. While the value under test is in the
| control register, the fast RAM cannot be trusted: with the wrong DRAMs for
| page mode or burst mode, or too slow ones for skip mode, it returns wrong
| data. So between the two writes to the control register this code
|   - runs from chip RAM, which RAMSEY has nothing to do with,
|   - keeps everything in registers: no stack, no subroutine calls,
|   - has all interrupts masked,
|   - has the MMU switched off, so that no table walk reads from fast RAM.
| That is why it is assembly; everything else is in ramsey.c.
|
| What it does, for every bank and several times with different patterns:
|   1  normal setting:  write pattern A to 8 long words at T and its
|                       complement to 8 long words at ALT (another row of the
|                       same bank)
|   2  value on trial:  read T in sequence (page hits)
|   3                   read T and ALT in turns (page misses)
|   4                   write pattern B: 4 long words in sequence at T and at
|                       ALT (page hits), 4 in turns (page misses)
|   6                   if asked for: read T through the data cache with
|                       burst enabled, one line from its first long word and
|                       one from its third (the burst has to wrap, or stop)
|   7  normal setting:  read everything back: were the writes of 4 right?
| The memory is put back as it was. P_RESULT is 0 if all of it was right.

        .text
        .globl  _call_probe
        .globl  _probe_start
        .globl  _probe_end

| struct probe in ramsey.c
        .equ    P_ADDR,   0             | T of the 4 banks, 0: no such bank
        .equ    P_ALT,    16            | ALT of the 4 banks
        .equ    P_OLD,    32            | control register value to return to
        .equ    P_NEW,    36            | control register value on trial
        .equ    P_FLAGS,  40            | bit 0: do the burst reads
        .equ    P_LOOPS,  44
        .equ    P_RESULT, 48            | 0, or stage << 8 | bank
        .equ    P_GOT,    52
        .equ    P_WANT,   56
        .equ    P_FAIL,   60            | address of the wrong long word
        .equ    P_TC,     64            | MMU translation control as it was
        .equ    P_TC0,    68            | the same with the enable bit clear
        .equ    P_SAVE,   72            | 4 banks x 16 long words

        .equ    CACR_ED,  0x0100        | 68030: data cache on
        .equ    CACR_CD,  0x0800        |        clear data cache
        .equ    CACR_DBE, 0x1000        |        data burst enable
        .equ    CACR_NODATA, 0xffffeeff |        all but ED and DBE ("|" starts a comment)

        .equ    CTL_MASK, 0x97          | page, burst, wrap, skip, bit 7

        .macro  NEXT                    | next pattern word in d0
        rol.l   #5,d0
        addi.l  #0x9E3779B9,d0
        .endm

        .macro  SEED_B                  | first word of pattern B in d0
        move.l  d4,d0
        swap    d0
        eori.l  #0x0F0F0F0F,d0
        .endm

        .macro  CONTROL offs            | write a control value, wait for it
        move.b  \offs+3(a4),d0
        move.b  d0,(a6)
        move.w  #0x7fff,d1
9:      move.b  (a6),d2
        eor.b   d0,d2
        andi.b  #CTL_MASK,d2
        dbeq    d1,9b
        .endm

        .macro  DCACHE_OFF              | data cache off and empty
        move.l  d6,d0
        andi.l  #CACR_NODATA,d0
        ori.l   #CACR_CD,d0
        movec   d0,cacr
        .endm

| void call_probe(APTR code (a1), struct probe *p (a0))
| Runs the code in supervisor mode. It gets p in a0 and ends with rte.
_call_probe:
        movem.l d2-d7/a2-a6,-(sp)
        move.l  a1,a5
        move.l  4.w,a6
        jsr     -30(a6)                 | exec Supervisor()
        movem.l (sp)+,d2-d7/a2-a6
        rts

| ----------------------------------------------------------------------
| registers: a4 struct probe   a6 control register   a2 bank table
|            a0 T   a1 ALT   d4 seed   d5 loops   d6 CACR   d7 banks left
_probe_start:
        move.l  a0,a4
        ori.w   #0x0700,sr
        movec   cacr,d6
        DCACHE_OFF
        .word   0xf02c,0x4200,P_TC      | pmove tc,P_TC(a4)
        move.l  P_TC(a4),d0
        bclr    #31,d0
        move.l  d0,P_TC0(a4)
        .word   0xf02c,0x4000,P_TC0     | pmove P_TC0(a4),tc: MMU off
        lea     0x00DE0003,a6
        clr.l   P_RESULT(a4)

        | keep what is in the memory under test
        lea     P_SAVE(a4),a3
        move.l  a4,a2
        moveq   #3,d7
1:      move.l  P_ADDR(a2),d0
        beq.s   3f
        move.l  d0,a0
        move.l  P_ALT(a2),a1
        moveq   #7,d1
2:      move.l  (a0)+,(a3)+
        move.l  (a1)+,(a3)+
        dbra    d1,2b
        bra.s   4f
3:      lea     64(a3),a3
4:      addq.l  #4,a2
        dbra    d7,1b

        move.l  P_LOOPS(a4),d5
        move.l  #0x5AC3A53C,d4

loop:   move.l  a4,a2
        moveq   #3,d7

bank:   move.l  P_ADDR(a2),d0
        beq     nextbank
        move.l  d0,a0
        move.l  P_ALT(a2),a1

        | 1: pattern A, normal setting
        move.l  d4,d0
        moveq   #7,d1
1:      move.l  d0,(a0)+
        move.l  d0,d2
        not.l   d2
        move.l  d2,(a1)+
        NEXT
        dbra    d1,1b
        lea     -32(a0),a0
        lea     -32(a1),a1

        CONTROL P_NEW
        bne     fail_ctl

        | 2: reads in sequence
        moveq   #2,d3
        move.l  d4,d0
        moveq   #7,d1
1:      move.l  (a0)+,d2
        cmp.l   d0,d2
        bne     fail_t
        NEXT
        dbra    d1,1b
        lea     -32(a0),a0

        | 3: reads in turns
        moveq   #3,d3
        move.l  d4,d0
        moveq   #7,d1
1:      move.l  (a0)+,d2
        cmp.l   d0,d2
        bne     fail_t
        not.l   d0
        move.l  (a1)+,d2
        cmp.l   d0,d2
        bne     fail_a
        not.l   d0
        NEXT
        dbra    d1,1b
        lea     -32(a0),a0
        lea     -32(a1),a1

        | 4: pattern B, written with the value on trial
        SEED_B
        moveq   #3,d1
1:      move.l  d0,(a0)+
        NEXT
        dbra    d1,1b
        SEED_B
        moveq   #3,d1
1:      move.l  d0,d2
        not.l   d2
        move.l  d2,(a1)+
        NEXT
        dbra    d1,1b
        moveq   #3,d1
1:      move.l  d0,(a0)+
        move.l  d0,d2
        not.l   d2
        move.l  d2,(a1)+
        NEXT
        dbra    d1,1b
        lea     -32(a0),a0
        lea     -32(a1),a1

        | 6: burst reads through the data cache
        btst    #0,P_FLAGS+3(a4)
        beq.s   noburst
        moveq   #6,d3
        move.l  d6,d0
        ori.l   #CACR_ED+CACR_CD+CACR_DBE,d0
        movec   d0,cacr
        SEED_B
        moveq   #3,d1                   | the first read fills the line
1:      move.l  (a0)+,d2
        cmp.l   d0,d2
        bne     fail_t
        NEXT
        dbra    d1,1b
        tst.l   8(a0)                   | second line, from its third long word
        moveq   #3,d1
1:      move.l  (a0)+,d2
        cmp.l   d0,d2
        bne     fail_t
        NEXT
        dbra    d1,1b
        lea     -32(a0),a0
        DCACHE_OFF
noburst:

        CONTROL P_OLD

        | 7: the writes of 4, read with the normal setting
        moveq   #7,d3
        SEED_B
        moveq   #7,d1
1:      move.l  (a0)+,d2
        cmp.l   d0,d2
        bne     fail_t
        not.l   d0
        move.l  (a1)+,d2
        cmp.l   d0,d2
        bne     fail_a
        not.l   d0
        NEXT
        dbra    d1,1b

nextbank:
        addq.l  #4,a2
        dbra    d7,bank
        rol.l   #7,d4
        addi.l  #0x01234567,d4
        subq.l  #1,d5
        bne     loop
        bra.s   finish

fail_ctl:
        moveq   #0,d0
        move.b  (a6),d0                 | what RAMSEY reads back
        move.l  d0,P_GOT(a4)
        move.l  #0xff00,P_RESULT(a4)
        bra.s   finish
fail_t: lea     -4(a0),a3
        bra.s   fail
fail_a: lea     -4(a1),a3
fail:   move.l  d2,P_GOT(a4)
        move.l  d0,P_WANT(a4)
        move.l  a3,P_FAIL(a4)
        moveq   #3,d1
        sub.w   d7,d1                   | bank
        lsl.w   #8,d3
        or.w    d1,d3
        move.l  d3,P_RESULT(a4)

finish: DCACHE_OFF
        CONTROL P_OLD

        | put the memory back
        lea     P_SAVE(a4),a3
        move.l  a4,a2
        moveq   #3,d7
1:      move.l  P_ADDR(a2),d0
        beq.s   3f
        move.l  d0,a0
        move.l  P_ALT(a2),a1
        moveq   #7,d1
2:      move.l  (a3)+,(a0)+
        move.l  (a3)+,(a1)+
        dbra    d1,2b
        bra.s   4f
3:      lea     64(a3),a3
4:      addq.l  #4,a2
        dbra    d7,1b

        move.l  d6,d0                   | caches as they were, data cache empty
        ori.l   #CACR_CD,d0
        movec   d0,cacr
        .word   0xf02c,0x4000,P_TC      | pmove P_TC(a4),tc: MMU as it was
        rte
_probe_end:
