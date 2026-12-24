#include "textflag.h"

TEXT libc_mach_host_self_trampoline<>(SB),NOSPLIT,$0-0
	JMP	libc_mach_host_self(SB)
GLOBL	·machHostSelfAddress(SB), RODATA, $8
DATA	·machHostSelfAddress(SB)/8, $libc_mach_host_self_trampoline<>(SB)

TEXT libc_host_statistics_trampoline<>(SB),NOSPLIT,$0-0
	JMP	libc_host_statistics(SB)
GLOBL	·hostStatisticsAddress(SB), RODATA, $8
DATA	·hostStatisticsAddress(SB)/8, $libc_host_statistics_trampoline<>(SB)

TEXT libc_host_statistics64_trampoline<>(SB),NOSPLIT,$0-0
	JMP	libc_host_statistics64(SB)
GLOBL	·hostStatistics64Address(SB), RODATA, $8
DATA	·hostStatistics64Address(SB)/8, $libc_host_statistics64_trampoline<>(SB)
