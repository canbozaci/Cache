// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Can Bozaci

// A line that a load or a fetch brought in must be resident in L2 as well.
//
// The write-enable gating once dropped every L2 write of a read or fetch fill,
// so only stores ever put a line in L2. Nothing returned a wrong value, so only
// the memory traffic shows it.
class cache_l2_fill_vseq extends cache_base_vseq;

    `uvm_object_utils(cache_l2_fill_vseq)

    static const bit [ADDR_WIDTH_P-1:0] D = ADDR_WIDTH_P'('h0040);
    static const bit [ADDR_WIDTH_P-1:0] I = ADDR_WIDTH_P'(cache_ref_model::REF_BYTES / 2 + 'h0080);
    static const bit [ADDR_WIDTH_P-1:0] I_STRIDE = ADDR_WIDTH_P'(L1_INSTR_SET_COUNT_P * LINE_BYTES);

    function new(string name = "cache_l2_fill_vseq");
        super.new(name);
    endfunction

    task body();
        int unsigned reads_before;

        global_invalidate("L2 fill: start from an empty cache");

        // Without L2, a line that L1 lost has to come from memory again.
        if (L2_ENABLE_P == 0) begin
            for (int i = 0; i < 3; i++) data_read(D + ADDR_WIDTH_P'(i) * L1_ALIAS_STRIDE, "no L2: load");
            reads_before = read_count();
            data_read(D, "no L2: load again after L1 eviction");
            expect_memory_reads(reads_before, "no L2 to answer a load");
            for (int i = 0; i < 3; i++) instr_fetch(I + ADDR_WIDTH_P'(i) * I_STRIDE, "no L2: fetch");
            reads_before = read_count();
            instr_fetch(I, "no L2: fetch again after L1 eviction");
            expect_memory_reads(reads_before, "no L2 to answer a fetch");
        end

        // Two aliases push the line out of L1. With fewer L2 sets than this they
        // would push it out of L2 too.
        if (L2_ENABLE_P != 0 && L2_SET_COUNT_P >= 2 * L1_DATA_SET_COUNT_P) begin
            for (int i = 0; i < 3; i++) data_read(D + ADDR_WIDTH_P'(i) * L1_ALIAS_STRIDE, "L2 fill: load");
            reads_before = read_count();
            data_read(D, "L2 fill: load again after L1 eviction");
            expect_no_memory_reads(reads_before, "a loaded line must be in L2");
        end
        if (L2_ENABLE_P != 0 && L2_SET_COUNT_P >= 2 * L1_INSTR_SET_COUNT_P) begin
            for (int i = 0; i < 3; i++) instr_fetch(I + ADDR_WIDTH_P'(i) * I_STRIDE, "L2 fill: fetch");
            reads_before = read_count();
            instr_fetch(I, "L2 fill: fetch again after L1 eviction");
            expect_no_memory_reads(reads_before, "a fetched line must be in L2");
        end

        // Both ports miss on one line and each fills it. The scoreboard checks the
        // values, cache_dup_tag_check that the second fill reuses the way.
        global_invalidate("L2 fill: empty the cache before the shared line");
        data_and_instr_read(D + ADDR_WIDTH_P'(LINE_BYTES - DATA_WIDTH_P / 8), D, "L2 fill: load and fetch of one line");
        wait_idle("L2 fill shared line");
        reads_before = read_count();
        data_and_instr_read(D, D, "L2 fill: both again");
        expect_no_memory_reads(reads_before, "both ports filled the shared line");
    endtask

endclass
