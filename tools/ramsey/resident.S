| SPDX-License-Identifier: BSD-2-Clause
|
| resident.S - set bits of the RAMSEY control register at every reset
|
| "ramsey RESIDENT=<file> ..." writes a copy of this module with the wanted
| bits filled in behind the mark "RSMK". Make it resident with LoadModule and
| exec runs it on every reset, before the system boots. It can also be run
| from the Shell like any program.
|
| This has to be assembly: a resident module is a bare RomTag with its code,
| without a C startup.

        .text

start:  movem.l a5/a6,-(sp)
        move.l  4.w,a6
        lea     super(pc),a5
        jsr     -30(a6)                 | exec Supervisor()
        movem.l (sp)+,a5/a6
        moveq   #0,d0
        rts

romtag: .word   0x4afc                  | RTC_MATCHWORD
        .long   romtag
        .long   endskip
        .byte   0x01                    | RTF_COLDSTART
        .byte   1                       | version
        .byte   0                       | NT_UNKNOWN
        .byte   -45                     | priority: late, but before the boot
        .long   name
        .long   idstr
        .long   start

        .ascii  "RSMK"
p_and:  .byte   0xff                    | bits to keep
p_or:   .byte   0x00                    | bits to set
p_ver:  .byte   0x0f                    | only for this RAMSEY revision
        .byte   0

super:  move.b  p_ver(pc),d0
        cmp.b   0x00DE0043,d0           | version register
        bne.s   1f
        move.b  0x00DE0003,d0           | control register
        and.b   p_and(pc),d0
        or.b    p_or(pc),d0
        move.b  d0,0x00DE0003
1:      rte

name:   .asciz  "ramsey.resident"
idstr:  .asciz  "ramsey.resident 2.0 (29.11.2026)\r\n"
        .even
endskip:
