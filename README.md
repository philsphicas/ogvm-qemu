# ogvm-qemu

ogvm's QEMU: upstream QEMU 10.0.16 plus ninety-four patches, built
reproducibly as a portable Linux x86_64 binary archive. ogvm's container image
holds the build that ogvm pins, and ogvm checks it against the pinned SHA256
sums before each run. It runs every VM and every disk image operation with this
build, so hosts need no QEMU packages and nobody has to build QEMU to use ogvm.
ogvm 0.5.0 uses the build of release `v8` for both the CM8148 and the OM22xx.

## Guest compatibility

| Appliance | Machine | Execution |
|-----------|---------|-----------|
| CM8148 | `virt-8.2`, `cortex-a15` | ARMv7 system emulation under TCG, with a kernel built for `virt` |
| OM22xx | `pc-q35-8.2` | x86_64 under KVM, which ogvm requires |

The CPU of a CM8148 is a Cortex-A9. It has neither `SDIV` and `UDIV` nor the
fused multiply-add instructions of VFPv4, but a Cortex-A15 has all of them. With
`-cpu cortex-a15,idiv=off,vfpv4=off` they are missing in the VM, too, so a
program that needs them fails there as it does on the device. QEMU only loads
the state of such a VM if both options are the same as when it was saved.

This build **does not provide `armada388`**. Its board model, interrupt
controller, timers, Ethernet and PCIe devices, SPI/TPM transport, SD card
changes and DACR shortcuts (0002-0016) were for the old stock-kernel boot
path. Neither guest above needs them. A CM8100 stock kernel that expects
the Armada hardware will not boot on `virt` just by changing the machine
name. The last build with that board is `9.2.4-4c3e68a5c561`, of release `v3`.

## Patches

[`patches/`](patches) applies to the upstream release in order, with fuzz 0:

| Patch | Change |
|-------|--------|
| 0001 | A model of the Exar XR17V35x PCIe multi-port UARTs (the XR17V8358 16-port cards behind the appliances' RJ45 serial ports). |
| 0017 | Vendor and device ID properties for `pcie-root-port`, so the OM2200 10G ports sit where the stock udev rules expect them. |
| 0018 | A guarded jump-cache lookup in `helper_lookup_tb_ptr` for AArch32 with 4 KiB pages. |
| 0019 | A per-vCPU hint for finding a translation block (TB) by physical address after a jump-cache miss. |
| 0027 | Specialize ordinary ARM branch dispatch and I/O bookkeeping on x86_64, enlarge the ARM user-access TLB and narrow unnecessary large-page flushes. |
| 0028 | Invalidate cached code across a large mapping when a page or range flush drops the whole MMU index. |
| 0029 | Backport QEMU's AArch32 `pointer_wrap` behavior for accesses spanning two pages. Only virtual addresses use the guest width; page-table walks can still use wider physical addresses. |
| 0030 | Compute the cached CPU state flags (`hflags`) in one step for an ARMv7-A CPU without EL2 or EL3. Everything else uses QEMU's original code. |
| 0031 | Fix an upstream bug: a vCPU that was still running discarded translated code could continue into more of it, instead of the code that the guest had written in its place. |
| 0032 | Fix an upstream bug: in a Thumb IT block, an instruction such as a system register read could leave its IT state behind. An instruction after the IT block, which should always run, could then be skipped. |
| 0033 | Fix an upstream bug: a branch to a misaligned ARM address could report the address of another mapping of the same page. |
| 0034 | Add records, for each vCPU, of which physical page it fetches each virtual page of code from. The next two patches fill and use them. |
| 0035 | Find the targets of computed branches, such as returns, in a table for each vCPU that is indexed by physical address. |
| 0036 | Link direct jumps to other pages, behind a check that the page is still mapped to the same memory. |
| 0037 | Fix an upstream bug: while QEMU was discarding a block, another vCPU could link one of the jumps that led there to a different block. QEMU could then miss the remaining jumps, which still led to the discarded block. |
| 0038 | Fix an upstream bug: a page with translated code could lose its write protection. The guest could then overwrite the code without QEMU noticing, and the old code kept running. |
| 0039 | Skip the hooks for a change of the exception level, and the big QEMU lock (BQL) that they need, when an ARM exception return has nothing to do for them. |
| 0040 | Read the ARM timer counters `CNTPCT` and `CNTVCT` without the BQL. |
| 0041 | Do not send the main loop back to the BQL after each ARM exception. It already makes sure that no jump is linked across the exception. |
| 0042 | Leave interrupts that the vCPU masks pending without taking the BQL each time the main loop runs. |
| 0043 | Remember when no enabled shared interrupt is pending for a CPU in a GICv2, so that only its 32 private ones have to be scanned. |
| 0044 | Change the ARM interrupt mask in generated code, so that the vCPU can go on without the main loop if nothing is pending. |
| 0045 | Go on in the translated block after `MSR SPSR`. |
| 0046 | Take most ARM exceptions, such as system calls and page faults, without the BQL. |
| 0047 | Check the dirty bits of a page in one RCU section when the TLB is filled. |
| 0048 | Skip empty MMU indexes when a page is flushed. |
| 0049 | Keep the TLB entries for the kernel's global mappings when an ARM guest changes its ASID, as Linux does when it switches to the address space of another process. |
| 0050 | Put each vCPU's TLB table for user accesses at a fixed distance from its CPU state, so that the check of such an access can do without two loads. |
| 0051 | Check the TLB once for an ARM `LDM` or `STM`, and read integer literals on the page of the code straight from memory. |
| 0052 | Reach the ARM flags and the TLB tables with shorter host instructions, and add a constant to the PC with a single one. |
| 0053 | Take the carry and the overflow of ARM additions and subtractions from the host's flags, and test most conditions after a `CMP` or `SUBS` directly on its two operands. |
| 0054 | Keep the headers, slow paths and other seldom used parts of translated blocks in a memory area of their own. |
| 0055 | Give the table of 0035 4,096 sets instead of 1,024, selected by the physical address. |
| 0056 | Remember the last targets of computed branches in a small table in front of that of 0035. One load and one comparison find most of them. |
| 0057 | Let a direct jump skip the next block's check for interrupts if it goes forward within the same aligned 1 KiB of code. |
| 0058 | Move the I/O bookkeeping of 0027 to the slow memory paths also in ARM blocks that contain conditional instructions. |
| 0059 | Leave out the last store of this bookkeeping as well, also in blocks with a single instruction. |
| 0060 | Let a translated block have up to six direct jumps instead of two. The next patch uses them. |
| 0061 | Let ARM blocks continue past forward conditional branches, which are usually not taken. |
| 0062 | Compute each product of a 32-bit `VMULL`, `VMLAL` or `VMLSL` with one 64-bit multiplication. |
| 0063 | Compute two of these products at once on hosts with AVX. |
| 0064 | Check the TLB once when `VLD1`, `VST1`, `VLDM`, `VSTM`, `VPUSH` or `VPOP` transfers several D registers. |
| 0065 | Interleave the 16-bit elements of two D registers (`VZIP.16`) without calling a helper. |
| 0066 | Leave the HT bit out of the processor ID in the SMBIOS tables of x86 machines, as QEMU 9.2 did by default. Firmware that measures these tables into a TPM then gets the same processor ID as before. |
| 0067 | Fix an upstream bug: if a page fault interrupted an ARM `LDM` that loads the registers of user mode, and its own base register with them, the instruction could start again with a wrong address. |
| 0068 | Go on in the translated block after a write of an ARM thread pointer. Since version 5.16, Linux can keep its current task in one, and then writes it each time it enters the kernel from user mode and each time it returns. |
| 0069 | Access the ARM registers for the MMU without a check for traps to EL2 if the CPU has no EL2. |
| 0070 | Take the exception of an ARM system call (`SVC`) without returning to the main loop. |
| 0071 | Go straight on to the next block after an ARM exception return if nothing is pending. |
| 0072 | Access the registers of user mode in an ARM `LDM` or `STM` without calling a helper for each of them. |
| 0073 | Transfer the words of an `LDRD` or `STRD` one by one in translated code if they are not at a multiple of 8. |
| 0074 | Fix an upstream bug: when a guest instruction had to run alone, another thread could free the memory map that the vCPU was using. |
| 0075 | Walk the page tables of an ARMv7 CPU without EL2 and EL3 directly for small pages and sections. QEMU's original walker does the rest and reports all faults. |
| 0076 | Find the block that some translated code belongs to through an array, instead of a tree. |
| 0077 | Let the host register for the CPU state hold an address that is a few bytes off, so that the next patches can also use it to get the number of a page. |
| 0078 | Give each vCPU of an ARM guest a TLB with an entry for every page of the 32-bit address space, for accesses to RAM. |
| 0079 | Use it for the loads and stores in translated code. The check of an address then usually takes four or five host instructions instead of eight or nine. |
| 0080 | Fill it straight from the guest's page tables in most of the cases of 0075, without an entry in the ordinary TLB. |
| 0081 | Remove the user TLB of 0027 and 0050, which it replaces. |
| 0082 | Look for the target of most computed branches in the translated block itself. Shared code is only needed if it is not found there. |
| 0083 | Let the thread of a halted vCPU look for work for up to 200 microseconds before it sleeps. |
| 0084 | Store changed ARM registers and flags in the CPU state on the slow path of most accesses and when a branch leaves the block, instead of before every access. |
| 0085 | Fix an upstream bug: if a Cortex-M CPU trapped a division by zero, the exception could save an older value of a register. |
| 0086 | Prepare the code generator for ARM registers that stay in registers of the host as long as translated code runs. |
| 0087 | Prepare QEMU's register allocator for them. |
| 0088 | Keep `r0`, `r2`, `r3` and the PC in registers of the host. |
| 0089 | Let a block test whether VFP is switched on before it uses it, instead of translating code separately for both cases. |
| 0090 | Avoid the return to the main loop after a write to the ARM FPSCR. |
| 0091 | Store a word with the ARM `STREX` in the block itself if the TLB of 0078 allows it, instead of calling a C function. |
| 0092 | Run the ARM instructions `UADD8` and `SEL`, which string functions use, without calling a C function. |
| 0093 | Test with one host instruction less whether the vCPU has to leave translated code, at the start of an ARM block. |
| 0094 | Go on with an ARM block at the target of an unconditional branch that leads ahead on the same page. |
| 0095 | Let ARM calls note where they return to, so that returns usually find their translated block without a lookup. |
| 0096 | Let an ARM vCPU that waits for another one in a loop with `WFE` or `YIELD` sleep in short steps, once that has taken 100 microseconds. |
| 0097 | Fix an upstream bug: a write to code could go unnoticed if another vCPU was just translating it, and the old code kept running. |
| 0098 | Fix two upstream bugs: an `LDRD` that loads the PC and has the PC as its offset, and an `MRRC` that loads the PC from the counter of a timer, ended QEMU. Any program in the guest could end the VM that way, also without privileges. |
| 0099 | Keep the jump caches of all vCPUs when a block is discarded. A lookup recognizes a discarded block anyway. |
| 0100 | Leave a discarded block in the lists of the blocks that it jumped to, instead of searching for it there. The longer a guest had been running, the longer these searches took. |
| 0101 | Remember which words of a page were translated, so that a store next to them needs neither a lock nor a search. |
| 0102 | Interpret new ARM code of User mode on pages that the guest may both write and execute, and translate it only when it has run 100 times. |
| 0103 | Fix an upstream bug: the Neon instructions `VFMA` and `VFMS` also worked on CPUs without VFPv4, for example on a Cortex-A9. |
| 0104 | Add the options `idiv` and `vfpv4` to the Cortex-A7 and the Cortex-A15, so that both extensions can be turned off. |
| 0105 | After a write to a disk failed and stopped the VM, for example because the host's disk was full, let `cont` finish the repeated requests before the vCPUs run again. A guest under KVM could otherwise give up on them, and lose data. |
| 0106 | Let the interpreter of 0102 go on after a branch if it has run the code there before, instead of returning to the main loop. |
| 0107 | Interpret new code also after a `fork()`, when neither process may write to its page for a while. |
| 0108 | Let the interpreter run the Neon instructions that `qemu-user` generates most often for SSE code. |
| 0109 | Fix an upstream bug, as QEMU 10.1 does: if a vCPU changed a branch while another one was translating it, the guest could run a mix of the old and the new branch. |
| 0110 | Fix an upstream bug: QEMU did not clear the memory of a TPM's Physical Presence Interface (PPI). What was in it by chance could make QEMU clear all of an x86 guest's RAM at its start and at each reset. With 8 GiB, that took about 14 seconds. |
| 0111 | Fix an upstream bug: at the start or a reset, QEMU could give the vCPUs of an x86 guest under KVM different time stamp counters (TSCs) if the host stalled for a second or more just then. The guest's time then jumped back and forth. |
| 0112 | Let the TSC of an x86 guest under KVM stand still while QEMU has stopped the VM, as QEMU's timers do. Otherwise, a guest that tells the time by it sees the whole stop pass at once when it runs again. |
| 0120 | Get huge pages for the RAM of a guest and for translated code even if the host has them turned off. See [Huge pages](#huge-pages). |
| 0121 | Read the C and V flags of an ARM guest as one byte each, which is how the host's CPU stores them. If a block read four, the CPU had to wait for the store. |
| 0122 | Put the code buffer next to QEMU's own code, so that translated code can call C functions directly instead of loading their addresses first. |
| 0123 | If the TLB of 0078 has no entry for an access, load what is needed for that into the host's cache at once, instead of one after the other. |

### ARM translation tradeoffs

- **Branch targets.** For ordinary PC-relative ARM and Thumb branches
  that cannot use the links or the table described under *Jumps between
  pages*, the x86_64 code generator emits a shared jump-cache probe. It
  checks the virtual PC, CPU state and TB flags. A miss can reuse a valid
  instruction translation; the physical hint is not a substitute for
  translating the guest address. Each ARM vCPU holds 4,096 hints (32 KiB
  of pointers). Only matching, valid, single-page blocks qualify. The
  normal lookup handles blocks that straddle pages, and a full TB flush
  clears the hints before code storage is reused.
- **I/O and debugging.** In eligible blocks, TCG moves the `can_do_io`
  updates to slow memory paths so a block that only hits RAM can avoid
  those stores. The branch probe is not used for single stepping,
  breakpoints, execution logging or one-instruction blocks requested with
  `one-insn-per-tb`. Instruction counting also excludes the specialized
  branch and I/O paths. Jumps between pages use QEMU's ordinary lookup in
  the same cases, also when such a setting changes while the VM runs.
- **Guest memory.** On `virt-8.2` with up to eight Cortex-A15 vCPUs, no room
  for more, and up to 2 GiB of RAM, 0078 gives each vCPU tables with an entry
  for every 4 KiB page of the 32-bit address space: one for loads and one for
  stores at each of the two privilege levels. An entry leads from the address
  straight to the guest's RAM, so translated code has no tag to compare. This
  replaces the user TLB of 0027 and 0050. The tables take 16 MiB of host
  memory for each vCPU, all of it from the start, and the lists of used
  entries up to 5 MiB more. While a vCPU runs, the GS base of its thread is
  the address of the guest's RAM. Devices, stores to pages whose writes QEMU
  has to notice, accesses that cross a page, instruction fetches, and loads
  or stores on a page with a watchpoint for them still use the ordinary TLB.
  All vCPUs share the translated code, so this is used for the whole machine
  or not at all. If QEMU cannot allocate the tables or set the GS base when
  it starts, it uses its dynamic TLB, as on every other machine.
- **Registers.** QEMU has the registers of the guest in memory, in the CPU
  state. A block loads those that it needs. Upstream QEMU stores what it has
  changed before every access to guest memory, because that may raise an
  exception. With 0084, `qemu-system-arm` does so on the slow path of an
  access, and when a branch leaves the block. Most block transfers, such as
  `LDM`, still store everything first. With 0086 to 0088, `r0`, `r2`, `r3` and the PC
  stay in registers of the host from one block to the next, which leaves ten
  for everything else. They are stored when a C function needs them, and when
  the vCPU leaves translated code. So the CPU state may be out of date while
  translated code runs. That matters if you look at it with a debugger on the
  host, but not for QEMU's GDB server or a snapshot, which stop the vCPU first.
  A C function that translated code calls has to be declared accordingly: if
  it looks at registers in the CPU state, or can raise an exception, it must
  not have `TCG_CALL_NO_RWG`, and in the second case also not
  `TCG_CALL_NO_SIDE_EFFECTS`. 0085 corrects two that had the first of these.
- **Calls of C functions.** With 0122, the code buffer is directly below QEMU's
  own code. The place of both is still random, but whoever knows where one of
  them is also knows roughly where the other one is. If something else is there,
  or if `tb-size` is more than 1024, the buffer goes to any other place, as
  before. This also applies to x86 guests under TCG.
- **Floating-point unit.** Linux switches VFP off when it switches to another
  thread, and on again when that thread first uses it. Upstream QEMU
  translates a block separately for both states, whether it uses VFP or not.
  With 0089, a block tests the bit in FPEXC when it gets to an instruction
  that needs VFP, unless an earlier test in the block still holds. With
  instruction counting, an instruction with such a test ends its block.
- **Process switches.** With short descriptors, Linux changes the ASID when
  it switches to the address space of another process, and upstream QEMU
  then empties the whole TLB. On a CPU without EL2 and EL3, 0049 keeps the
  global entries of PL1, which include nearly all mappings of the kernel.
  Each vCPU needs 4 KiB for a log of the PL1 entries that are for one ASID
  only. If the log has overflowed by the next change or invalidation of the
  ASID, after 1,024 entries, or if the table should grow, all entries of PL1
  are dropped as before.
- **Watchpoints.** With 0051, integer literals on the page of the code are
  read without the TLB, where watchpoints are found. The first watchpoint for
  reads therefore discards all translated code, and later code reads its
  literals through the TLB.
- **Large pages.** The common soft-MMU code, including x86 TCG, tracks
  the span from the first to the last large page instead of rounding out
  to a power of two. An invalidation inside that span can still flush
  the entire TLB for that MMU index, even in a gap between mappings.
  This also clears the vCPU's virtual jump cache: otherwise code on a
  different 4 KiB subpage can keep executing after the mapping changes.
  Ordinary single-page invalidations outside the span still clear just
  the affected jump-cache rows. These TCG changes do not accelerate KVM.
- **CPU state flags.** QEMU recalculates the flags that decide how
  instructions are translated and run whenever the ARM CPU changes mode,
  and after most system register writes. The original code works out the
  privilege level, security state and hypervisor settings separately for
  floating point, memory and alignment. An ARMv7-A CPU without EL2 or EL3,
  which is how `virt-8.2` presents the Cortex-A15 by default, has only one
  possible answer to most of that, so `qemu-system-arm` fills in all the
  flags in one pass over the live registers. They are still recalculated
  just as often, except that 0039 leaves out repetitions, and that
  `MSR CPSR_c` does not need it where 0044 handles it in generated code.
  Other CPUs, monitor and hyp modes, PAN, a floating-point trap in
  `CPTR_EL3` and a caller whose exception level does not match still use
  the original code. The shortcut repeats upstream's rules for one kind of
  CPU, so compare it with `target/arm/tcg/hflags.c` and
  `target/arm/helper.c` when changing the QEMU version.
- **Jumps between pages.** QEMU links translated blocks directly only
  within a 4 KiB page, because the guest may later map any other page to
  different memory. It looks up every other destination each time. With
  0034 to 0036, `qemu-system-arm` also links direct jumps to other pages,
  and keeps the targets of computed branches in a table by physical
  address. Before it follows either of them, generated code checks which
  physical page the vCPU last fetched the destination from. A TLB flush
  drops these records, but neither the links nor the table. When the guest
  switches to another address space and back, C code renews the record of a
  page when that page is first used again at the same privilege level. The
  links and table entries that lead to it can then be used again, without
  looking up each destination.
- **Recent targets.** With 0056, generated code first looks for the target
  of a computed branch by its virtual address, among up to 4,096 targets for
  each vCPU and privilege level. That needs neither the record of the page
  nor the table of 0035. An entry is removed when the guest invalidates the
  page, and it no longer leads to a block that QEMU has discarded. A new ASID
  clears all entries for user mode. Since 0082, blocks usually do this check
  themselves, and call shared code only if they do not find the target.
- **Returns.** On a CM8148, 44% of the computed branches in programs and 77%
  in the kernel are returns from functions. With 0095, `BL` and `BLX` put the
  return address on a small stack in the CPU state. Once QEMU has linked the
  call to the translated code there, they also note the address of that code,
  and a return that finds its address on top goes straight to it. A return to
  another address looks among the recent targets, now in shared code. Each
  vCPU has eight such stacks of 16 entries, which take 2 KiB. Each one is for
  one combination of flags that code is translated for. Calls under any
  further one are not noted. All translated code of a CM8148 takes about 6%
  more memory, because each call has more to do. A flush of a page removes the
  entries for it from the stacks. A flush of the whole TLB, a new ASID, a reset
  and a breakpoint remove all. When QEMU discards a block that a call has been
  linked to, it also asks all other vCPUs to leave translated code for a moment
  and to forget their calls. When the first of `one-insn-per-tb` and the logs
  `exec`, `cpu` and `nochain` is switched on while the VM runs, or the last of
  them off, QEMU discards all blocks.
- **Cost of jumps between pages.** Each ARM vCPU needs about 260 KiB for the
  table since 0055, 144 KiB for the recent targets since 0082 and 32 KiB to
  list its records. The records themselves need 8 MiB of address space, but
  the host has to provide memory only for the parts that have been written.
  That depends on how widely the guest's code, and the pages that it flushes
  from the TLB one by one, are spread out. All vCPUs share one read-only
  mapping of about 4 MiB without records. A TLB flush also has to clear the
  records in use and the recent targets, and discarded code has to be removed
  from the tables of every vCPU. On these new paths, a jump to a block that
  spans two pages always goes through C code, and so does a linked jump whose
  destination has moved to different memory.
- **Interrupts and exceptions.** Upstream QEMU takes the BQL for every
  exception that an ARM vCPU takes or returns from, for each read of a timer
  counter, and each time the main loop runs while a masked interrupt is
  pending. 0039 to 0042 and 0046 avoid it where the vCPU can safely do
  without it. It is still taken to deliver an interrupt, and for semihosting
  and PSCI calls. CPUs with EL2 or EL3 also take it for exceptions and masked
  interrupts, though not for every exception return. Other cases are
  exceptions with `-d int`, timer reads with instruction counting, and
  exceptions and their returns with a GICv3 or while a PMU counter can count.
  With 0044, a guest that changes only its interrupt mask, with `CPS` or with
  `MSR CPSR_c` from a register, can stay in translated code if nothing is
  pending. With 0071, the same holds for an exception return, and with 0070
  for a system call whose exception does not need the BQL. None of this is
  used with instruction counting, single stepping or `one-insn-per-tb`, nor in
  a page with a breakpoint. 0047 and 0048 are in code that
  `qemu-system-x86_64` shares, so it uses them too, but only under TCG.
- **Page table walks.** With 0075, a TLB miss on an ARMv7 CPU without EL2 and
  EL3 first tries a short way through the guest's page tables. It covers small
  pages and sections with short descriptors in RAM, if they allow the access.
  Everything else goes to QEMU's original walker, which also describes all
  faults. 0080 uses the same way to fill the tables of 0078. The shortcut
  repeats upstream's rules for this case, so compare it
  with `get_phys_addr_v6()` in `target/arm/ptw.c` when changing the QEMU
  version.
- **Code buffer.** 0054 maps a second area for the parts of blocks that
  seldom run. It is as large as the buffer for translated code, rounded up to
  chunks of 4 MiB. The host has to provide memory only for chunks that have
  been used, but discarding all code does not give it back. This also applies
  to `qemu-system-x86_64` under TCG. If the area cannot be mapped close
  enough to the buffer, or is too small, QEMU keeps the parts together as
  before, usually with a warning. A backtrace in a host debugger can end in
  this area.
- **Interrupts in forward jumps.** With 0057, not every block looks for a
  pending interrupt. At most 512 instructions run between two checks. A single
  block can already be that long, so this limit is not new, but a single
  interrupt may be noticed later than before.
- **Longer blocks.** With 0061, an ARM block goes on past up to four forward
  conditional branches, but past none from its 64th instruction on. With 0094,
  it also goes on at the target of up to two unconditional branches that lead
  ahead on the same page, but of none from its 32nd instruction on. If the
  guest overwrites code, QEMU has to discard and translate longer blocks. That
  also happens if the code between such a branch and its target changes, and
  the log of `-d in_asm` shows that code, too.
  `info jit` still counts only the first two jumps of a block. 0060 also
  changes `qemu-system-x86_64`, whose blocks still have at most two.
- **Programs that generate code.** Some programs keep writing code and running
  it, for example `qemu-user`, with which a CM8148 runs x86-64 containers.
  They store next to code that QEMU has translated, and soon overwrite that,
  too. QEMU has to notice each of these stores, and discard what it has
  translated from the old bytes. 0099 to 0101 make this cheaper. 0101 needs
  256 bytes for each page that has ever had translated code. Such a store
  still calls a C function, because translated code does not know which words
  are concerned.
  Most of the generated code runs only a few times, and to translate it takes
  much longer than that. So with 0102, a C function interprets it at first, if
  it runs in User mode, and the guest may both write and execute its page. It
  reads the instructions from memory each time, so it cannot run old code. It
  knows the common ARM instructions, and since 0108 also some that load, store,
  set and combine whole Neon registers. QEMU still translates everything else
  at once, above all Thumb code and VFP. The vCPUs count the runs in a common
  table of 512 KiB. With 0107, QEMU also remembers which pages had such code,
  in up to 2 MiB, because after a `fork()` the guest may not write to them until
  one of the processes does. Breakpoints, watchpoints, single stepping,
  instruction counting, and `one-insn-per-tb` switch the interpreter off, and so
  does logging of the code or of the blocks that run, once it returns to the
  main loop. It does not appear in `info jit`.
- **Halted vCPUs.** A vCPU often waits for just a few microseconds, for
  example for another vCPU, but it takes the host about 100 to wake a thread.
  With 0083, the thread of a halted vCPU looks for work for up to 200
  microseconds before it sleeps. How long depends on how long the last waits
  took, so an idle guest hardly needs any CPU time for it. This applies to
  multi-threaded TCG, also in `qemu-system-x86_64`, but not to KVM. If the VM
  has a CPU quota, it counts against that.
- **Waiting vCPUs.** A CPU that waits for another one often does not halt, but
  looks again and again. Linux does so for a spinlock with `WFE`. Many of its
  other loops that wait for a CPU call `cpu_relax()`, which a patch for ogvm's
  kernel makes a `YIELD`. If each vCPU has a thread of its own, upstream QEMU
  ignores both. So if the host has more to run than CPUs, a vCPU that waits can
  use up the time that the other one needs. With 0096, once a wait has taken
  100 microseconds, the vCPU sleeps for another 100 at each of these
  instructions. It then notices the end of the wait, or an interrupt, about
  that much later than before. Another vCPU that flushes the TLBs of all vCPUs
  may have to wait for the end of such a sleep, too. QEMU takes these
  instructions for one wait if they follow each other, or the last sleep,
  within 2 microseconds and `r0` to `r14` stay the same. So a loop that changes
  one of these registers each time, for example because it counts or reads the
  clock, keeps its host CPU busy, as before.
- **Neon.** 0062 to 0065 are for the code in which the OpenSSL of a CM8148
  spends most of its time when it generates an RSA key. It does that three
  times during the first setup. 0063 needs a host with AVX. Without it, the
  code of 0062 is used. 0064 works under the same conditions as the block
  transfers of 0051 and leaves lists of S registers as they were.
- **Code shared with x86.** `qemu-system-x86_64` also shares parts of 0049
  (the count of used TLB entries), 0051 (the flush for a watchpoint),
  0052 (the order of the TLB descriptors, and additions to a value in the
  CPU state), 0084 (which one of several equal values the optimizer takes)
  and 0097 (all but the flat TLB), and all of 0074, 0076, 0077, 0083, 0099 and
  0100. It uses them only under TCG, except for one barrier of 0097: that also
  runs under KVM when a device or a debugger writes to memory whose writes are
  logged.
- **Upstream bugs.** QEMU 10.0.16 has the faults that 0031 to 0033, 0037, 0038,
  0067, 0074, 0085, 0097, 0098, 0103 and 0109 to 0111 fix. The fix in 0037 is
  compiled only into `qemu-system-arm`. `qemu-system-x86_64` still has that
  fault, but only under TCG, not under KVM. It has the fix in 0038 since 0097,
  and the one in 0031 since 0100. 0110 and 0111 matter only for x86 guests,
  0110 also under KVM and 0111 only there: the TPM of `virt-8.2` has no PPI,
  and an ARM CPU no TSC.
- **Time during a stop.** Since 0112, the clocks by which an x86 guest usually
  tells the time stand still while the VM is stopped. Only the real-time clock
  (RTC) goes on. So the guest's time is behind by the length of the stop
  afterwards, until NTP or the like corrects it. For the TSC, that needs Linux
  5.16 or later on the host. On older hosts, it goes on, and the guest sees the
  stop pass at once. So does a guest that waits after an incoming migration, or
  whose snapshot is loaded at the start with `-S -loadvm`, for the time until it
  runs.
- **Writes to code.** With 0097, a write to code can still be missed if
  another vCPU translates that code after the store has looked at the TLB, but
  before it writes. These are only a few host instructions, so that hardly
  happens unless the host stops the thread right there, or the store itself has
  to wait, for example because the host first has to look up its page, or to
  allocate it. x86 guests under TCG have one more case: a few instructions such
  as `FXSAVE`, for which QEMU writes to the memory directly.
- **Code and page tables in one page.** An x86 guest under TCG can hang if it
  has both in the same page. The header of 0097 describes when. Upstream QEMU
  has this fault, too, but only if the page already has another block. Since
  0097, the first one is enough.

## Huge pages

QEMU wants to have the RAM of a guest, and the code that it has translated, in
pages of 2 MiB instead of 4 KiB. Then the host's CPU has to look up far less
often where a page is. That matters most if the host is a VM itself, because
each lookup takes longer there.

Linux gives huge pages to a program that asks for them, unless they are turned
off. Any privileged program can do that for the whole host, and **containers
with Arista cEOS do it whenever they start**: they write `never` to
`/sys/kernel/mm/transparent_hugepage/enabled`. In a lab with cEOS, this makes
all other VMs slower.

**So this build gets huge pages even where they are turned off.** While the
setting is `never`, a thread of QEMU moves memory that is in use into huge
pages (0120). It uses `MADV_COLLAPSE`, which Linux has since 6.1 and which does
not depend on the setting. With `madvise` or `always`, QEMU only asks for huge
pages, as before.

This is how long ogvm's VMs took, in seconds, on a PC that has huge pages turned
off (`never`): first with the build of `v8`, then with this one. On the busy PC,
it was an earlier state of the patches.

| | Busy PC | Quiet PC |
|---|---:|---:|
| OM2248-10G, first setup | 640 → 404 | 445 → 264 |
| OM2248-10G, start after that | 132 → 94 | 72 → 68 |
| OM2248-10G, eight everyday commands | 30 → 18 | 10.0 → 5.0 |
| CM8148-10G, first setup | 305 → 303 | 242 → 231 |
| CM8148-10G, start after that | 62 → 58 | 56 → 52 |
| CM8148-10G, eight everyday commands | 5.1 → 4.5 | 4.8 → 4.1 |

These are means of two to eight pairs of VMs with firmware 26.11.1. On the busy
PC, other VMs and builds ran at the same time. On the quiet PC, the starts and
the CM8148-10G's first setups are too close together to be sure of a difference.
There, about 48 s of the gain in the OM2248-10G's first setup come from ogvm's
new settings for its clock. For the CM8148-10G, 0121 to 0123 count as well: with
0120 alone, its commands took 4.7 s on the busy PC.

**With `madvise`, the gain is small,** because the memory is in huge pages anyway.
In single runs on the quiet PC, an OM2248-10G started in 49 s with the build of
`v8` and in 50 s with this one, and the commands took 5.3 and 4.7 s.

All of this was on WSL 2, where KVM itself runs in a VM. An OM22xx probably gains
less where it does not.

This is what it costs:

- **Memory.** Linux makes a huge page even if not all of its 2 MiB are in use. In
  these VMs, that took 2 to 4% more than without huge pages. After an hour of
  idling, a CM8148-10G used 2,459 MB and an OM2248-10G 1,878 MB. With
  `madvise`, it would have been about the same.
- **Other VMs.** Linux may move memory to make huge pages. On WSL 2, this
  temporarily slowed other KVM guests that have no huge pages, for example those
  of an older ogvm.
- **CPU time.** The thread needed 5 to 10 seconds for each start. It has a lower
  priority than the rest of QEMU, and rests three times as long as it works. In a
  VM that is idle, it looks for new memory every 32 seconds.

**With fragmented memory, there is no gain:** if the host has no free huge
pages, a VM is as slow as without this. That can last for minutes, above all if
most of the memory holds cached files. The thread keeps trying, at least every
32 seconds, and goes on as soon as the kernel has free huge pages again.

The thread does nothing if the host merges equal pages of its VMs (KSM), because
huge pages would undo that. It also leaves memory alone that is shared or comes
from a file.

**To prevent it for a VM**, set `QEMU_HUGE_PAGES=host` in the environment of
QEMU. Then only the setting of the host counts. ogvm passes its environment on,
so for a VM in a container, add `-e QEMU_HUGE_PAGES=host` to `docker run`.

## Build id

A build id is `<QEMU version>-<12 hex digits>`. These inputs give
`10.0.16-71b08ea5a7a0`. The archive's full SHA256 is in
[`expected.sha256`](expected.sha256), not in the build id.
The digits are the start of a SHA256 over everything that determines the
binaries (`scripts/build-id.sh`):

- `qemu.meta`, the upstream version and tarball SHA256;
- the patches;
- `scripts/build.sh`;
- `toolchain/Dockerfile`.

ogvm pins a build id and runs each VM on that build, whatever it used before. A
published archive is a function of the id's inputs only (see
[Reproducible builds](#reproducible-builds)), so an id names exactly one set of
binaries. Changing any input gives a new id. Builds installed under an id are
never replaced.

## Portability

The archive runs on x86_64 Linux with glibc 2.34 or later, with no packages to
install. It is tested on Ubuntu 22.04 and 24.04, Debian 12 and 13 and Azure
Linux 3; other distributions with glibc 2.34 or later, such as RHEL 9, should
work but are not tested.

- **glibc stays dynamic** (`libc.so.6`, `libm.so.6`). A fully static glibc
  binary still loads the host's NSS modules for `getaddrinfo` (QEMU resolves
  host names for TCP character devices, which ogvm uses for serial cabling).
  Those modules must come from the same glibc version, so a static glibc
  binary breaks on other distributions.
- **Every other library is linked statically**: glib, pcre, pixman, libslirp,
  libfdt and zlib. The toolchain image keeps only their static archives.
  There are no bundled shared libraries and no rpath.
- **The toolchain is Ubuntu 22.04** with glibc 2.35. The newest symbol
  version the binaries need is `GLIBC_2.34`, as recorded in `build-manifest.txt`.
- **Link-time optimization is enabled**, but the build does not use
  `-march=native`. `--enable-avx2` and `--enable-avx512bw` compile
  runtime-selected helpers, not a requirement for those instructions
  throughout the binaries. LTO costs build time and peak linker memory.
- **A static musl build was not chosen.** It would avoid the NSS problem too,
  but it moves QEMU off glibc, its primary tested platform, and swaps in
  musl's simpler allocator under allocation-heavy TCG, which runs the CM8148
  (ARM) VMs. The glibc build already meets the portability goal.

`scripts/check-portable.sh` checks every build in fresh `ubuntu:22.04`,
`ubuntu:24.04`, `debian:12`, `debian:13` and Azure Linux 3
(`mcr.microsoft.com/azurelinux/base/core:3.0`) containers. Each runs the
extracted archive as an unprivileged user with no network and no extra
packages:

- it checks the machine versions, Cortex-A15, `xr17v8358`, the root-port
  ID properties, `igb` and `xio3130-downstream`;
- it runs `qemu-img` and `qemu-io` as ogvm does: it converts a raw image to
  qcow2, checks it, reads its info, writes to it and copies it back out with
  `qemu-img dd`;
- it boots SeaBIOS on `pc-q35-8.2` with a virtio NIC on user networking
  and a TCP character device that resolves `localhost`, under TCG and
  also under KVM where `/dev/kvm` is writable;
- it boots the [two-vCPU ARM regression guest](tests/arm-tcg.s) on
  `virt-8.2` under multi-threaded TCG, then with `one-insn-per-tb`, then
  with single-threaded `icount`. Each run must shut down within 20 seconds
  and write exactly `PASS` to the PL011 UART. The four bytes mark split
  loads and stores, remapped data and code, self-modifying code, and a
  last stage with several special cases. The first stage uses 65,536 pages at
  each privilege level, as many as QEMU notes, and checks a split load after
  that and a split store after remapping.
  A load and a store also wrap around from the last address to 0.
  The remap stage covers 4 KiB aliases and executable 1 MiB sections
  on both CPUs, including invalidation two pages away from cached code
  and an intervening eviction of another section. It also remaps the
  destination of a direct jump between pages. The self-modifying stage
  includes a block that overwrites itself and then the code after it. The
  last stage checks a Thumb instruction spanning two pages, the state that
  conditional system register accesses leave behind, and a misaligned ARM
  address in two mappings of the same page. It also checks that a pending
  interrupt is taken as soon as the guest unmasks it, that the GIC does not
  miss one from the UART, and that `MSR CPSR_c` changes the mode. Other
  cases cover pages that are mapped for one ASID, block transfers across two
  pages and with a fault halfway, literals that change, and the flags of
  additions and subtractions. Code in user mode runs under two ASIDs, and a
  loop with a forward jump waits for an interrupt from the other CPU. While a
  function runs, the page that it returns to is remapped, the code there
  changes, and so do the byte order and, in user mode, the address space.
  Functions call each other 40 deep, and from the end of a page. CPU 1 returns
  to address 0 right after its reset. Several conditional branches
  in a row are taken in turn, also after the code that they lead to has
  changed, another one leads to a page that is remapped, and a fault follows a
  branch that is not taken. Neon code multiplies and interleaves, and it moves
  several registers at once, also across two pages and up to a page that is
  not mapped. An `LDRD` and an `MRRC` that would load the PC have to be
  undefined. The last instruction of a block changes, and so does the half of
  a Thumb instruction that is on the next page. A page is mapped with every
  combination of its access permissions, and with other attributes, and each
  time read, written and executed from both privilege levels. The guest also
  accesses the registers of user mode from FIQ and supervisor mode, makes a
  system call in an IT block, and moves pairs of words that are not at a
  multiple of 8. A load faults far into a long block. `ADCS` and `SBCS` set the
  flags in blocks that need more registers than the host has. The guest also
  stores words at any address around the end of a page, writes to a page with
  code through three addresses, also with `STREX`, and lets the two CPUs wait for
  an interrupt from each other 200 times. After that, both add to the same number
  at the same time. CPU 0 overwrites an instruction 1,152 times while CPU 1
  runs it. Each time, once the cache maintenance is complete, CPU 1 has to run
  the new one. At first, a function returns to this instruction. Later, its
  page has no other code but the return after it, and every other write takes
  two stores. CPU 0 also changes the second half of a Thumb branch 500,000
  times while CPU 1 calls it. That half is on the next page. CPU 1 has to reach
  the old and the new target, but no other. Then CPU 0 waits for CPU 1 with all
  forms of `WFE` and `YIELD`. Long waits must not keep the host CPU busy, and
  an interrupt has to end them soon. Short waits, and loops that do something
  useful between these instructions, must not become slow. An instruction
  behind a branch ahead changes, and another such branch is at the end of a
  page. The guest runs 2,048 random programs, and each of them again in such a
  way that an instruction only shares a block with up to two branches before
  it. Registers, flags, memory and the fault at the end have to be the same.
  All of this also runs in user mode, where QEMU interprets new code at first.
  There, the guest also goes to Thumb code and back, shifts by the number in a
  register, divides -2,147,483,648 by -1, overwrites a function that QEMU has
  translated, runs from one page into the next, and changes the memory map with
  a store to the flash memory. It goes to the same page again and again, until
  another one is there, or until it may not run code there any more, or only in
  supervisor mode. It loses the right to write to a page whose code it runs,
  runs the same word in ARM and in Thumb state, loads a pair of Neon registers
  whose second half is on a page that is not mapped, and uses Neon while it is
  off or only on for supervisor mode. Finally, it runs the same code with VFP
  switched on and off, in ARM and Thumb state. A fourth run, with
  `virtualization=on`, starts in Hyp mode and has a single stage. It checks
  that overwritten code is noticed there, although the same address leads to
  another page in supervisor mode, and that the write of an MMU register traps
  to Hyp mode if it should;
- it boots [another ARM guest](tests/arm-cpu.s) on a Cortex-A15 with
  `idiv=off` and `vfpv4=off`. `SDIV`, `UDIV` and all fused multiply-add
  instructions have to be undefined in ARM and Thumb state, and their
  neighbors still have to work;
- it boots a [Cortex-M3 guest](tests/arm-m.s) on `mps2-an385`. It traps
  divisions by zero, and checks the registers that the exception saves;
- if the host has huge pages turned off, it checks that both programs get some
  all the same, but none with `QEMU_HUGE_PAGES=host`.

The archive ships what ogvm runs:

- `qemu-system-x86_64` and `qemu-system-arm`, which find their data files
  relative to themselves (`share/qemu`): the x86 and ARM firmware, option
  ROMs and keymaps. Firmware for other architectures is left out.
- `qemu-img` and `qemu-io`, with which ogvm creates, checks and edits the
  instances' qcow2 disks.

`qemu-bridge-helper`, which attaches a VM to a host bridge, is not shipped. ogvm
makes the TAP devices of its VMs itself, so QEMU needs no helper for them.

## Layout

| Path | Contents |
|------|----------|
| `qemu.meta` | Upstream QEMU version and tarball SHA256. |
| `patches/` | The patch series. |
| `toolchain/Dockerfile` | The pinned toolchain: Ubuntu 22.04 by digest, packages from one dated `snapshot.ubuntu.com` snapshot. |
| `scripts/build.sh` | Patches, configures, builds, runs the XR17V35x, `fw_cfg-test`, `ahci-test`, `tpm-tis-test` and ARM `boot-serial-test` qtests and packages the archive, all without network access. |
| `scripts/container-build.sh` | Fetches and verifies the upstream tarball, then runs `build.sh` in the toolchain container. |
| `scripts/build-id.sh` | Prints the build id. |
| `scripts/check-portable.sh` | The clean-distribution check described above. |
| `scripts/check-tsc.sh` | Checks under KVM, with `tests/kvm-tsc.c`, that the vCPUs of an x86 guest have the same TSC after a start or a reset, and that it stands still while the VM is stopped. |
| `scripts/deps-source.sh` | Fetches the exact Ubuntu sources of the statically linked libraries. |
| `expected.sha256` | The archive the current inputs must reproduce. CI fails on any difference. |

## Reproducible builds

The archive is a function of the build id's inputs. These are fixed:

- the source and build paths in the container, with `-ffile-prefix-map`;
- `SOURCE_DATE_EPOCH`, `PYTHONHASHSEED`, `LC_ALL` and `TZ`;
- the archive's member order, owners, modes and times.

Use Docker or Podman on x86_64 Linux. The portability check also needs
Clang with the ARM target and LLD on the build host (`clang` and `lld`
on Ubuntu). It assembles the test guests outside the archive; neither a
guest OS nor appliance firmware is needed.

```bash
scripts/container-build.sh out
(cd out && sha256sum -c ../expected.sha256)
scripts/check-portable.sh out
scripts/check-tsc.sh out
```

The build uses all visible CPUs by default. To limit parallelism and
memory use, set `OGVM_QEMU_CPUSET` to a list of CPUs available to the
container. For a quick check on a single distribution, pass its image
after the output directory, e.g. `scripts/check-portable.sh out debian:12`.

## Releases

CI (`.github/workflows/build.yml`) builds and checks every push. Pushing a
`v*` tag publishes a release, one per published build id, with:

- `ogvm-qemu-<build id>-linux-x86_64.tar.gz`, the binaries and data files;
- `build-manifest.txt`, which records:
  - the build id, the upstream tarball and the patch SHA256s;
  - the configure options;
  - the static libraries' package versions;
  - the shared libraries and glibc floor;
  - the SHA256 of every file in the archive;
- `SHA256SUMS`;
- the complete corresponding source:
  - `qemu-<version>.tar.xz`, upstream QEMU, which includes the sources of the
    shipped firmware (`roms/`);
  - `ogvm-qemu-<tag>-source.tar.gz`, this repository;
  - `ogvm-qemu-<tag>-deps-source.tar`, the Ubuntu source packages of the
    statically linked libraries;
  - `toolchain-packages.txt`, the toolchain's exact package versions.

In its `internal/assets/assets.txt`, ogvm pins the build id, the URL of the
archive, which contains the tag, and the SHA256 sums of the archive and of
`build-manifest.txt`. The archive downloads anonymously from
`https://github.com/philsphicas/ogvm-qemu/releases/download/<tag>/<asset>`.

## Changing QEMU

1. Edit `patches/` (or `qemu.meta`, `scripts/build.sh` or the toolchain).
   `scripts/build-id.sh` then prints a new id.
2. Build twice and check that the archives match: `scripts/container-build.sh
   out/a` and `out/b`.
3. Run `scripts/check-portable.sh out/a` and `scripts/check-tsc.sh out/a`.
4. Record the archive's SHA256 in `expected.sha256` and update the build
   id and compatibility notes above. Publishing a release and changing
   ogvm's pin are separate steps.

To try a build with ogvm before it is released, unpack it into the asset store
that ogvm uses for development:

```bash
id=$(scripts/build-id.sh) store=~/.cache/ogvm/qemu
mkdir -p $store && chmod u+w $store
tar -C $store -xzf out/a/ogvm-qemu-$id-linux-x86_64.tar.gz
mv $store/ogvm-qemu-$id $store/$id && chmod -R a+rX,a-w $store/$id
sha256sum out/a/ogvm-qemu-$id-linux-x86_64.tar.gz out/a/build-manifest.txt
```

Then change `internal/assets/assets.txt` in a clone of ogvm: put the build id
into both `qemu` lines, and the two sums into the one with a URL. The URL can
stay, because ogvm does not download a build that the store already has. In that
clone, `make build assets` builds an ogvm that uses this build, and installs the
other assets. On a host with the tools of ogvm's image, `build/ogvm run DIR`
then runs a VM with it.

## License

The patches, like QEMU, are under the GNU General Public License: the files
they add are GPL-2.0-or-later, as their headers state. Everything else in
this repository is GPL-2.0-only; see [COPYING](COPYING). The archive also
carries:

- QEMU's `COPYING` and `LICENSE`;
- the license of each statically linked library: glib (LGPL-2.1+), pcre
  (BSD), pixman (MIT), libslirp (BSD-3-Clause), libfdt (GPL-2.0+ or
  BSD-2-Clause) and zlib (Zlib);
- `edk2-licenses.txt`.

The corresponding source of each release's binaries, including the
LGPL-licensed glib that is linked statically, is published with the release
itself.
