// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Can Bozaci

// L1 replacement, using three lines that alias to the same L1 set.
//
// Checking data values alone would not catch a broken replacement policy — the
// data stays correct whether or not the right way was evicted, because a wrong
// eviction just costs a refill. The policy is only observable through memory
// traffic, so this sequence asserts on hits and misses rather than on data.
class cache_replacement_vseq extends cache_base_vseq;

    `uvm_object_utils(cache_replacement_vseq)

    int unsigned busy_cycles;

    function new(string name = "cache_replacement_vseq");
        super.new(name);
    endfunction

    // An L1 miss that L2 answers causes no memory read, so L1 residency is
    // judged by how long the cache stays busy.
    task timed_read(bit [ADDR_WIDTH_P-1:0] addr, string label);
        busy_cycles = 0;
        fork
            data_read(addr, label);
            forever @(posedge vif.clk) if (vif.busy) busy_cycles++;
        join_any
        disable fork;
    endtask

    task body();
        bit [ADDR_WIDTH_P-1:0] alias_0 = 'h100;
        bit [ADDR_WIDTH_P-1:0] alias_1 = ADDR_WIDTH_P'(alias_0 + L1_ALIAS_STRIDE);
        bit [ADDR_WIDTH_P-1:0] alias_2 = ADDR_WIDTH_P'(alias_1 + L1_ALIAS_STRIDE);
        int unsigned reads_before, hit_cycles;

        // Fill both ways of the set.
        data_read(alias_0, "l1 replacement fill way 0");
        data_read(alias_1, "l1 replacement fill way 1");

        // Touching alias_0 must hit, and must also make it the more recently
        // used of the two.
        reads_before = read_count();
        timed_read(alias_0, "l1 replacement update lru hit");
        hit_cycles = busy_cycles;
        expect_no_memory_reads(reads_before, "l1 replacement update lru hit");

        // A third alias forces an eviction, which must claim alias_1 — the
        // least recently used way — not alias_0.
        data_read(alias_2, "l1 replacement force eviction");
        timed_read(alias_1, "l1 replacement evicted line refills");
        if (busy_cycles <= hit_cycles)
            `uvm_error("MISS_EXPECTED",
                       $sformatf("l1 replacement: the evicted line answered in %0d busy cycles, as fast as an L1 hit (%0d)",
                                 busy_cycles, hit_cycles))
        // The kept line must still be an L1 hit; alias_1 has now evicted alias_0,
        // so look at alias_2 instead.
        timed_read(alias_2, "l1 replacement most recent line stays");
        if (busy_cycles > hit_cycles)
            `uvm_error("HIT_EXPECTED",
                       $sformatf("l1 replacement: the most recent line took %0d busy cycles, an L1 hit takes %0d",
                                 busy_cycles, hit_cycles))
    endtask

endclass
