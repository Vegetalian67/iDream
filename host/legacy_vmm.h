#ifndef HENGEVM_LEGACY_VMM_H
#define HENGEVM_LEGACY_VMM_H

#include <stddef.h>
#include <stdint.h>

#include "cpu.h"

struct HvMachine;

/* Account compatibility (from Vegetalian67/Henge's merge/fusion-2026-12, itself from
   liukaixiang817/Henge's codex/icloud-macos15-26-27): the guest's own answer to XNU's `vmm-present`
   sysctl is changed for the processes that talk to Apple's account, activation and cloud services,
   and left alone for everything else. The handler is found by its complete instruction shape and
   the "vmm-present" key string that shape resolves to, and the caller by its process name. A
   kernel is hooked only when its exact Darwin version string matches one the identity scheme was
   validated on (host/legacy_vmm.c), and the measured proc command_t offset of that kernel is used;
   any other kernel keeps the truthful answer. The same opt-in also supplies the final device tree's
   board serial and model ("Macmini8,1") at kernel entry, before userspace reads it. Nothing on disk,
   in the kernel's files, in SIP, in the boot policy or in any Apple private flag changes. */

/* The proc command_t offset measured on the kernels in the field (0x5cc on macOS 15 and 26, 0x5bc on
   27.2). A live machine uses the offset of the verified kernel from legacy_vmm.c; this constant is
   for callers that have no kernel identity, such as the tests. */
#define HV_LEGACY_PROC_COMM 0x5ccu
/* How much of the process the scan reads before it gives up on finding the name fields. */
#define HV_LEGACY_PROC_SCAN 0x1000u

/* 1 if the 26 instructions at code are the verified vmm-present sysctl handler (legacy_vmm_policy.c). */
int hv_legacy_vmm_match(const uint8_t *code, size_t size);
/* The process name at off, "command" and full name agreeing. Only the measured layouts
   (0x5cc, 0x5bc) are accepted. */
int hv_legacy_vmm_process_name_at(const uint8_t *proc, size_t size, size_t off, char name[33]);
/* The name if that process is one the policy routes, and the list's own spelling of it. */
int hv_legacy_vmm_process_at(const uint8_t *proc, size_t size, size_t comm, const char **name);
int hv_legacy_vmm_process(const uint8_t *proc, size_t size, const char **name);
/* The command_t offset in this process, found from its own name fields, or 0 if no name the policy
   routes is in it. The offset is a property of the kernel, so a machine keeps the first one found. */
size_t hv_legacy_vmm_find_offset(const uint8_t *proc, size_t size);

/* The translator calls this at the one instruction the handler's guarded sysctl takes answers from.
   Returns 1 (and publishes the site and the kernel's measured proc offset) only for a handler whose
   exact instruction shape, vmm-present key and exact Darwin version string all match the table in
   legacy_vmm.c. 0 leaves the instruction alone. */
int hv_legacy_vmm_match_at(HvCpu *cpu, uint64_t pc);
/* Installs the hook on a machine, before its CPUs start. A valid mlb also arms the early-kernel
   device-tree pass (model Macmini8,1, MLB). */
void hv_legacy_vmm_configure(struct HvMachine *machine, const char *mlb);

#endif
