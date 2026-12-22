// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Can Bozaci

// Address-selective maintenance. The contract has three distinct parts, and all
// three are about *precision*: invalidating one line must not disturb another,
// flushing must be a no-op on a write-through cache, and invalidating the
// targeted line must actually force a refill.
//
// Each is checked by counting memory reads across the access, because the cache
// exposes no hit/miss signal.
class cache_line_maint_vseq extends cache_base_vseq;

    `uvm_object_utils(cache_line_maint_vseq)

    function new(string name = "cache_line_maint_vseq");
        super.new(name);
    endfunction

    // Defect D7: an adaptor registers its launch, so it can sample busy low in
    // the cycle a line invalidate is accepted and present a store in the next.
    // The store then looks its line up while the invalidate is clearing it.
    // Swept over the neighbouring cycles so the overlap cannot drift away.
    task run_store_overlap(int unsigned gap);
        bit [ADDR_WIDTH_P-1:0] word0 = ADDR_WIDTH_P'('h0640);
        bit [ADDR_WIDTH_P-1:0] word1 = word0 + (DATA_WIDTH_P / 8);
        string tag = $sformatf("line invalidate, store %0d cycle(s) later", gap);

        // Way 0 takes the alias and way 1 the line under test; freeing way 0 then
        // makes a store that wrongly allocates land on the alias's old bytes.
        line_invalidate(word0 + L1_ALIAS_STRIDE, {tag, ": alias absent"});
        line_invalidate(word0,                   {tag, ": line absent"});
        data_write(word1 + L1_ALIAS_STRIDE, 'h9999, '1, {tag, ": alias in way 0"});
        data_write(word0, 'h1111, '1, {tag, ": seed lower word"});
        data_write(word1, 'h2222, '1, {tag, ": seed upper word"});
        line_invalidate(word0 + L1_ALIAS_STRIDE, {tag, ": free way 0"});
        wait_idle(tag);
        fork
            maint_cmd(.flush(0), .invalidate(0), .flush_line(0), .invalidate_line(1),
                      .addr_valid(1), .addr(word0), .expect_error(0), .label(tag),
                      .issue_while_busy(1), .pulse_only(1));
            begin
                repeat (gap) @(negedge vif.clk);
                data_write(word0, 'h3333, 'h1, {tag, ": overlapping store"});
            end
        join
        wait_idle(tag);
        data_read(word1, {tag, ": the untouched word must survive"});
        data_read(word0, {tag, ": the stored word"});
    endtask

    task body();
        int unsigned reads_before;

        wait_idle("line maintenance idle entry");

        // Establish that line 0 is resident to begin with.
        reads_before = read_count();
        data_read('0, "line maintenance pre-hit line 0");
        expect_no_memory_reads(reads_before, "line maintenance pre-hit line 0");

        // Invalidating a different line must leave line 0 alone.
        line_invalidate(NEXT_LINE_ADDR, "line invalidate different line");
        reads_before = read_count();
        data_read('0, "line maintenance hit after other-line invalidate");
        expect_no_memory_reads(reads_before, "line maintenance hit after other-line invalidate");

        // Write-through means a flush has nothing to write back, so it must not
        // evict anything either.
        line_flush('0, "line flush no-op");
        reads_before = read_count();
        data_read('0, "line maintenance hit after line flush");
        expect_no_memory_reads(reads_before, "line maintenance hit after line flush");

        // Invalidating the targeted line must force it to refill.
        line_invalidate('0, "line invalidate line 0");
        reads_before = read_count();
        data_read('0, "line maintenance refill after line invalidate");
        expect_memory_reads(reads_before, "line maintenance refill after line invalidate");

        wait_idle("line maintenance idle exit");

        for (int unsigned gap = 0; gap < 4; gap++) run_store_overlap(gap);
    endtask

endclass
