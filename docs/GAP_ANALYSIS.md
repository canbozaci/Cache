# Cache Soft-IP Gap Analysis

This file tracks only unresolved gaps for the generic cache IP. Stable baseline and integration details live in:

- `docs/ARCHITECTURE.md` for repository boundaries, public interfaces, maintenance behavior, native memory protocol, and adaptor responsibilities.
- `docs/PARAMETERS.md` for legal parameter ranges, derived widths, supported configurations, and unsupported parameter claims.
- `docs/SRAM_INTEGRATION.md` for ASIC SRAM macro wrapper expectations and project-owned macro adapter hooks.
- `docs/TIMING_CONTRACT.md` for clocks, reset, CPU-side request timing, native memory handshakes, maintenance commands, known coherency limitations, and timing diagrams.
- `docs/VERIFICATION_PLAN.md` for the current regression gates, scoreboard matrix, random runs, block tests, and integration verification responsibilities.

## Fixed Defects

Kept here rather than deleted because each one says something about how this RTL
fails, and the same shapes recur. All were found by the constrained-random
traffic and the checkers added alongside it: the memory write-payload checker
for D1-D3, the duplicate-tag invariant for D5, and the directed configuration
matrix for D6. D7 and D8 came from the formal coherence proof, and D9 from reading and then measuring. Every one of them
is fixed, with a regression covering it. No RTL defect is known to be open.

**D1 — write-through corrupted unaligned stores. Fixed.** For a store at a byte
address that is not a multiple of `MEM_DATA_WIDTH/8`, the write-through path
loaded `ram_addr_l2_data_write` with the raw CPU address, so memory beats went
out on an unaligned address. The two consumers of that address then disagreed:
the strobe generator places byte lane N at slot `(addr%MEM_BYTE_COUNT + N)`,
which assumes the address names a memory word, while `cache.sv` derives the data
shift from `beat_address - store_address`, which is zero when the beat address
carries the offset. The offset was therefore applied twice in the strobes and
not at all in the data, and the lowest byte lanes were never driven onto the
memory bus.

Fixed by masking the address to its memory word at both load points in
`cache_controller.sv`; the existing delta arithmetic then produces the correct
lane shift for every beat. The L1 array had always placed these stores
correctly, which is why the defect was invisible to any read-back that hit in
cache, and why it took a read-back after an invalidate to expose it.

**D2 — the L2 write enable disagreed with its data source. Fixed.** Independent
of D1: it reproduced unchanged after the D1 fix, at the identical time, address
and value.

The L2 port-1 write data is a mux, `mem_rsp_valid_q ? memory beat : l1_data_block`,
but the write enable was qualified by `(write_through | mem_rsp_valid_q)`.
`write_through` stays asserted across the whole write-through pipeline,
*including the line fill that follows a write miss*, so on every cycle of that
fill where `mem_rsp_valid_q` was low the enable was still on while the mux was
handing L2 the L1 line instead of the beat that had just arrived. Each arriving
beat was written correctly and then immediately overwritten.

A probe on the L2 port during the failing store shows it directly: thirteen
consecutive write cycles, of which exactly one carries the intended data and the
rest carry zeros over the top of it. The line ends up valid and tagged with an
all-zero payload, so it answers later misses with zeros and never refetches.

Fixed in `cache.sv` by requiring the selected source to be valid:
`l2_p1_write_source_valid = mem_rsp_valid_q | (&l2_byte_enable_p1)`. A fill
enables one memory beat's worth of bytes at a time; the write-through L2 write
is the only case that enables the whole line at once, which is exactly when
`l1_data_block` is the intended source.

This was invisible to every read-back that L1 answers, which was every read-back
in the suite until now: the line has to leave L1 before L2 is consulted. That is
why it took eviction pressure to surface, and why it first looked like a
maintenance defect — invalidation is simply another way for a line to leave L1.

Minimal reproduction, now a regression test (`cache_write_evict_vseq`):

    global invalidate
    write   0x200 = beefbeefbeefbeef
    read    0x200                      -> correct, answered by L1
    read    0x200 + one L1 way-span    -> fills the set
    read    0x200 + two L1 way-spans   -> evicts the written line from L1
    read    0x200                      -> was 0 with zero memory reads

D1, D2 and the earlier `busy` defect all shared one shape: **a control signal
held across a window in which its associated data is not valid.** `busy` over
the write-through pipeline, the memory write address over an unaligned store,
and the L2 write enable over a fill. D3 is the mirror image --- a control signal
suppressed across a window where it *was* needed --- and D5 is a third variant,
a check disabled in one mode. Worth keeping in mind when reading this RTL: the
recurring fault is the qualifier on a control signal, not the datapath. D6 is
the exception and the most dangerous kind: not a control-signal fault at all,
but a width that silently disagreed with its parameter.

**D3 — the L2 fill way selection was never armed. Fixed.** This one was a
regression introduced by the first attempt at the D2 fix, found by the
1500-access random run inside `make coverage`.

    random[822] TRAF_READ_AND_FETCH/TRAF_ADDR_HOT addr=0x1420
      expected=9d783846fa1ffb3c
      actual  =9d783646fa1ffb3c

`cache_l2_replacement` uses `write_p1` for two different jobs: producing the
per-way write enable, and *arming* a burst — on `ram_write_start` it latches
`fill_active_p1` together with the way the whole fill will use. The first D2 fix
qualified `write_p1` itself, which suppressed the arming pulse as well as the
unwanted write. With no way ever selected, every beat of the following fill was
dropped: the probe showed `we_s1=0, we_s2=0` while the address, byte enables and
data were all correct.

L2 therefore kept a stale copy of the line while L1 and main memory were both
updated, and the stale byte reappeared once L1 evicted the line.

Fixed by moving the qualification from `write_p1` to the byte enables
(`l2_byte_enable_p1_gated`), which suppresses the data without disturbing the
arming or the way selection. The tag and valid bits are still written on those
cycles, which is harmless — the line being tagged is the line being filled.

The regression's random op count is now 1200 per seed rather than 400, because
this defect was invisible below roughly 800 accesses.

**D5 - a fill could install a line that was already resident. Fixed.** Found
while investigating D4, by the duplicate-tag invariant in
`tb/sva/cache_dup_tag_check.sv`. It is not the cause of D4, which reproduces
unchanged with this fixed; it is a separate defect that happened to share the
symptom.

Both levels are two-way, and both chose the way to write like this:

    if (hit_s1 & (~write_L2 | write_through)) ...   // L1
    if (hit_s1_p1 & write_through) ...              // L2 port 1

The qualifier makes the residency check inactive during a fill. A fill of a line
the set already held therefore skipped the hit test, fell through to the LRU
victim, and installed a *second copy of the same tag in the other way*. The L2
instruction port had no residency check at all, so an instruction refill
duplicated unconditionally.

A two-way hit resolves to way 0 --- `cache_set_output_select` is asserted only
for `hit_s2 & ~hit_s1` --- so once a line existed in both ways, way 0 answered
every read and the way-1 copy became unreachable. Any store that landed in way 1
was lost silently until the set was evicted or invalidated.

Fixed by making residency win over the replacement policy unconditionally at
both levels: if the line is already in a way, rewrite that way. `write_L2` and
`write_through` are consequently unused in `cache_l1_replacement` and are kept
on the port list only so the two levels keep matching interfaces.

The invariant that found it now runs in every build. It fires on the cycle the
duplicate is created rather than whenever a read happens to land on the stale
copy, which in the case that motivated it would have been 275 accesses later.

**D6 - line invalidate did nothing on any non-default geometry. Fixed.** The
most severe defect found in this IP, and the one that had gone unnoticed
longest. Found by the directed configuration matrix once it was run again after
the checkers were added.

Both tag/valid arrays tested and cleared the valid bit by selecting bits
straight out of the memory array:

    if (invalidate && mem[invalidate_addr][DATA_WIDTH-1] &&
        (mem[invalidate_addr][DATA_WIDTH-2:0] == invalidate_tag))
      mem[invalidate_addr][DATA_WIDTH-1] <= 1'b0;

Chaining a variable array index with a parameter-width part select resolves the
width from the module's *default* `DATA_WIDTH`, not the overridden one. Printed
from inside the array at `L1_SET_COUNT=32`, where the tag is 10 bits:

    DW=11  $bits(mem[0])=10  mem=0x400  valid=0  tagmatch=0

The parameter says 11, the select uses 10, so the valid bit is read from bit 9
instead of bit 10 and the tag compare comes out false. The same error in the
assignment cleared a tag bit and left the valid bit standing. Routing the word
through a whole-word temporary gives the correct widths:

    $bits(inv_word)=11  inv_word=0x400  msb=1  eq=1

At the default geometry the tag is 9 bits, so `DATA_WIDTH` is 10 either way and
the defect is invisible. At any other tag width `maint_invalidate_line` reported
success while leaving the line valid and resident, and it kept answering hits
with stale data -- confirmed directly: `v0=1 tag0=0 hit=10` after the invalidate
at `L1_SET_COUNT=32`, against `v0=0 hit=00` at the default.

A maintenance operation that reports success and silently does nothing is the
worst failure mode this IP has, and it would have shipped invisible on any
configuration other than the default.

Fixed in `cache_l1_memory_tag_valid_array.sv` and
`cache_l2_memory_tag_valid_array.sv` by reading the stored word into a temporary
and writing it back whole, so no chained select remains on either the read or
the write side. The L2 array had the identical latent defect; it had simply not
been reached at the geometries exercised so far. Both sides had to change --
fixing only the read still failed, because the assignment continued to clear the
wrong bit.

The lesson generalises beyond this IP: **a parameter-width part select chained
onto a variable array index cannot be trusted to use the overridden width.**
Anywhere else this pattern appears it should be rewritten the same way.

**D4 - a store to a resident line disappeared. Fixed.** Seed 1, access 99385 of
the 100k-access soak: a read of `0x1800` returned the value from before the store
at access 99344.

    99314  write 0x1808                      (upper word of the line)
    99344  write 0x1800 = b1b6d110c17b3eac   (lower word), hit, +0 memory reads
    99372  read  0x1808                      correct
    99385  read  0x1800 -> da6c0a2f59cc44be  WRONG, the pre-store value

The cause was the L2 address. `cache_l2` takes a line address, and `cache.sv` gave
it the low bits of the *byte* address on both ports and on the invalidate port.
Each word of a line therefore had its own L2 entry, holding its own copy of the
whole line. The store to `0x1800` updated the copy filed under `0x1800`. The copy
filed under `0x1808` still held the old lower word. When L1 lost the line, the
read of `0x1808` refilled L1 from that older copy, and the read of `0x1800` then
hit in L1. The preserved trace, `d4probe_console.log`, shows that refill
delivering `da6c...` at 50402.125us, inside access 99372.

It was fixed in a584373, which slices a line address at all three ports. That
change was made for the 32 kB aliasing it also caused; the link to D4 was
suspected at the time but not shown.

Two statements in earlier versions of this section were wrong:

- *"No L2 write occurred."* The probe compared L2's address with a line address
  while the RTL was driving a byte address, so it could not match a store to
  `0x1800`. The L2 write did happen, to that word's own entry.
- *"The failure vanished when the testbench schedule shifted 0.5%."* The later run
  used different RTL. Two rebuilds that
  differ only in the L2 addressing reproduce both recordings. The byte address
  matches the failing one and the line address the later one, in every
  timestamp, address and data value compared. They part from each other at
  access 105.

The binary said to be preserved at `sim/build/uvm_probesmoke` does not exist. It
is not needed: putting the byte address back at the three ports brings the
defect back exactly. Seed 1 with 99400 accesses then fails at access 99385, at
50408.85us, with the same two values as the original run.

`cache_wt_l2_vseq` now starts with the seven accesses that show it. On the old
addressing it reads `da6c` for `b1b6`, and 32 of the 128 sweep cases that follow
fail as well, so the "all clean" sweeps recorded earlier had been run on fixed
RTL. The current RTL passes all of it. `cache_wt_l2_check.sv` would have caught the
original: it requires an L2 write at the *line* address whether or not L2 held the
line, and on the old addressing it fires within the first directed sequences. It
checked only that a write happened, so it now also checks that L2 received the
same line as L1.

**D7 - a store overlapping a line invalidate corrupted the line. Fixed.** Found by
the formal proof below, not by simulation, and not the cause of D4: D4's store hit
in L1 throughout, 214 accesses after the last invalidate of its line, while D7
needs the invalidate to be accepted in the cycle before the store is launched.

An adaptor registers its launch, so it can sample `busy` low in the cycle a line
invalidate is accepted and present a store in the next one. The tag arrays are
read-first, so the store saw the old valid bit and took the hit path while the
line was being cleared. It then wrote only its own bytes into a newly tagged way,
left the rest of that way as it was, and copied the result into L2. The store now
waits in `state_data_write_step0` while the invalidate pulse is active. The wait is
one cycle and cannot be extended: `busy` is high in that state, so no further
maintenance command can execute. Regression: `cache_line_maint_vseq`.

**D8 - a held store was performed twice, the second time wrongly. Fixed.** Also
found by the formal proof. The contract asks a master to hold its command until
`busy` falls, and queued maintenance keeps `busy` high after the store itself is
done. The controller saw the command still asserted and ran it again. That second
pass started with the last beat index of the first, so beat 0 went to main memory
with another beat's strobes. A single-beat store was only repeated, which is
harmless in memory. `write_served` now stops a finished store from relaunching.
The UVM driver pulses its writes, which is why no test had seen it. Regression:
`cache_busy_maint_vseq`, using the new `hold_write` option.

**D9 - only stores ever put a line in L2. Fixed.** A speed defect, not a wrong
result, so no data check could see it. Commit 6e5b200 qualified both L2 write
enables with the memory response valid. The start pulse that picks the way for a
fill comes before the first response, so it no longer reached
`cache_l2_replacement`, and every beat of a read or fetch fill was dropped. The
D3 fix restored the pulse for one case, the refill after a store miss, where
`write_through` is high. Measured on the CPU, no read or fetch miss ever
allocated a line, and no fetch ever hit in L2.

L2 is now written once per fill, the whole line in one cycle, when the last beat
is in the fill block. Restoring the pulse alone would have set the tag at the start
of the fill, with the line valid but half filled until its end, and the other port
running. The single write also replaces the byte enable gating described under D2
and D3. Regression: `cache_l2_fill_vseq`.

`cache_replacement_vseq` used to take a memory read as the sign that L1 had lost a
line, which held only because of this defect. It now compares busy times.

L2 can now hold lines that only a fetch asked for, so such lines can push out
data. A loop over more data than L2 holds loses the hits it used to get on the
lines its own stores had left there.

Cycles on RV32I with a one-wait-state SRAM. Before and after: L1 512 B each, L2 2 kB.
No L2: L1 1 kB each. Areas are the cache alone in SKY130 standard cells, arrays as
flip-flops, before placement.

| Program | before D9 | with L2 | no L2, L1 doubled |
|---|---:|---:|---:|
| arith | 5,008 | 4,973 | 4,821 |
| division | 18,860 | 18,601 | 18,346 |
| function (calls, stack) | 234,936 | 234,936 | 213,330 |
| memcpy | 28,189 | 28,189 | 26,580 |
| random, straight-line | 24,539 | 24,539 | 23,878 |
| loop inside L1 | 81,827 | 81,827 | 81,294 |
| loop, 1 kB of code | 217,469 | 88,672 | 87,497 |
| loop, 1.5 kB of code | 353,582 | 135,282 | 278,867 |
| loop over 1 kB of data | 180,931 | 180,931 | 168,686 |
| loop over 1.5 kB | 270,211 | 270,701 | 332,398 |
| loop over 4 kB | 458,571 | 503,371 | 492,598 |
| **area, mm2** | 1.546 | 1.490 | 0.795 |

The programs and the bench are in `cpu_subsystem`, `scripts/run_l2_perf.sh`.

## Formal Coherence Proof

`make formal` checks that every valid L1D and L2 copy of a line matches main
memory whenever the cache is idle, and that reads return the last stored value.
It is an induction over whole commands: it starts from *any* cache contents that
satisfy the invariant and runs one command to completion, so it does not depend
on reaching a rare state the way the soak does. `formal/coherence_formal.v`
states the assumptions. Each command runs under two kinds of master:
`cache_rv32i_adapter`, and the UVM drivers.

**Correction, 2026-12-23.** The read, fetch and read+fetch results that stood here
are withdrawn: in those cases synthesis had reduced the reference value to a
constant, so the data comparison could not fail. Only the store proof is valid (a
mutant that corrupts the data fails it). The harness is being fixed and rerun. No
RTL defect is known from this; reads and fetches rest on simulation until then.

| Command | Result |
|---|---|
| store | proved under both masters |
| read, fetch, read+fetch | **not proved**: earlier passes were empty, reruns pending |

The read+fetch failure is the completion limit, not wrong data. On the slowest
memory, one invalidate makes both misses run twice, and the command then finishes
one cycle after the 140-cycle limit, with correct data. Every other check held for
the commands that finish inside the limit. Closing it needs a run with a higher
`T_MAX` and `DEPTH`, which has not been done.

Removing the D7 fix makes the store case fail at cycle 19. Removing the D8 fix
makes it fail at cycle 38.

Limits:

- It has been run for one byte (offset 0 of the line at 0) with two sets per
  level, 64-bit data, 32-bit memory and 128-bit lines. `W_BYTE` selects another.
- At most one maintenance command may arrive after the launch. For read+fetch that
  includes the launch cycle.
- A fetch is checked only if it misses L1I. L1I is not coherent by contract.
- Fetch together with a store is not tried, because the contract excludes it.
- D4's cause is outside its reach: the invariant assumes the L2 line addressing.
  `cache_wt_l2_vseq` and `cache_wt_l2_check.sv` cover that.

## Remaining Design Gaps

- Data widths above 128 bits are not release-supported yet.
- A write burst always opens at beat 0 but is only as long as its highest
  strobed beat, so a store confined to an upper beat spends a bus cycle with
  `mem_req_wstrb == 0`. Harmless against a strobe-honouring memory, but a bus
  without byte enables cannot express it. Counted by the `c_write_beat_no_strobe`
  functional bin.

## Remaining Verification Gaps

- No parameter legality checks in the RTL: `docs/PARAMETERS.md` states the legal
  ranges, and nothing enforces them, so an illegal configuration elaborates into
  broken hardware rather than failing the build.
- Random traffic keeps data and instruction accesses in disjoint regions, so the
  documented I/D incoherency case is exercised only by the directed sequence.
- Random stores are naturally aligned, so D1's path is reached only by the
  directed write sequence.

## Priority Plan

P0 before first real version:

- Keep `make verify` passing after every update. It runs in CI on every push
  and pull request.
- Keep release collateral aligned with the current public IP contract.

P1 for stronger bus-width genericity:

- Add parameter checks for illegal combinations.
- Add scoreboard coverage for `DATA_WIDTH` values above 128 bits when needed.
- Sweep more L1/L2 set counts. D6 was a geometry-dependent defect that the
  default configuration could not expose, so breadth here has already paid for
  itself once.
- Extend random traffic to unaligned stores. D1 is fixed, so this is no
  longer blocked.

P2 before release maturity:

- Raise RTL toggle coverage, which `make coverage` reports well below line and
  branch coverage.
