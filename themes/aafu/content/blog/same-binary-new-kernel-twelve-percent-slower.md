---
title: "The OS upgrade that quietly ate 12% of the CPU"
date: 2026-11-04
tags: ["linux", "kernel", "performance", "cpu-idle", "amd-epyc", "scheduler", "numa"]
categories: ["engineering"]
description: "The same binary needed 12% more CPU after an OS upgrade. The new scheduler took the blame and was innocent: since kernel 6.0, idle AMD cores can end up waiting in MWAIT instead of halting. One boot parameter fixes it."
cover: "/images/og/same-binary-new-kernel-twelve-percent-slower.png"
draft: false
---

Two identical servers run the same binary on the same live input. One needs about 12% more CPU to do it. Nothing errors, the output is identical, every dashboard is green. The only difference is the operating system: Ubuntu 20.04 with kernel 5.15 on one, Ubuntu 24.04 with kernel 6.8 on the other.

Twelve percent sounds small until you size a fleet with it: roughly one extra machine in eight, just to stand still. Nobody budgets for an OS upgrade making the same work more expensive.

The short version: it is the kernel, but not the part everyone suspects. The scheduler looked guilty and was innocent. The real cause is what the kernel does when a CPU has *nothing* to do: since kernel 6.0, an idle core on these servers waits for work with the MWAIT instruction instead of halting with HLT, and an idle core that is not truly halted makes the busy cores around it slower. One boot parameter, `idle=halt`, brings it back to baseline.

## The setup

The workload is a demanding multithreaded process doing intensive computation over a continuous data feed. Several independent instances run side by side on each machine, each with 100-150 threads and 6-7 cores of load. It is CPU-bound, memory-heavy, and works on far more data than fits in any CPU cache, so where that data sits in memory matters.

The hardware is a server with two first-generation AMD EPYC processors (Zen 1): 64 cores and 128 hardware threads in total. What matters for this story is how those cores are grouped, because the groups decide how far a core is from the data it needs.

![Two sockets, eight NUMA nodes with their own RAM, sixteen CCXs with their own L3 cache](/images/zen1-topology.png)

Read it from the bottom up:

- A **CCX** (core complex) is a group of 4 cores sharing one L3 cache, the last and largest cache on the chip. Data in it is close and fast. A core in another CCX cannot use it.
- A **NUMA node** is a group of cores with its own memory attached. Its cores reach that memory directly; memory attached to another node is reachable too, but slower. ([More on NUMA here.](/blog/numa-the-performance-bug-that-never-throws/))
- A **socket** is one physical processor. Going from one socket to the other is the longest trip of all.

So this machine has not one big cache but sixteen small ones, and not one pool of memory but eight. As long as a thread stays on the same cores, its data stays close. When the operating system moves the thread to a core in another CCX, it starts with an empty cache. When it moves the thread to another NUMA node, it also leaves its memory behind and reads it from a distance from then on.

## Measuring 12% without fooling yourself

Comparing CPU graphs over a day does not work here, because **the input drives the cost**. Some data is simply more expensive to process, and CPU per process swings by 20-30% from one minute to the next.

So the input has to cancel out. Both machines process the same four feeds at the same time with the same binary, CPU per process is read from `/proc/<pid>/stat` over the same 60-second window on both, and only the **ratio** counts. Absolute numbers drift; the ratio was stable to within a few points from one window to the next, so a gap of a few points means nothing. The gaps in the tables below are 8-14 points.

```bash
# CPU cores used by each worker process over 60 s (utime + stime)
for p in $(pgrep -f worker); do echo "$p $(awk '{print $14+$15}' /proc/$p/stat)"; done > /tmp/a
sleep 60
for p in $(pgrep -f worker); do echo "$p $(awk '{print $14+$15}' /proc/$p/stat)"; done > /tmp/b
join /tmp/a /tmp/b | awk '{printf "%s %.2f cores\n", $1, ($3-$2)/100/60}'
```

Baseline: **+11.8%** on the newer OS, with every instance showing about the same gap.

### Same work, done slower

CPU time says *that* something is slower, not *why*. The CPU's hardware counters can answer that, and `perf stat` reads them from a running process without touching it. Four of them matter:

- **instructions** - how much work the program did
- **cycles** - how many clock ticks that work took
- **IPC** (instructions per cycle) - how efficiently the CPU got through the work; it drops when the CPU sits waiting, mostly for data from memory
- **cache misses** - how often data was not in a fast on-chip cache (on this CPU, perf's generic counter counts L2 misses, and cannot tell a cheap L3 hit from a slow trip to remote memory)

Measured on both machines over the same 60 seconds, counting only the application's own code (not time spent in the kernel):

| | Old OS (5.15) | New OS (6.8) | |
|---|---|---|---|
| instructions | baseline | -0.2% | same work |
| cycles | baseline | +11% | took longer |
| IPC | 1.45 | 1.30 | 10% less efficient |
| cache misses | baseline | +5-6% | small increase |

The new system does not run more code - no extra security path, no library doing more work. It runs the same instructions about 10% slower, and the extra cycles show up in the application's own code. Whatever the kernel is doing, it is making everyone else slower.

Keep one number in mind for later: cache misses rose only 5-6%, which on its own does not explain a 10% efficiency drop.

## Ruling things out, one at a time

An OS upgrade changes hundreds of things at once. The only reliable way through is one change per test, both machines measured at the same moment.

| Test | Gap after |
|---|---|
| CPU security mitigation (SRSO) off: `spec_rstack_overflow=off` | +12.3% |
| older CPU microcode | +12.3% |
| binary rebuilt on the new OS (glibc, toolchain) | still there |
| each process pinned to 2 NUMA nodes | +8.7% |
| both machines pinned to physical cores, SMT siblings idle | +13.6% |
| kernel 6.14 instead of 6.8 | +10.5% |
| **kernel 5.15 on the new OS, nothing else changed** | **~0%** |

One test nearly fooled me: pinning to physical cores on the new machine alone cut the gap to +3.4%. But that pinning makes this workload cheaper on *any* machine; pinned on both, the gap was back at +13.6%. **An optimisation applied to only one side of a comparison is not a result.**

The last row is the decisive one: same machine, userspace, binary and microcode, only the kernel swapped to 5.15, and every instance lands within ±2% of the old machine across four 60-second windows. The gap follows the kernel, not the hardware.

Swapping kernels remotely has traps of its own: on Ubuntu the network driver can sit in an `-extra` modules package that the kernel metapackage does not pull in, and booting the test kernel once with `grub-reboot` means a power cycle brings back the known-good one.

## Testing the scheduler theory, and losing

Within the kernel, the prime suspect was the scheduler. In 6.6 Linux replaced CFS with EEVDF, which changes how each CPU picks the next thread to run and how long it keeps it. The search for an idle CPU when a thread wakes up had changed too, back in 6.0.

The scheduler's statistics seemed to agree: on both 6.x kernels, threads moved between cores more often than on 5.15, and more often to another NUMA node. A thread that changes CCX starts with a cold cache; one that changes NUMA node reads its memory remotely. If so, pinning threads or switching off the suspect EEVDF behaviours should close part of the gap. These tests ran three instances per machine instead of four; under that load the default gap was +13 to +16%:

| Test on 6.8 | CPU, all instances (100% = one core) | Result |
|---|---|---|
| *5.15, for reference* | 1820% | baseline |
| default | 2060-2110% | the regression |
| each process's worker pools pinned to one NUMA node | 2435% | worse |
| worker pools pinned to two NUMA nodes | 2139% | no change |
| EEVDF feature `NO_RUN_TO_PARITY` | 2174% | no change |
| EEVDF feature `NO_PLACE_LAG` | 2061% | no change |

Tighter placement made it worse. Turning off the two EEVDF behaviours most often blamed for throughput regressions, the ones [a 2024 patch set proposed disabling by default](https://lkml.iu.edu/hypermail/linux/kernel/2410.2/01975.html) after a 12-17% database regression, did nothing. The moves are real, but they are not where the 12% goes.

## Looking at the whole machine

The answer had been hidden by a filter set up to keep the measurement clean: every `perf stat` so far counted only the application's own code. One `perf record` across all CPUs, kernel included, changed the picture:

| Whole machine, 10 s | 5.15 | 6.8 |
|---|---|---|
| cycles spent in the kernel | 30 G | 515 G (17×) |
| top kernel function | nothing in the top 30 | `mwait_idle`, **33% of all cycles** |
| cycles on one CPU that is ~92% idle, 5 s | 1.3 G | 3.7 G |

A third of all cycles went to a function whose only job is to wait. On 5.15 this never showed up because of what perf counts: on Zen, the cycles event is the CPU's ["Cycles not in Halt"](https://github.com/torvalds/linux/blob/v6.8/tools/perf/pmu-events/arch/x86/amdzen1/memory.json#L180) counter ([event `0x76`](https://github.com/torvalds/linux/blob/v6.8/arch/x86/events/amd/core.c#L255)). A halted core adds nothing to it; a core waiting in MWAIT does.

The early hunch was right: something in the kernel was making everyone else slower. I had just blamed the wrong thing.

## HLT, MWAIT, and why an idle core can slow down a busy one

An idle CPU waits in the kernel's idle routine until an interrupt brings new work. Normally a cpuidle driver picks a sleep state (C-state) from what the BIOS offers; on these servers none is loaded on either kernel (`current_driver` says `none`), so a default routine decides how to wait:

- **5.15** executes **HLT**: halt until the next interrupt. The hardware thread stops and gives up its share of the core.
- **6.x** executes **MWAIT**: wait until a memory location changes or an interrupt arrives. On this hardware such a thread keeps counting as "not in halt", almost three times the cycles on a nearly idle CPU (last row above).

The fix below proves the effect: change only how idle threads wait, and the busy threads get their efficiency back. How they lose it is less certain; two paths fit the counters:

- **SMT sharing, most of the gap.** Two hardware threads share each core, and when one halts, the other gets all of it. If a sibling in MWAIT keeps its share, the worker next to it gets less: the IPC drop from 1.45 to 1.30. It also fits the SMT test above, where each busy core's idle sibling still sat in MWAIT.
- **Boost, the smaller part.** If cores in MWAIT count as active, the busy ones clock lower: about 2.45 GHz effective on 6.8 against 2.5-2.6 GHz on 5.15 in the three-instance tests. A lower clock adds no cycles, it makes each one longer: CPU time rose +13 to +16%, cycles per instruction only +11 to +12%.

Both go away once idle threads halt, so the split does not change the fix. And if the extra cycles come from a shared core rather than from waiting on memory, the small rise in cache misses is no longer a puzzle. The cost comes from idle hardware threads, so it depends on load: it was measured at about 17% load, and a fully busy machine never runs the idle routine at all.

## Why the kernel changed: a trade-off, not a bug

Until 6.0 the default idle routine used MWAIT only on Intel; every other vendor got HLT. In 2022 AMD engineers removed that vendor check ([commit aebef63cf7ff](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/commit/?id=aebef63cf7ff222660fd321c47e24452e8437673), merged for Linux 6.0) to cut **wake-up latency**: on Zen 3 the commit reports p99 wake-up latency dropping from 2800 to 2300 ns.

It even names the setup it is for: "HPC customers who want to optimize for lower latency are known to disable Global C-States in the BIOS ... In this scenario, the cpuidle driver will not be loaded." That is exactly these servers.

For latency on Zen 3, upstream was right. For throughput on Zen 1 with plenty of idle hardware threads, the same change costs 12%.

## The fix

Add `idle=halt` to the kernel command line. It makes the default idle routine use HLT again, as 5.15 did.

```bash
sudo sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="/&idle=halt /' /etc/default/grub
sudo update-grub && sudo reboot
grep -o idle=halt /proc/cmdline    # confirm after reboot
```

Each run with the fix is side by side with 5.15: same input, same 30-second window on both machines.

| Configuration | CPU vs 5.15 | Cycles per instruction vs 5.15 |
|---|---|---|
| 6.8 default | +13 to +16% | +11 to +12% |
| 6.8 + `idle=halt` | +2.9% | +2% |
| 6.14 + `idle=halt` | -5.6% | +2% |
| 6.8 + `idle=halt`, a heavier mix at about 2× the load | +2.4% | +0.9% |
| newer 6.8 build + `idle=halt`, same heavier mix | -2.2% | -0.7% |

Cycles per instruction (the inverse of IPC) is the number to read, because it does not depend on how much input fell into the window: with the fix it stays within about 2% of 5.15, on three kernel builds and two loads. CPU time does depend on it, so it scatters around zero. Both fixed kernels still run EEVDF, the scheduler that took the blame.

`mwait_idle` disappears from the profile, and kernel cycles per 10 seconds drop from 515 G to 49-64 G (5.15: 30 G).

How to tell if you are affected:

```bash
cat /sys/devices/system/cpu/cpuidle/current_driver   # "none": the default idle routine decides
sudo dmesg | grep 'using mwait in idle threads'       # printed at boot when MWAIT was chosen
sudo perf top -a                                      # mwait_idle near the top when partly idle
```

## Choosing the strategy

`idle=halt` is not the only way to make idle cores truly stop:

| Option | Trade-off |
|---|---|
| `idle=halt` | measured back to baseline; rolled out |
| `idle=nomwait` | the same HLT idle here; unlike `idle=halt`, keeps deep C-states if the BIOS enables them |
| C-states on in the BIOS | a cpuidle driver takes over, but short idles use C1, which Zen firmware typically declares as MWAIT again |
| stay on 5.15 | the 24.04 userspace on an old kernel, a combination nobody else tests |
| accept it | ~10-12% more machines on this generation |

`idle=halt` won because it was measured, it is one boot parameter, and one reboot undoes it on machines nobody can walk up to. Its cost is the one upstream optimised away, slower wake-up from idle, which did not show up in this throughput workload; a latency-sensitive service might trade the other way.

It is rolled out only to the Zen 1 machines. The upstream change *improved* Zen 3, so newer generations get the parameter only after the same before-and-after test.

## Lessons learned

1. **An OS upgrade is a performance change.** Measure the same workload before and after, on the same hardware, with the same binary. Nothing in the logs will tell you.
2. **Compare ratios measured at the same moment.** When the input drives the cost, numbers from two different hours are noise.
3. **One change per test, applied to both sides.** The one time that rule was bent, it produced a fake fix.
4. **The loudest change is not always the cause.** A new scheduler is the obvious suspect in a kernel upgrade. It had a mechanism, a signal that tracked the gap, and no effect when tested.
5. **Profile the whole machine, not only your process.** Counting only the application's own code kept the numbers clean and hid the cause. When your code gets slower without doing more work, look at what the rest of the machine is doing, including when it is doing nothing.
6. **A kernel change is an infrastructure change, not a package update.** Check drivers, firmware and the boot path first, and keep a way back that does not need someone in the data centre.
