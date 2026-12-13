/*-------------------------------------------------------------------------
 *
 * rjs_detour.c
 *	  Runtime interception of clauselist_selectivity_ext().
 *
 * PostgreSQL has no hook for estimating a list of clauses, and the
 * environment this prototype is made for runs vendor binaries that cannot be
 * rebuilt.  So the entry of clauselist_selectivity_ext() is patched in
 * memory to jump to our function, and the instructions the jump overwrites
 * are moved to a trampoline from which the original code can still be run.
 *
 * Why _ext and not clauselist_selectivity(): the latter is a two-instruction
 * wrapper, and in LTO builds every caller calls _ext directly.
 *
 * Why not a function of the same name in this library: calls inside the
 * postgres executable are bound when it is linked, as direct relative calls.
 * They never go through the PLT, so the dynamic linker cannot redirect them.
 *
 * How:
 *	1. Decode whole instructions from the entry until at least
 *	   RJS_JMP_SIZE bytes are covered.  Only a few instruction forms that
 *	   appear in function prologues are understood; anything else, a
 *	   RIP-relative operand or a branch makes us give up.  Those
 *	   instructions can be executed at another address unchanged.
 *	2. Copy them to an executable trampoline page, followed by an absolute
 *	   jump back to the first instruction not copied.
 *	3. Overwrite the entry with an absolute jump to the detour, padded with
 *	   NOPs up to the end of the last stolen instruction.
 *
 * It is safe to patch while a frame of the target is on the stack (which
 * is the case if the library is loaded lazily during planning): no return
 * address can point into the prologue, because the prologue calls nothing.
 * Backends are single-threaded, so nobody executes the bytes while they
 * change.
 *
 * x86-64 Linux only.  This is a prototype for test systems.
 *
 * Never put a breakpoint or a uprobe (gdb, perf probe, bpftrace) on
 * clauselist_selectivity_ext() once it is patched.  The jump reads its target
 * address as data from the patched bytes: an int3 written into them sends it
 * to a garbage address, and a uprobe single-steps the original first
 * instruction and then runs into the middle of our jump.  Every backend
 * crashes or corrupts memory.  Probe rjs_clauselist_detour() instead.
 *
 * Copyright (c) 2026, Andrei Lepikhov
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "optimizer/optimizer.h"

#include "rjs_detour.h"

#if defined(__x86_64__) && defined(__linux__)
#define RJS_DETOUR_SUPPORTED 1
#include <dlfcn.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#endif

rjs_clauselist_fn rjs_clauselist_original = NULL;

#ifdef RJS_DETOUR_SUPPORTED

/* jmp *0(%rip); .quad target */
#define RJS_JMP_SIZE	14

/* Never steal more than this */
#define RJS_MAX_STOLEN	32

/*
 * Length of the ModRM part of an instruction (ModRM byte, optional SIB
 * byte, displacement), or -1 for a RIP-relative operand.
 */
static int
rjs_modrm_length(const uint8 *p)
{
	uint8		modrm = p[0];
	int			mod = modrm >> 6;
	int			rm = modrm & 7;
	int			len = 1;

	if (mod == 3)
		return 1;

	if (rm == 4)
	{
		/* SIB byte; base 101 with mod 00 means disp32 and no base */
		uint8		sib = p[1];

		len++;
		if (mod == 0 && (sib & 7) == 5)
			len += 4;
	}
	else if (mod == 0 && rm == 5)
		return -1;				/* RIP-relative: would move with the copy */

	if (mod == 1)
		len += 1;
	else if (mod == 2)
		len += 4;

	return len;
}

/*
 * Length of the instruction at 'p', or -1 if it is not one of the forms we
 * know to be position-independent.
 */
static int
rjs_insn_length(const uint8 *p)
{
	const uint8 *start = p;
	bool		rexw = false;
	uint8		op;
	int			m;

	/* endbr64 */
	if (p[0] == 0xf3 && p[1] == 0x0f && p[2] == 0x1e && p[3] == 0xfa)
		return 4;

	/* fs:/gs: segment override (stack protector canary) */
	while (*p == 0x64 || *p == 0x65)
		p++;

	/* REX */
	if ((*p & 0xf0) == 0x40)
	{
		rexw = (*p & 0x08) != 0;
		p++;
	}

	op = *p++;

	/* push/pop register */
	if (op >= 0x50 && op <= 0x5f)
		return p - start;

	/* nop */
	if (op == 0x90)
		return p - start;

	/* mov register, immediate */
	if (op >= 0xb8 && op <= 0xbf)
		return (p - start) + (rexw ? 8 : 4);

	switch (op)
	{
			/* add, or, and, sub, xor, cmp, test, mov, lea: r/m, reg */
		case 0x01:
		case 0x03:
		case 0x09:
		case 0x0b:
		case 0x21:
		case 0x23:
		case 0x29:
		case 0x2b:
		case 0x31:
		case 0x33:
		case 0x39:
		case 0x3b:
		case 0x63:				/* movsxd */
		case 0x85:
		case 0x89:
		case 0x8b:
		case 0x8d:
			m = rjs_modrm_length(p);
			return m < 0 ? -1 : (p - start) + m;

			/* group 1 with imm8 */
		case 0x83:
			m = rjs_modrm_length(p);
			return m < 0 ? -1 : (p - start) + m + 1;

			/* group 1 with imm32 */
		case 0x81:
			m = rjs_modrm_length(p);
			return m < 0 ? -1 : (p - start) + m + 4;

			/*
			 * mov r/m, imm8/imm32: only with ModRM.reg = 0.  Other values
			 * encode XABORT/XBEGIN, and XBEGIN is a relative branch.
			 */
		case 0xc6:
		case 0xc7:
			if (((p[0] >> 3) & 7) != 0)
				return -1;
			m = rjs_modrm_length(p);
			return m < 0 ? -1 : (p - start) + m + (op == 0xc6 ? 1 : 4);

		case 0x0f:
			op = *p++;
			switch (op)
			{
					/* multi-byte nop, movups/movaps loads and stores, movzx/movsx */
				case 0xb6:
				case 0xb7:
				case 0xbe:
				case 0xbf:
				case 0x1f:
				case 0x10:
				case 0x11:
				case 0x28:
				case 0x29:
					m = rjs_modrm_length(p);
					return m < 0 ? -1 : (p - start) + m;
			}
			return -1;
	}

	return -1;
}

/* Write "jmp *0(%rip); .quad dest" at 'at' */
static void
rjs_write_jmp(uint8 *at, const void *dest)
{
	at[0] = 0xff;
	at[1] = 0x25;
	at[2] = at[3] = at[4] = at[5] = 0;
	memcpy(at + 6, &dest, sizeof(dest));
}

static bool
rjs_set_protection(void *addr, size_t len, int prot)
{
	long		pagesize = sysconf(_SC_PAGESIZE);
	uintptr_t	start = (uintptr_t) addr & ~((uintptr_t) pagesize - 1);
	uintptr_t	end = ((uintptr_t) addr + len + pagesize - 1) &
		~((uintptr_t) pagesize - 1);

	return mprotect((void *) start, end - start, prot) == 0;
}

bool
rjs_detour_install(rjs_clauselist_fn detour, const char **reason)
{
	uint8	   *target;
	uint8	   *tramp;
	uint8		patch[RJS_MAX_STOLEN];
	long		pagesize = sysconf(_SC_PAGESIZE);
	int			nstolen = 0;

	/* Already done here, or inherited from the postmaster */
	if (rjs_clauselist_original != NULL)
		return true;

	target = (uint8 *) dlsym(RTLD_DEFAULT, "clauselist_selectivity_ext");
	if (target == NULL)
		target = (uint8 *) &clauselist_selectivity_ext;

	/*
	 * Somebody else has already patched it (another detour, or a breakpoint
	 * or uprobe: int3): we will not stack on that.
	 */
	if ((target[0] == 0xff && target[1] == 0x25) || target[0] == 0xe9 ||
		target[0] == 0xcc)
	{
		*reason = "the function is already redirected by another module";
		return false;
	}

	while (nstolen < RJS_JMP_SIZE)
	{
		int			len = rjs_insn_length(target + nstolen);

		if (len <= 0 || nstolen + len > RJS_MAX_STOLEN)
		{
			*reason = "unrecognized instructions at the function entry";
			return false;
		}
		nstolen += len;
	}

	/* Trampoline: the stolen instructions, then back to the rest */
	tramp = mmap(NULL, pagesize, PROT_READ | PROT_WRITE,
				 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (tramp == MAP_FAILED)
	{
		*reason = "cannot allocate the trampoline";
		return false;
	}
	memcpy(tramp, target, nstolen);
	rjs_write_jmp(tramp + nstolen, target + nstolen);
	if (mprotect(tramp, pagesize, PROT_READ | PROT_EXEC) != 0)
	{
		munmap(tramp, pagesize);
		*reason = "cannot make the trampoline executable";
		return false;
	}

	/* The patch: a jump to the detour, NOPs up to the next instruction */
	rjs_write_jmp(patch, (const void *) detour);
	memset(patch + RJS_JMP_SIZE, 0x90, nstolen - RJS_JMP_SIZE);

	if (!rjs_set_protection(target, nstolen,
							PROT_READ | PROT_WRITE | PROT_EXEC))
	{
		munmap(tramp, pagesize);
		*reason = "cannot make the code writable (W^X policy?)";
		return false;
	}
	/* The original must be reachable before anything can jump to the detour */
	rjs_clauselist_original = (rjs_clauselist_fn) tramp;
	memcpy(target, patch, nstolen);
	(void) rjs_set_protection(target, nstolen, PROT_READ | PROT_EXEC);
	__builtin___clear_cache((char *) target, (char *) target + nstolen);

	return true;
}

#else							/* !RJS_DETOUR_SUPPORTED */

bool
rjs_detour_install(rjs_clauselist_fn detour, const char **reason)
{
	*reason = "not supported on this platform";
	return false;
}

#endif							/* RJS_DETOUR_SUPPORTED */
