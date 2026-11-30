/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * ramsey - show, test and change the settings of the RAMSEY DRAM controller
 *          of the Amiga 3000 and 4000 (Commodore RAMSEY or ReRamsey)
 *
 * It does what these four did, and what they left out:
 *   ramsey 1.02 (Supervisor Software, 1991)   page, burst, wrap, show
 *   SetRamsey 1.50 (Nic Wilson, 1991)         the same and the refresh rate
 *   SpeedRamsey 1.2a (Holger Lubitz, 1993)    skip mode (it could only toggle)
 *   SpeedRamsey 1.0 (Christian Sauer, 2004)   skip mode as a resident module
 * New here:
 *   - skip mode on and off, fast page miss (bit 7, ReRamsey only)
 *   - every setting that can make the RAM unreliable is tried on the RAM
 *     first, by code that runs from chip RAM (probe.S). The test of the old
 *     tools, a write in page mode that is read back, proves nothing when the
 *     data cache answers the read.
 *   - PROBE tells which settings work on this machine
 *   - it tells a ReRamsey from a Commodore rev G chip, which both report
 *     the same version (see chip_kind)
 *   - RESIDENT writes a module that makes the settings at every reset
 *
 * The control register keeps its contents over a keyboard reset. Only
 * switching the Amiga off sets it back.
 */
#include <exec/types.h>
#include <exec/memory.h>
#include <exec/execbase.h>
#include <dos/dos.h>
#include <dos/rdargs.h>
#include <proto/exec.h>
#include <proto/dos.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "resident_bin.h"       /* resident.S, assembled: resident_bin[] */

#define RAMSEY_CONTROL ((volatile UBYTE *) 0x00DE0003)
#define RAMSEY_VERSION ((volatile UBYTE *) 0x00DE0043)

#define REV_D 0x0d              /* Ramsey-04 */
#define REV_G 0x0f              /* Ramsey-07 and ReRamsey */

#define CTL_PAGE  0x01
#define CTL_BURST 0x02
#define CTL_WRAP  0x04
#define CTL_SIZE  0x08          /* 1: 1M x 4 DRAMs */
#define CTL_SKIP  0x10          /* rev G. Rev D: 1: DRAMs 4 bits wide */
#define CTL_RR    0x60          /* refresh rate */
#define CTL_FAST  0x80          /* ReRamsey: fast page miss. Commodore: TEST */
#define CTL_MODES (CTL_PAGE | CTL_BURST | CTL_WRAP | CTL_SKIP | CTL_FAST)

const char version[] = "$VER: ramsey 2.0 (29.11.2026)";

static const char template[] =
    "PAGE=STATIC/S,NOPAGE=NOSTATIC/S,BURST/S,NOBURST/S,WRAP/S,NOWRAP/S,"
    "SKIP/S,NOSKIP/S,FASTMISS/S,NOFASTMISS/S,REFRESH/K,PROBE/S,RERAMSEY/S,"
    "FORCE/S,RESIDENT/K,QUIET/S";
enum { A_PAGE, A_NOPAGE, A_BURST, A_NOBURST, A_WRAP, A_NOWRAP, A_SKIP, A_NOSKIP,
       A_FAST, A_NOFAST, A_REFRESH, A_PROBE, A_RERAMSEY, A_FORCE, A_RESIDENT,
       A_QUIET, A_COUNT };

/* probe.S; the offsets are repeated there */
struct probe {
    ULONG addr[4];              /* test address in each bank, 0: no bank */
    ULONG alt[4];               /* a second one, in another row */
    ULONG old_ctl;
    ULONG new_ctl;
    ULONG flags;                /* bit 0: with burst reads */
    ULONG loops;
    ULONG result;               /* 0: all right, or stage << 8 | bank */
    ULONG got, want;
    ULONG fail;                 /* address */
    ULONG tc, tc0;
    ULONG save[64];
};
extern UBYTE probe_start[], probe_end[];
extern void call_probe(APTR code __asm("a1"), struct probe *p __asm("a0"));

extern struct ExecBase *SysBase;

static UBYTE ver;               /* version register */
static int quiet;

/* ------------------------------------------------------------ registers */

/* RAMSEY only answers in supervisor mode */
static UBYTE reg_read(volatile UBYTE *reg)
{
    APTR ssp = SuperState();
    UBYTE v = *reg;
    if (ssp)
        UserState(ssp);
    return v;
}

/* write the control register and wait until RAMSEY has taken it over */
static int ctl_write(UBYTE v, UBYTE *got)
{
    ULONG n;
    APTR ssp;

    Disable();
    ssp = SuperState();
    *RAMSEY_CONTROL = v;
    for (n = 1 << 16; n > 0; n--) {
        *got = *RAMSEY_CONTROL;
        if (((*got ^ v) & (CTL_MODES | CTL_RR)) == 0)
            break;
    }
    if (ssp)
        UserState(ssp);
    Enable();
    return n != 0;
}

/* --------------------------------------------------------- which chip? */

/*
 * ReRamsey or a Commodore rev G chip? Both report $0F. But a Commodore
 * RAMSEY only takes a changed control bit over at its next refresh: read
 * right after the write, the register still shows the old value most of the
 * time (measured on an A3000/25: in 9 of 10 changes, for up to 8 reads).
 * ReRamsey loads the register during the write cycle, so the first read
 * always shows the new value.
 *
 * WRAP is changed 32 times for this. Both values of WRAP are right for any
 * RAM, and the register ends as it was.
 *
 * 1: ReRamsey, 0: Commodore chip, -1: cannot tell (not rev G, or refresh is
 * off and a Commodore chip would never take the change).
 */
static int chip_kind(void)
{
    static int kind = -2;
    volatile ULONG sink = 0;
    ULONG n, spin;
    UBYTE old, v;
    APTR ssp;
    int i, late = 0;

    if (kind != -2)
        return kind;
    old = reg_read(RAMSEY_CONTROL);
    if (ver != REV_G || (old & CTL_RR) == CTL_RR)
        return kind = -1;
    v = old;
    for (i = 0; i < 32; i++) {
        for (spin = 0; spin < (ULONG)(i * 7) % 29; spin++)
            sink += spin;                       /* another moment between two refreshes */
        v ^= CTL_WRAP;
        Disable();
        ssp = SuperState();
        *RAMSEY_CONTROL = v;
        if ((*RAMSEY_CONTROL ^ v) & CTL_WRAP)
            late++;
        for (n = 0; ((*RAMSEY_CONTROL ^ v) & CTL_WRAP) && n < 65536; n++)
            ;
        if (ssp)
            UserState(ssp);
        Enable();
    }
    (void)sink;
    return kind = (late == 0);
}

/* ------------------------------------------------------------------ show */

static const char *onoff(int on) { return on ? "on " : "off"; }

static ULONG bank_size(UBYTE ctl) { return (ctl & CTL_SIZE) ? 0x400000 : 0x100000; }
static ULONG bank_base(UBYTE ctl, int n)
{
    return ((ctl & CTL_SIZE) ? 0x07000000 : 0x07c00000) + n * bank_size(ctl);
}

static void show(UBYTE c)
{
    static const char *refresh[] = { "every 154 clocks", "every 238 clocks",
                                     "every 380 clocks", "off" };
    static const char *drams_d[] = { "1M x 1", "unknown", "256K x 4", "1M x 4" };
    struct MemHeader *mh;
    ULONG lo = 0xffffffff, hi = 0, total = 0, cacr;

    int kind = chip_kind();

    if (ver == REV_G)
        printf("RAMSEY rev G ($0F): %s\n", kind == 1 ? "ReRamsey" :
               kind == 0 ? "Commodore Ramsey-07" : "Ramsey-07 or ReRamsey");
    else if (ver == REV_D)
        printf("RAMSEY rev D ($0D): Ramsey-04\n");
    else
        printf("RAMSEY of an unknown revision ($%02lx)\n", (ULONG)ver);
    printf("Control register $%02lx\n", (ULONG)c);
    printf("  Page mode   %s\n", onoff(c & CTL_PAGE));
    printf("  Burst mode  %s   wrap %s\n", onoff(c & CTL_BURST), onoff(c & CTL_WRAP));
    if (ver == REV_D) {
        printf("  DRAMs       %s\n", drams_d[(c >> 3) & 3]);
    } else {
        printf("  Skip mode   %s   %s clocks per access at 25 MHz\n",
               onoff(c & CTL_SKIP), (c & CTL_SKIP) ? "4" : "5");
        if (kind == 1)
            printf("  Fast miss   %s   a page miss takes one clock less\n", onoff(c & CTL_FAST));
        else if (kind == 0)
            printf("  TEST        %s\n", onoff(c & CTL_FAST));
        else
            printf("  Bit 7       %s   fast page miss (ReRamsey), TEST (Commodore chip)\n",
                   onoff(c & CTL_FAST));
        printf("  DRAMs       %s, %ld MB in a bank\n",
               (c & CTL_SIZE) ? "1M x 4" : "256K x 4", bank_size(c) >> 20);
    }
    printf("  Refresh     %s\n", refresh[(c >> 5) & 3]);

    Forbid();
    for (mh = (struct MemHeader *)SysBase->MemList.lh_Head; mh->mh_Node.ln_Succ;
         mh = (struct MemHeader *)mh->mh_Node.ln_Succ) {
        ULONG l = (ULONG)mh->mh_Lower, u = (ULONG)mh->mh_Upper;
        if (l >= 0x07000000 && u <= 0x08000000) {
            if (l < lo) lo = l;
            if (u > hi) hi = u;
            total += u - l;
        }
    }
    Permit();
    if (total)
        printf("Motherboard fast RAM: %ld MB in use, $%08lx-$%08lx\n",
               (total + 0x80000) >> 20, lo & ~0xffffUL, hi - 1);
    else
        printf("No motherboard fast RAM in use\n");

    cacr = CacheControl(0, 0);
    printf("CPU caches: instructions %s%s, data %s%s\n",
           (cacr & CACRF_EnableI) ? "on" : "off", (cacr & CACRF_IBE) ? " with burst" : "",
           (cacr & CACRF_EnableD) ? "on" : "off", (cacr & CACRF_DBE) ? " with burst" : "");
    if ((c & CTL_BURST) && !(cacr & (CACRF_IBE | CACRF_DBE)))
        printf("Burst mode has no effect before the CPU asks for bursts: CPU BURST\n");
}

/* ----------------------------------------------------------------- trial */

/* a few frames of the display, without Wait(): we are in Forbid() */
static void wait_frames(int n)
{
    volatile UWORD *vposr = (volatile UWORD *) 0x00dff004;
    ULONG guard = 2000000;
    int top, last = 1;

    while (n > 0 && guard-- > 0) {
        top = (vposr[0] & 1) == 0 && (vposr[1] >> 8) < 0x20;
        if (top && !last)
            n--;
        last = top;
    }
}

static int is_68030(void)
{
    return (SysBase->AttnFlags & AFF_68030) && !(SysBase->AttnFlags & AFF_68040);
}

/*
 * Try the control register value newc on the fast RAM, see probe.S.
 * 1: everything was right. 0: it was not, *r tells what. -1: could not try.
 */
static int trial(UBYTE oldc, UBYTE newc, struct probe *r)
{
    ULONG codelen = probe_end - probe_start;
    ULONG size = sizeof(struct probe) + codelen;
    struct probe *p;
    int n, banks = 0;

    p = AllocMem(size, MEMF_CHIP | MEMF_CLEAR);
    if (!p)
        return -1;
    for (n = 0; n < 4; n++) {
        ULONG t = bank_base(oldc, n) + 0x20100;        /* long word 0 of a cache line */
        if (TypeOfMem((APTR)t) && TypeOfMem((APTR)(t + 0x80000))) {
            p->addr[n] = t;
            p->alt[n] = t + 0x80000;                    /* same bank, other row */
            banks++;
        }
    }
    if (banks == 0) {
        FreeMem(p, size);
        return -1;
    }
    p->old_ctl = oldc;
    p->new_ctl = newc;
    p->flags = (newc & CTL_BURST) ? 1 : 0;
    p->loops = 16;
    CopyMem(probe_start, p + 1, codelen);
    CacheClearU();

    /* No other task from here on, and time for a disk transfer that is
       under way to end: the SCSI chip must not move data into the fast RAM
       while the value is on trial. */
    Forbid();
    wait_frames(10);
    call_probe(p + 1, p);
    Permit();

    *r = *p;
    FreeMem(p, size);
    return r->result == 0;
}

static void explain(UBYTE ctl, const struct probe *r)
{
    const char *what;

    if (r->result == 0xff00) {
        printf("  RAMSEY did not take the value: the register read $%02lx\n", r->got);
        return;
    }
    switch (r->result >> 8) {
        case 2:  what = "read in sequence"; break;
        case 3:  what = "read after another row"; break;
        case 6:  what = "read in a burst"; break;
        default: what = "written with this setting"; break;
    }
    printf("  wrong data, %s, in the bank at $%08lx:\n"
           "  $%08lx held $%08lx instead of $%08lx\n",
           what, bank_base(ctl, (int)(r->result & 3)), r->fail, r->got, r->want);
}

static void names(UBYTE c, char *buf)
{
    buf[0] = 0;
    if (c & CTL_PAGE)  strcat(buf, " PAGE");
    if (c & CTL_BURST) strcat(buf, " BURST");
    if (c & CTL_WRAP)  strcat(buf, " WRAP");
    if (c & CTL_SKIP)  strcat(buf, " SKIP");
    if (c & CTL_FAST)  strcat(buf, " FASTMISS");
}

/* PROBE: which settings work on this machine? */
static int probe_all(UBYTE oldc, int reramsey)
{
    static const struct { UBYTE bits, need; const char *name; } t[] = {
        { CTL_SKIP,             0,        "Skip mode" },
        { CTL_PAGE,             0,        "Page mode" },
        { CTL_BURST,            0,        "Burst mode" },
        { CTL_BURST | CTL_WRAP, CTL_BURST, "Burst mode with wrap" },
        { CTL_PAGE | CTL_FAST,  CTL_PAGE, "Fast page miss" },
    };
    UBYTE plain = oldc & ~CTL_MODES, good = 0;
    struct probe r;
    char buf[48];
    int i, res;

    if (!is_68030()) {
        printf("The settings can only be tried with a 68030.\n");
        return RETURN_ERROR;
    }
    printf("Trying the settings on the fast RAM (a short test, not a memory test):\n");
    for (i = 0; i < 5; i++) {
        if ((t[i].bits & CTL_SKIP) && ver != REV_G)
            continue;
        if ((t[i].bits & CTL_FAST) && (!reramsey || ver != REV_G))
            continue;
        if ((good & t[i].need) != t[i].need)
            continue;                           /* what it builds on failed */
        res = trial(oldc, plain | t[i].bits, &r);
        if (res < 0) {
            printf("No motherboard fast RAM to try them on, or no chip RAM free.\n");
            return RETURN_ERROR;
        }
        printf("%-22s%s\n", t[i].name, res ? "works" : "FAILS");
        if (res)
            good |= t[i].bits;
        else
            explain(oldc, &r);
    }
    if (good & (good - 1)) {                    /* more than one: all together */
        res = trial(oldc, plain | good, &r);
        printf("%-22s%s\n", "All of these together", res > 0 ? "work" : "FAIL");
        if (res <= 0) {
            explain(oldc, &r);
            return RETURN_WARN;
        }
    }
    if (good) {
        names(good, buf);
        printf("To switch them on: ramsey%s%s\n", buf, (good & CTL_FAST) ? " RERAMSEY" : "");
    } else {
        printf("None of them works here. Keep the settings as they are.\n");
    }
    if (ver == REV_G && !reramsey)
        printf("Fast page miss was not tried: this is not a ReRamsey.\n");
    return RETURN_OK;
}

/* -------------------------------------------------------------- resident */

static int write_resident(const char *name, UBYTE keep, UBYTE set)
{
    static UBYTE image[sizeof(resident_bin)];
    ULONG i;
    FILE *f;

    memcpy(image, resident_bin, sizeof(image));
    for (i = 0; i + 8 <= sizeof(image); i++)
        if (memcmp(image + i, "RSMK", 4) == 0)
            break;
    if (i + 8 > sizeof(image)) {
        printf("The resident module in this program is damaged.\n");
        return 0;
    }
    image[i + 4] = keep;
    image[i + 5] = set;
    image[i + 6] = ver;
    f = fopen(name, "wb");
    if (!f || fwrite(image, 1, sizeof(image), f) != sizeof(image)) {
        printf("Cannot write %s\n", name);
        if (f)
            fclose(f);
        return 0;
    }
    fclose(f);
    return 1;
}

/* ------------------------------------------------------------------ main */

int main(int argc, char **argv)
{
    LONG arg[A_COUNT];
    struct RDArgs *rda;
    UBYTE oldc, newc, got, set = 0, clr = 0;
    struct probe r;
    char buf[48];
    int rc = RETURN_OK, force, reramsey, res;

    if (argc == 0)
        return 0;                               /* from Workbench: nothing to say */
    memset(arg, 0, sizeof(arg));
    rda = ReadArgs((STRPTR)template, arg, NULL);
    if (!rda) {
        PrintFault(IoErr(), (STRPTR)"ramsey");
        return RETURN_ERROR;
    }
    quiet = arg[A_QUIET] != 0;
    force = arg[A_FORCE] != 0;
    reramsey = arg[A_RERAMSEY] != 0;

    /* RAMSEY sits next to Gary, and only these machines have the battery
       backed memory resource. Elsewhere the addresses mean something else. */
    if (!OpenResource((STRPTR)"battmem.resource") && !force) {
        printf("This is not an Amiga 3000 or 4000: no RAMSEY here.\n");
        rc = RETURN_FAIL;
        goto out;
    }
    ver = reg_read(RAMSEY_VERSION);
    oldc = reg_read(RAMSEY_CONTROL);

    if (arg[A_PAGE])    set |= CTL_PAGE;
    if (arg[A_NOPAGE])  clr |= CTL_PAGE;
    if (arg[A_BURST])   set |= CTL_BURST;
    if (arg[A_NOBURST]) clr |= CTL_BURST;
    if (arg[A_WRAP])    set |= CTL_WRAP;
    if (arg[A_NOWRAP])  clr |= CTL_WRAP;
    if (arg[A_SKIP])    set |= CTL_SKIP;
    if (arg[A_NOSKIP])  clr |= CTL_SKIP;
    if (arg[A_FAST])    set |= CTL_FAST;
    if (arg[A_NOFAST])  clr |= CTL_FAST;
    if (set & clr) {
        printf("A setting cannot be switched on and off at the same time.\n");
        rc = RETURN_ERROR;
        goto out;
    }
    if (arg[A_REFRESH]) {
        const char *s = (const char *)arg[A_REFRESH];
        clr |= CTL_RR;
        if (strcmp(s, "154") == 0)      set |= 0x00;
        else if (strcmp(s, "238") == 0) set |= 0x20;
        else if (strcmp(s, "380") == 0) set |= 0x40;
        else if (stricmp(s, "OFF") == 0) {
            if (!force) {
                printf("Without refresh the DRAMs lose their contents. REFRESH=OFF needs FORCE.\n");
                rc = RETURN_ERROR;
                goto out;
            }
            set |= 0x60;
        } else {
            printf("REFRESH is 154, 238 or 380 clocks, or OFF.\n");
            rc = RETURN_ERROR;
            goto out;
        }
        clr &= ~(set & CTL_RR);
    }

    if (ver != REV_D && ver != REV_G && (set | clr) && !force) {
        printf("The version register reads $%02lx, neither rev D ($0D) nor rev G ($0F).\n"
               "Nothing was changed. FORCE changes the register anyway.\n", (ULONG)ver);
        rc = RETURN_FAIL;
        goto out;
    }
    if (((set | clr) & CTL_SKIP) && ver != REV_G) {
        printf("Skip mode needs a RAMSEY rev G. In rev D this bit is the width of the DRAMs.\n");
        rc = RETURN_ERROR;
        goto out;
    }
    if (((set | clr) & CTL_FAST) && ver != REV_G) {
        printf("Fast page miss needs a ReRamsey.\n");
        rc = RETURN_ERROR;
        goto out;
    }
    /* RERAMSEY overrides what chip_kind() found */
    if (((set & CTL_FAST) || arg[A_PROBE]) && !reramsey)
        reramsey = chip_kind() == 1;
    if ((set & CTL_FAST) && !reramsey) {
        printf("Fast page miss is bit 7 of the control register, and this looks like a\n"
               "Commodore RAMSEY, where that bit is TEST. Nothing was changed.\n"
               "If a ReRamsey is fitted after all, say so: ramsey FASTMISS RERAMSEY\n");
        rc = RETURN_ERROR;
        goto out;
    }

    if (arg[A_PROBE]) {
        rc = probe_all(oldc, reramsey);
        goto out;
    }

    newc = (oldc & ~clr) | set;
    if ((newc & CTL_FAST) && !(newc & CTL_PAGE) && (set & CTL_FAST) && !quiet)
        printf("Fast page miss only has an effect together with page mode.\n");

    if (newc != oldc) {
        /* Anything that changes how the DRAMs are driven is tried first */
        UBYTE risky = CTL_PAGE | CTL_BURST | CTL_FAST | (ver == REV_G ? CTL_SKIP : 0);
        if (((newc ^ oldc) & CTL_MODES) && (newc & risky) && !force) {
            names(newc & CTL_MODES, buf);
            if (!is_68030()) {
                printf("These settings can only be tried with a 68030:%s\n"
                       "Nothing was changed. FORCE sets them without a test.\n", buf);
                rc = RETURN_WARN;
                goto out;
            }
            res = trial(oldc, newc, &r);
            if (res < 0) {
                printf("Could not try the settings (no motherboard fast RAM, or no chip RAM free).\n"
                       "Nothing was changed. FORCE sets them without a test.\n");
                rc = RETURN_WARN;
                goto out;
            }
            if (res == 0) {
                printf("The fast RAM does not work with:%s\n", buf);
                explain(oldc, &r);
                printf("Nothing was changed.\n");
                rc = RETURN_WARN;
                goto out;
            }
        }
        if (!ctl_write(newc, &got)) {
            printf("RAMSEY did not take $%02lx: the register reads $%02lx\n", (ULONG)newc, (ULONG)got);
            rc = RETURN_ERROR;
            goto out;
        }
    }

    if (arg[A_RESIDENT]) {
        if (!(set | clr)) {
            printf("RESIDENT needs the settings the module is to make, e.g. SKIP.\n");
            rc = RETURN_ERROR;
            goto out;
        }
        if (!write_resident((const char *)arg[A_RESIDENT], (UBYTE)~(clr | set), set)) {
            rc = RETURN_ERROR;
            goto out;
        }
        if (!quiet)
            printf("%s written. LoadModule makes it resident: it then sets these bits\n"
                   "at every reset, until the Amiga is switched off.\n", (char *)arg[A_RESIDENT]);
    }

    if (!quiet)
        show(reg_read(RAMSEY_CONTROL));

out:
    FreeArgs(rda);
    return rc;
}
