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

| Suspect | Test | Gap after |
|---|---|---|
| CPU security mitigation (SRSO) | turned off with `spec_rstack_overflow=off` | +12.3% |
| CPU microcode | booted with the older microcode | +12.3% |
| glibc and toolchain | binary rebuilt on the new OS | still there |
| NUMA placement | each process pinned to 2 NUMA nodes | +8.7% |
| hyperthreading (SMT) contention between busy threads | both machines pinned to physical cores only | +13.6% |
| that particular kernel | kernel 6.14 instead of 6.8 | +10.5% |

The security mitigation was the first suspect, since the old machine's 5.15 build predates it. Turning it off changed nothing; neither did the microcode. Rebuilding the binary on the new OS did not close the gap either (that build was also a newer version of the code, so not a perfect test, but enough to rule out "built on the old system").

One test nearly fooled me. Pinning the processes to physical cores on the new machine alone dropped the gap to +3.4%, which looked like a fix. It was not: that pinning makes this workload cheaper on *any* machine, and with the same pinning on both, the gap was back at +13.6%. **An optimisation applied to only one side of a comparison is not a result.**

## The kernel swap

Two explanations were left: the kernel, or this particular machine - BIOS settings, memory layout, firmware. The test that separates them: keep the new OS, change only the kernel.

| Kernel on the new-OS machine | CPU vs the old-OS machine |
|---|---|
| 6.8 (release default) | +12% |
| 6.14 (newer hardware-enablement kernel) | +10.5% |
| **5.15 (from the previous long-term release)** | **~0%, every instance within ±2%** |

Same machine, same userspace, same binary, same microcode. With 5.15 the difference is gone. The machine is fine; the gap follows the kernel. The 5.15 used for the swap is a much later build than the one on the old machine, and it already includes the security mitigation ruled out above, so that suspect is cleared a second time. (The 5.15 result rests on four clean 60-second windows; the measurement trap below explains why there are not more. All four agreed.)

## What the scheduler does differently

The scheduler keeps per-thread statistics that can be read without any tracing: time spent waiting for a CPU (`/proc/<pid>/task/*/schedstat`) and the number of moves between cores (`/proc/<pid>/task/*/sched`). Sampling which core each thread ran on once per second also shows how often it changed NUMA node.

| Per process | 5.15 | 6.8 | 6.14 |
|---|---|---|---|
| time waiting for a CPU | ~8 ms/s | ~32 ms/s | ~8 ms/s |
| moves between cores | ~390/s | ~500-550/s | ~450/s |
| on a different NUMA node than 1 s earlier | ~49% * | ~68% | ~52-62% |

*The 6.8 column was measured with a newer build of the same application; 6.14 and 5.15 with the binary used everywhere else in this post.*

*\* The 5.15 figure in the last row is from the old-OS machine; the swapped machine on 5.15 was not sampled cleanly for it.*

**Wait time was a red herring.** On 6.8 threads waited four times longer for a CPU, on a machine only 17% busy, and that looked like the answer. Then 6.14 brought wait time back to the 5.15 level while the CPU gap stayed at 10.5%.

**Moves are the signal that tracks the gap.** Both 6.x kernels move threads more often, and more often across NUMA nodes. On 5.15 the numbers match the old machine exactly.

The likely mechanism follows from the topology. A thread that changes CCX loses its warm cache; one that changes NUMA node now reads its memory remotely. Same instructions, data further away, lower efficiency. It fits the counters, with one gap: cache misses rose only 5-6%, so either remote and cross-CCX accesses cost more than a miss counter shows, or something else is involved too. This is a hypothesis, not yet a proof.

The prime suspect for *why* placement changed is the scheduler itself. In kernel 6.6 Linux replaced CFS, its scheduling algorithm for sixteen years, with a new one called EEVDF, which changes how each CPU picks the next thread to run and how long that thread keeps it. The search for an idle CPU when a thread wakes up had changed as well, back in 6.0. Zen 1, with sixteen small caches and eight NUMA nodes in one box, is about as sensitive to placement as x86 hardware gets.

It was a good theory: a real change, a plausible mechanism, a signal that tracked the gap. It was also wrong, as the next round of tests showed.

## Traps along the way

Swapping kernels on a remote server is where most of the actual risk was. Three traps, each of which would have cost a trip to the remote console:

**The network driver was not in the kernel package.** Ubuntu splits kernel modules into a base package and an `-extra` package, and this server's network card driver lives in `-extra`. The metapackage for the newest kernel did not pull `-extra` in, so installing it as suggested would have produced a machine that boots without network. Check where your network and storage drivers live before rebooting into a new kernel:

```bash
dpkg -S $(modinfo -n <nic_driver>)    # which package ships the running driver
```

**Firmware compression.** Newer Ubuntu compresses firmware with zstd, which the original 5.15 could not read. The build used here had it backported (`CONFIG_FW_LOADER_COMPRESS_ZSTD=y`), but on an old kernel with a new userspace, check it rather than assume it.

**GRUB boots the newest kernel.** An older kernel never becomes the default on its own. A one-shot boot keeps the test reversible: if it does not come up, a power cycle returns to the known-good kernel.

```bash
sudo sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
sudo update-grub && sudo grub-set-default 0
sudo grub-reboot "Advanced options for Ubuntu>Ubuntu, with Linux 5.15.0-203-generic"
```

And one measurement trap: halfway through the 5.15 run, an extra and much heavier job was started on only one of the two machines, and from then on the new machine looked *13% faster*. Any load that is not the same on both sides turns the ratio into noise.

## Testing the scheduler theory, and losing

If the scheduler were the cause, controlling placement by hand or switching off the most suspect EEVDF behaviours should close at least part of the gap. Each test ran on 6.8 under the same load. This series and the fix below ran three instances per machine rather than four; under that load the default gap measured +13 to +16%:

| Test on 6.8 | CPU, all instances (100% = one core) | Result |
|---|---|---|
| *5.15, for reference* | 1820% | baseline |
| default | 2060-2110% | the regression |
| each process's worker pools pinned to one NUMA node | 2435% | worse: contention and shared SMT cores, involuntary context switches 66 → 1483/s |
| worker pools pinned to two NUMA nodes | 2139% | no change |
| EEVDF feature `NO_RUN_TO_PARITY` | 2174% | no change |
| EEVDF feature `NO_PLACE_LAG` | 2061% | no change |

Tighter placement made it worse, not better. Turning off the two EEVDF behaviours most often blamed for throughput regressions, the same two that [a 2024 patch set proposed disabling by default](https://lkml.iu.edu/hypermail/linux/kernel/2410.2/01975.html) after a 12-17% database regression, did nothing. The moves between cores are real, but they are not where the 12% goes.

## Looking at the whole machine

The answer had been hidden by a filter set up to keep the measurement clean. Every `perf stat` so far counted only the application's own code, because the question was "why is *my* code slower". One `perf record` across all CPUs, kernel included, changed the picture:

| Whole machine, 10 s | 5.15 | 6.8 |
|---|---|---|
| cycles spent in the kernel | 30 G | 515 G (17×) |
| top kernel function | nothing in the top 30 | `mwait_idle`, **33% of all cycles** |
| cycles on one CPU that is ~92% idle, 5 s | 1.3 G | 3.7 G |

A third of all cycles on the machine went to a function whose only job is to wait. On a machine that is about 83% idle, this is the idle time itself, showing up as cycles. On 5.15 it never showed up because of what perf counts: on Zen, the cycles event is the CPU's ["Cycles not in Halt"](https://github.com/torvalds/linux/blob/v6.8/tools/perf/pmu-events/arch/x86/amdzen1/memory.json#L180) counter ([event `0x76`](https://github.com/torvalds/linux/blob/v6.8/arch/x86/events/amd/core.c#L255)). A halted core adds nothing to it. A core waiting in MWAIT does.

The earlier hunch, that whatever the kernel is doing makes everyone else slower, was right. I had just blamed the wrong thing the kernel does.

## HLT, MWAIT, and why an idle core can slow down a busy one

When a CPU has nothing to run, the kernel parks it in an idle routine until an interrupt brings new work. Normally a cpuidle driver picks a sleep state (C-state) from what the BIOS offers. On these servers no cpuidle driver is loaded on either kernel (`/sys/devices/system/cpu/cpuidle/current_driver` says `none`), which is what happens when C-states are turned off in the BIOS, a common setting on servers tuned for performance. Without a driver, the kernel uses one default idle routine for every CPU:

- **5.15** executes **HLT**: halt until the next interrupt. The hardware thread stops and gives up its share of the core.
- **6.x** executes **MWAIT**: wait until a memory location changes or an interrupt arrives. On this hardware a thread waiting that way keeps showing up in the "not in halt" counter: almost three times the cycles on a nearly idle CPU (last row of the table above). It does no useful work, but for a good part of its idle time the hardware does not treat it as halted.

That idle threads slow down busy ones is established by the fix below: change only how idle threads wait, and the busy threads get their efficiency back. The path is less certain. Two candidates fit the counters:

- **SMT sharing.** Each physical core runs two hardware threads. When one halts, the other gets the whole core. If a sibling sitting in MWAIT still holds its share, the worker thread next to it gets less of the core. That would explain the IPC drop from 1.45 to 1.30, the extra *cycles*, which is most of the gap. It also fits the earlier SMT test: pinning to physical cores leaves each busy thread's sibling idle, and on 6.8 an idle sibling sits in MWAIT, so the gap stayed.
- **Boost.** EPYC boost depends on power headroom and the number of active cores. If cores in MWAIT count as active and draw power, the busy cores clock lower. In the three-instance series they ran at about 2.45 GHz effective on 6.8 against 2.5-2.6 GHz on 5.15. A lower clock does not add cycles, it makes each one longer. That is the smaller part: it accounts for the few points by which CPU time grew more than cycles did in that series (+13 to +16% CPU for +11 to +12% cycles per instruction).

How the gap splits between the two does not change the fix: both disappear once idle threads halt. Separating them cleanly takes one more experiment, taking the SMT siblings of the busy cores offline on 6.8. Either way, the gap left open earlier is accounted for: if the extra cycles come from a shared core rather than from waiting on memory, a miss counter has no reason to move much.

One consequence holds whichever path dominates: the cost is tied to hardware threads that are idle, so it depends on how full the machine is. The regression was measured at about 17% machine load. A machine with every thread busy never runs the idle routine at all.

## Why the kernel changed: a trade-off, not a bug

The change is deliberate, and the source shows it plainly. In 5.15 the default idle routine uses MWAIT only on Intel; every other vendor gets HLT. In 2022 AMD engineers removed that vendor check: if the CPU advertises MWAIT, use it ([commit aebef63cf7ff](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/commit/?id=aebef63cf7ff222660fd321c47e24452e8437673), merged for Linux 6.0). The motivation was **wake-up latency**. On Zen 3 the commit reports p99 wake-up latency dropping from 2800 to 2300 ns, which it counts as a 21.74% improvement, and about 45% more context switches per second in a micro-benchmark.

The commit message also names who it is for: "HPC customers who want to optimize for lower latency are known to disable Global C-States in the BIOS ... In this scenario, the cpuidle driver will not be loaded." These servers are in exactly that scenario. Ubuntu 20.04 with 5.15 sits just before the change; the 6.8 and 6.14 kernels of 24.04 sit after it.

So upstream optimised for wake-up latency, measured the gain on Zen 3, and was right for that workload. For a throughput-bound workload on Zen 1 with plenty of idle hardware threads, the same change costs 12%. The scheduler change in 6.6 arrived in the same upgrade and was the louder suspect, which is exactly why it got the blame.

## The fix

Add `idle=halt` to the kernel command line. It makes the default idle routine use HLT again, as 5.15 did.

```bash
sudo sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="/&idle=halt /' /etc/default/grub
sudo update-grub && sudo reboot
grep -o idle=halt /proc/cmdline    # confirm after reboot
```

Each fixed row below is a side-by-side run against 5.15: same input, same 30-second window on both machines.

| Configuration | CPU vs 5.15 | Cycles per instruction vs 5.15 |
|---|---|---|
| 6.8 default | +13 to +16% | +11 to +12% |
| 6.8 + `idle=halt` | +2.9% | +2% |
| 6.14 + `idle=halt` | -5.6% | +2% |
| 6.8 + `idle=halt`, a different mix at about twice the load | +2.4% | +0.9% |
| newer 6.8 build + `idle=halt`, same heavier mix | -2.2% | -0.7% |

Four windows with the fix, on three kernel builds and two different loads. Cycles per instruction (the inverse of IPC) is the number to read: it stays within about 2% of 5.15 every time, down from +11 to +12%. CPU time in a single 30-second window also depends on how much work happened to fall inside that window on each machine, so it scatters on both sides of zero, from -5.6% to +2.9%, and averages out near zero. By the measure that does not depend on the input, the two kernels are indistinguishable with `idle=halt`.

Both fixed kernels still run EEVDF, the scheduler that took the blame. Nothing about it changed; only the idle routine did.

`mwait_idle` disappears from the profile, and kernel cycles per 10 seconds drop from 515 G to 49-64 G under the same load (5.15: 30 G). The 19-34 G still above the 5.15 level is about 1% of the machine's capacity or less; one known difference is the timer tick, 1000 Hz in Ubuntu's 6.x kernels (`CONFIG_HZ=1000`) against 250 Hz on this 5.15.

How to tell if you are affected:

```bash
cat /sys/devices/system/cpu/cpuidle/current_driver   # "none" means the default idle routine decides
sudo dmesg | grep 'using mwait in idle threads'       # printed at boot when MWAIT was chosen
sudo perf top -a                                      # mwait_idle near the top on a partly idle box
```

## Choosing the strategy

`idle=halt` is not the only way out. What matters is whether idle cores truly stop, and there are several ways to get there:

| Option | Effect | Status |
|---|---|---|
| `idle=halt` | default idle back to HLT, as on 5.15 | measured, back to baseline; rolled out |
| `idle=nomwait` | forbids MWAIT: the default idle routine falls back to HLT, and with a cpuidle driver C1 becomes HLT too | not run here |
| enable C-states in the BIOS | a cpuidle driver takes over: deep sleep for long idles, but short ones use C1, which Zen firmware typically declares as MWAIT again | not tested; changes wake latency and power behaviour, needs its own measurement |
| stay on 5.15 with the new userspace | back to baseline | works, but a combination nobody else tests: the 24.04 userspace on the previous release's kernel |
| accept it | none | ~10-12% more machines on this generation |

`idle=halt` won because it was the only option that was measured, it is one line on the kernel command line, and it is undone with one reboot on machines that are not next to anyone. Changing BIOS C-state settings on remote servers is none of those. The cost of `idle=halt` is the one upstream optimised away: slower wake-up from idle. For a throughput workload with 100+ threads per process, where each unit of work takes milliseconds, it did not show up in any measurement. For a latency-sensitive network service it might, and the trade could go the other way.

It is rolled out only to the Zen 1 machines. Newer generations were not measured, and since the upstream change *improved* Zen 3, I would not copy the parameter to them without the same before-and-after test.

## Lessons learned

1. **An OS upgrade is a performance change.** Measure the same workload before and after, on the same hardware, with the same binary. Nothing in the logs will tell you.
2. **Compare ratios measured at the same moment.** When the input drives the cost, numbers from two different hours are noise.
3. **One change per test, applied to both sides.** The one time that rule was bent, it produced a fake fix.
4. **The loudest change is not always the cause.** A new scheduler is the obvious suspect in a kernel upgrade. It had a mechanism, a signal that tracked the gap, and no effect when tested.
5. **Profile the whole machine, not only your process.** Counting only the application's own code kept the numbers clean and hid the cause. When your code gets slower without doing more work, look at what the rest of the machine is doing, including when it is doing nothing.
6. **A kernel change is an infrastructure change, not a package update.** Check drivers, firmware and the boot path first, and keep a way back that does not need someone in the data centre.
