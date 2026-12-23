// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Can Bozaci

// One-transaction induction for L1D / L2 / memory coherence (defect D4).
//
// One byte W is tracked: `mem_w` is what main memory holds, `gold`
// what the CPU last stored. INV says that no valid L1D or L2 copy of W's line
// differs from `gold`, no line sits in both ways, and memory agrees.
//
// -DNO_L2 checks the cache with L2_ENABLE = 0; the L2 terms then drop out.
//
// Cycle 0 is an ARBITRARY idle state satisfying INV: any cache contents, any
// LRU state. One arbitrary command (read, write, fetch, or read+fetch) runs
// with arbitrary maintenance requests and memory timing. `bad` rises if a read
// returns anything but `gold`, if a fetch that misses L1I does, if the cache is
// idle again with INV broken, or if it is not idle again by cycle T_MAX. So if `bad` is unreachable
// through T_MAX, INV holds after any number of commands.
//
// The launch is pinned to cycle 3. Maintenance is free in every cycle, so all
// its phases relative to the launch are still covered.
//
// Assumptions fold into `ok` instead of using assume(), so a plain AIGER
// model checker can run it. Fetch + write is not tried: docs/TIMING_CONTRACT.md
// says it is unsupported.
`ifdef NO_L2
`define L2_ON 0
`else
`define L2_ON 1
`endif
module coherence_formal #(
    parameter ADDR_WIDTH = 8, MEM_W = 32,
    parameter T_MAX = 140, VACUITY = 0, W_BYTE = 0, ONE_MAINT = 0,
    parameter [2:0] CMD = 3'b001,          // {fetch, write, read}
    parameter [0:0] STYLE = 0
) (
    input clk,
    input cmd_in,
    input [ADDR_WIDTH-1:0] go_daddr, go_iaddr, junk_d, junk_i, maint_addr,
    input [63:0] go_wdata, input [7:0] go_wstrb,
    input mem_ready, mem_delay, input [MEM_W-1:0] rsp_junk,
    input m_flush, m_inval, m_flush_line, m_inval_line, m_av,
    output fail
);
    localparam MB = MEM_W / 8;
    localparam IDLE = 0, LAUNCH = 1, ACTIVE = 2, GAP1 = 3, GAP2 = 4, GAP3 = 5;

    reg first = 1; always @(posedge clk) first <= 0;
    reg [7:0] age = 0;                 // cycles since the launch

    // A constant per run: a symbolic W makes every array read a mux and the
    // proof intractable. Set it with -chparam W_BYTE.
    wire [ADDR_WIDTH-1:0] W = W_BYTE;
    reg [2:0] st = IDLE;
    reg ran = 0;
    wire rd = CMD[0], wr = CMD[1], ifetch = CMD[2], style = STYLE;
    reg [1:0] t = 0; always @(posedge clk) if (t != 3) t <= t + 1;
    reg [ADDR_WIDTH-1:0] daddr, iaddr;
    reg [63:0] wdata; reg [7:0] wstrb;
    reg [7:0] gold, mem_w;             // arbitrary initial value

    wire busy, mv, mw; wire [31:0] ma; wire [MEM_W-1:0] mwd; wire [MB-1:0] mws;
    wire [63:0] rdata; wire [31:0] idata;

    // ---- CPU side: idle, launch, hold until busy falls, gap
    wire launch = (st == IDLE) && (t == 3) && !ran;
    wire legal = !busy && (go_daddr[3:0] <= 8) && (go_iaddr[1:0] == 0) && (go_wstrb != 0);
    wire [ADDR_WIDTH-1:0] w_off = W - go_daddr;
    wire [ADDR_WIDTH-1:0] r_off = W - daddr;
    always @(posedge clk) begin
        if (ran && age != 8'hff) age <= age + 1;
        case (st)
        IDLE: if (launch) begin
            st <= LAUNCH; ran <= 1;
            daddr <= go_daddr; iaddr <= go_iaddr; wdata <= go_wdata; wstrb <= go_wstrb;
            if (wr && w_off < 8 && go_wstrb[w_off[2:0]]) gold <= go_wdata[w_off[2:0]*8 +: 8];
        end
        LAUNCH: st <= ACTIVE;
        ACTIVE: if (!busy) st <= GAP1;
        GAP1: st <= style ? GAP2 : IDLE;   // the UVM drivers wait longer
        GAP2: st <= GAP3;
        default: st <= IDLE;
        endcase
    end

    // The two masters that exist. style 0, cache_rv32i_adapter: every command
    // drops combinationally with busy (cmd_in breaks the loop; `ok` ties it).
    // style 1, the UVM drivers: reads held one cycle past busy, writes a
    // two-cycle pulse, address kept until the next command. The adapter only
    // keeps its address through the cycle after busy falls.
    reg active_q = 0; always @(posedge clk) active_q <= (st == ACTIVE);
    wire cmd_adapter = (st == LAUNCH) || cmd_in;
    wire cmd_ok = (st == ACTIVE) ? (cmd_in == busy) : !cmd_in;
    wire rd_on = style ? (st == LAUNCH || st == ACTIVE || st == GAP1) : cmd_adapter;
    wire wr_on = style ? (st == LAUNCH || (st == ACTIVE && !active_q)) : cmd_adapter;
    wire addr_on = style || (st == LAUNCH) || (st == ACTIVE) || (st == GAP1);

    // ---- memory: one beat outstanding, arbitrary data except for byte W
    reg rsp_pend = 0, stalled = 0, delayed = 0; reg [31:0] rsp_addr;
    wire ready = mem_ready || stalled;
    wire rsp_v = rsp_pend && (!mem_delay || delayed);
    wire [31:0] wr_beat_off = {{(32-ADDR_WIDTH){1'b0}}, W} - ma;
    wire [31:0] rd_beat_off = {{(32-ADDR_WIDTH){1'b0}}, W} - rsp_addr;
    reg [MEM_W-1:0] rsp_data; integer b;
    always @* begin
        rsp_data = rsp_junk;
        for (b = 0; b < MB; b = b + 1) if (rd_beat_off == b) rsp_data[b*8 +: 8] = mem_w;
    end
    always @(posedge clk) begin
        stalled <= mv && !ready;
        delayed <= rsp_pend && !rsp_v;
        if (rsp_v) rsp_pend <= 0;
        if (mv && ready && !mw) begin rsp_pend <= 1; rsp_addr <= ma; end
        if (mv && ready && mw && wr_beat_off < MB && mws[wr_beat_off[2:0]])
            mem_w <= mwd[wr_beat_off[2:0]*8 +: 8];
    end

    cache #(.ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(64), .MEM_DATA_WIDTH(MEM_W), .LINE_WIDTH(128),
            .L1_SET_COUNT(2), .L2_SET_COUNT(2), .L2_ENABLE(`L2_ON), .MEMORY_BASE_ADDR(32'h0)) dut (
        .clk(clk), .rst_n(1'b1),
        .instr_req_valid(rd_on && ifetch), .instr_req_addr(addr_on ? iaddr : junk_i),
        .data_req_read(rd_on && rd), .data_req_write(wr_on && wr),
        .data_req_addr(addr_on ? daddr : junk_d), .data_req_wdata(wdata), .data_req_wstrb(wstrb),
        .data_resp_rdata(rdata), .instr_resp_data(idata),
        .mem_req_valid(mv), .mem_req_ready(ready), .mem_req_write(mw), .mem_req_addr(ma),
        .mem_req_wdata(mwd), .mem_req_wstrb(mws), .mem_rsp_valid(rsp_v), .mem_rsp_rdata(rsp_data),
        .maint_flush_req(m_flush), .maint_invalidate_req(m_inval),
        .maint_flush_line_req(m_flush_line), .maint_invalidate_line_req(m_inval_line),
        .maint_addr_valid(m_av), .maint_addr(maint_addr), .busy(busy));

    // ---- views into the arrays (two sets each; names come from memory_map)
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.cache_l1_data_inst.cache_set_0.cache_l1_memory_tag_valid_array_inst.mem[0] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.cache_l1_data_inst.cache_set_0.cache_l1_memory_tag_valid_array_inst.mem[1] ;
    (* hierconn *) wire [127:0] \dut.cache_l1_data_inst.cache_set_0.cache_l1_memory_array_inst.mem[0] ;
    (* hierconn *) wire [127:0] \dut.cache_l1_data_inst.cache_set_0.cache_l1_memory_array_inst.mem[1] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.cache_l1_data_inst.cache_set_1.cache_l1_memory_tag_valid_array_inst.mem[0] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.cache_l1_data_inst.cache_set_1.cache_l1_memory_tag_valid_array_inst.mem[1] ;
    (* hierconn *) wire [127:0] \dut.cache_l1_data_inst.cache_set_1.cache_l1_memory_array_inst.mem[0] ;
    (* hierconn *) wire [127:0] \dut.cache_l1_data_inst.cache_set_1.cache_l1_memory_array_inst.mem[1] ;
`ifndef NO_L2
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.g_l2.cache_l2_inst.cache_l2_memory_way_0.cache_l2_memory_tag_valid_array_inst.ram_block[0] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.g_l2.cache_l2_inst.cache_l2_memory_way_0.cache_l2_memory_tag_valid_array_inst.ram_block[1] ;
    (* hierconn *) wire [127:0] \dut.g_l2.cache_l2_inst.cache_l2_memory_way_0.cache_l2_memory_array_inst.ram_block[0] ;
    (* hierconn *) wire [127:0] \dut.g_l2.cache_l2_inst.cache_l2_memory_way_0.cache_l2_memory_array_inst.ram_block[1] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.g_l2.cache_l2_inst.cache_l2_memory_way_1.cache_l2_memory_tag_valid_array_inst.ram_block[0] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.g_l2.cache_l2_inst.cache_l2_memory_way_1.cache_l2_memory_tag_valid_array_inst.ram_block[1] ;
    (* hierconn *) wire [127:0] \dut.g_l2.cache_l2_inst.cache_l2_memory_way_1.cache_l2_memory_array_inst.ram_block[0] ;
    (* hierconn *) wire [127:0] \dut.g_l2.cache_l2_inst.cache_l2_memory_way_1.cache_l2_memory_array_inst.ram_block[1] ;
`endif
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.cache_l1_instr_inst.cache_set_0.cache_l1_memory_tag_valid_array_inst.mem[0] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.cache_l1_instr_inst.cache_set_0.cache_l1_memory_tag_valid_array_inst.mem[1] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.cache_l1_instr_inst.cache_set_1.cache_l1_memory_tag_valid_array_inst.mem[0] ;
    (* hierconn *) wire [ADDR_WIDTH-5:0] \dut.cache_l1_instr_inst.cache_set_1.cache_l1_memory_tag_valid_array_inst.mem[1] ;
    wire i = W[4];                     // set index, both levels
    wire [ADDR_WIDTH-5:0] want = {1'b1, W[ADDR_WIDTH-1:5]};
    wire l1h0 = (i ? \dut.cache_l1_data_inst.cache_set_0.cache_l1_memory_tag_valid_array_inst.mem[1] : \dut.cache_l1_data_inst.cache_set_0.cache_l1_memory_tag_valid_array_inst.mem[0] ) == want;
    wire [127:0] l1d0 = i ? \dut.cache_l1_data_inst.cache_set_0.cache_l1_memory_array_inst.mem[1] : \dut.cache_l1_data_inst.cache_set_0.cache_l1_memory_array_inst.mem[0] ;
    wire [7:0] l1b0 = l1d0[W[3:0]*8 +: 8];
    wire l1h1 = (i ? \dut.cache_l1_data_inst.cache_set_1.cache_l1_memory_tag_valid_array_inst.mem[1] : \dut.cache_l1_data_inst.cache_set_1.cache_l1_memory_tag_valid_array_inst.mem[0] ) == want;
    wire [127:0] l1d1 = i ? \dut.cache_l1_data_inst.cache_set_1.cache_l1_memory_array_inst.mem[1] : \dut.cache_l1_data_inst.cache_set_1.cache_l1_memory_array_inst.mem[0] ;
    wire [7:0] l1b1 = l1d1[W[3:0]*8 +: 8];
`ifndef NO_L2
    wire l2h0 = (i ? \dut.g_l2.cache_l2_inst.cache_l2_memory_way_0.cache_l2_memory_tag_valid_array_inst.ram_block[1] : \dut.g_l2.cache_l2_inst.cache_l2_memory_way_0.cache_l2_memory_tag_valid_array_inst.ram_block[0] ) == want;
    wire [127:0] l2d0 = i ? \dut.g_l2.cache_l2_inst.cache_l2_memory_way_0.cache_l2_memory_array_inst.ram_block[1] : \dut.g_l2.cache_l2_inst.cache_l2_memory_way_0.cache_l2_memory_array_inst.ram_block[0] ;
    wire [7:0] l2b0 = l2d0[W[3:0]*8 +: 8];
    wire l2h1 = (i ? \dut.g_l2.cache_l2_inst.cache_l2_memory_way_1.cache_l2_memory_tag_valid_array_inst.ram_block[1] : \dut.g_l2.cache_l2_inst.cache_l2_memory_way_1.cache_l2_memory_tag_valid_array_inst.ram_block[0] ) == want;
    wire [127:0] l2d1 = i ? \dut.g_l2.cache_l2_inst.cache_l2_memory_way_1.cache_l2_memory_array_inst.ram_block[1] : \dut.g_l2.cache_l2_inst.cache_l2_memory_way_1.cache_l2_memory_array_inst.ram_block[0] ;
    wire [7:0] l2b1 = l2d1[W[3:0]*8 +: 8];
`else
    wire l2h0 = 0, l2h1 = 0;
    wire [7:0] l2b0 = 0, l2b1 = 0;
`endif
    wire ih0 = (i ? \dut.cache_l1_instr_inst.cache_set_0.cache_l1_memory_tag_valid_array_inst.mem[1] : \dut.cache_l1_instr_inst.cache_set_0.cache_l1_memory_tag_valid_array_inst.mem[0] ) == want;
    wire ih1 = (i ? \dut.cache_l1_instr_inst.cache_set_1.cache_l1_memory_tag_valid_array_inst.mem[1] : \dut.cache_l1_instr_inst.cache_set_1.cache_l1_memory_tag_valid_array_inst.mem[0] ) == want;

    wire inv = (mem_w == gold) && !(l1h0 && l1h1) && !(l2h0 && l2h1) &&
               (!l1h0 || l1b0 == gold) && (!l1h1 || l1b1 == gold) &&
               (!l2h0 || l2b0 == gold) && (!l2h1 || l2b1 == gold);

    // ---- control state that must be at rest whenever the cache is idle
    (* hierconn *) wire [3:0] \dut.cache_controller_inst.state_instr ;
    (* hierconn *) wire [4:0] \dut.cache_controller_inst.state_data ;
    (* hierconn *) wire [2:0] \dut.cache_controller_inst.state_main_mem ;
    (* hierconn *) wire [1:0] \dut.cache_controller_inst.state_main_mem_usage ;
    (* hierconn *) wire [1:0] \dut.cache_controller_inst.state_main_mem_write ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.miss_L1_instr ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.miss_L1_data ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.write_through_miss ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.write_through ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.write_L2 ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.L1_instr_write ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.L2_write_p1 ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.L2_write_p2 ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.L2_read_p1 ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.L2_read_p2 ;
    (* hierconn *) wire [15:0] \dut.cache_controller_inst.L2_byte_enable_p1 ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.data_cache_read ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.instr_cache_read ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.main_mem_transfer_instr ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.main_mem_transfer_data ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.transfer_data ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.transfer_instr ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.transfer_data_step1 ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.ram_write_start_data ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.ram_write_start_instr ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.start_write_transfer ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.start_write_transfer2 ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.main_mem_done_step0 ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.main_mem_write_done ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.main_mem_write_step1_done ;
    (* hierconn *) wire [7:0] \dut.cache_controller_inst.main_mem_read_beat_index ;
    (* hierconn *) wire [7:0] \dut.cache_controller_inst.main_mem_write_beat_index ;
    (* hierconn *) wire [7:0] \dut.cache_controller_inst.data_write_beat_index ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.ram_read ;
    (* hierconn *) wire [0:0] \dut.cache_controller_inst.write_served ;
    (* hierconn *) wire \dut.maint_pending ;
    (* hierconn *) wire \dut.maint_invalidate_pulse ;
    (* hierconn *) wire \dut.maint_invalidate_line_pulse ;
    (* hierconn *) wire \dut.mem_rsp_valid_q ;
    (* hierconn *) wire \dut.data_memory_fill_active ;
    (* hierconn *) wire \dut.instr_memory_fill_active ;
    wire rest = {\dut.cache_controller_inst.state_instr , \dut.cache_controller_inst.state_data , \dut.cache_controller_inst.state_main_mem , \dut.cache_controller_inst.state_main_mem_usage ,
                 \dut.cache_controller_inst.state_main_mem_write , \dut.cache_controller_inst.miss_L1_instr , \dut.cache_controller_inst.miss_L1_data , \dut.cache_controller_inst.write_through_miss ,
                 \dut.cache_controller_inst.write_through , \dut.cache_controller_inst.write_L2 , \dut.cache_controller_inst.L1_instr_write , \dut.cache_controller_inst.L2_write_p1 , \dut.cache_controller_inst.L2_write_p2 ,
                 \dut.cache_controller_inst.L2_read_p1 , \dut.cache_controller_inst.L2_read_p2 , \dut.cache_controller_inst.L2_byte_enable_p1 , \dut.cache_controller_inst.data_cache_read , \dut.cache_controller_inst.instr_cache_read ,
                 \dut.cache_controller_inst.main_mem_transfer_instr , \dut.cache_controller_inst.main_mem_transfer_data , \dut.cache_controller_inst.transfer_data , \dut.cache_controller_inst.transfer_instr ,
                 \dut.cache_controller_inst.transfer_data_step1 , \dut.cache_controller_inst.ram_write_start_data , \dut.cache_controller_inst.ram_write_start_instr ,
                 \dut.cache_controller_inst.start_write_transfer , \dut.cache_controller_inst.start_write_transfer2 , \dut.cache_controller_inst.main_mem_done_step0 , \dut.cache_controller_inst.main_mem_write_done ,
                 \dut.cache_controller_inst.main_mem_write_step1_done , \dut.cache_controller_inst.main_mem_read_beat_index , \dut.cache_controller_inst.main_mem_write_beat_index ,
                 \dut.cache_controller_inst.data_write_beat_index , \dut.cache_controller_inst.ram_read , \dut.cache_controller_inst.write_served , \dut.mem_rsp_valid_q ,
                 \dut.data_memory_fill_active , \dut.instr_memory_fill_active } == 0;
    // A line-invalidate pulse may coincide with idle; a pending command may not.
    wire quiet = rest && !\dut.maint_pending && !\dut.maint_invalidate_pulse && !\dut.maint_invalidate_line_pulse ;

    // ---- assumptions
    // At most one maintenance command after the launch: each one makes a held
    // command retry, so an endless stream of them starves it by design.
    // ONE_MAINT also counts one accepted in the launch cycle: with two retries a
    // read+fetch on the slowest memory runs past T_MAX.
    (* hierconn *) wire \dut.maint_accept ;
    reg maint_used = 0; always @(posedge clk) if ((ran || (ONE_MAINT && launch)) && \dut.maint_accept ) maint_used <= 1;
    reg ok_q = 1;
    wire ok = ok_q && (!first || (inv && quiet)) && (!launch || legal) && (style || cmd_ok) &&
              !(maint_used && \dut.maint_accept );
    always @(posedge clk) ok_q <= ok;

    // ---- properties
    // The adapter captures while its command is up, or on a hit that never went
    // busy; the UVM driver samples one cycle after busy falls.
    reg saw_busy = 0; reg [63:0] cap; reg [31:0] icap; reg icold;
    always @(posedge clk) begin
        if (st == LAUNCH) saw_busy <= 0; else if (st == ACTIVE && busy) saw_busy <= 1;
        if (cmd_adapter || (st == ACTIVE && !saw_busy)) begin
            cap <= rdata; icap <= idata;
        end
        if (launch) icold <= !(ih0 || ih1);
    end
    wire [63:0] resp = style ? rdata : cap;
    wire bad_read = (st == GAP1) && rd && (r_off < 8) && (resp[r_off[2:0]*8 +: 8] != gold);
    // L1I is not coherent, so only a fetch that has to leave it is checked. This
    // is what an L1I-only fence.i would rely on.
    wire [ADDR_WIDTH-1:0] i_off = W - iaddr;
    wire [31:0] iresp = style ? idata : icap;
    wire bad_fetch = (st == GAP1) && ifetch && icold && (i_off < 4) && (iresp[i_off[1:0]*8 +: 8] != gold);
    // Control clean-up takes one more cycle, and no master can launch sooner
    // than the cycle after it sampled busy low.
    reg clear_q = 0; always @(posedge clk) clear_q <= (st == IDLE) && !busy;
    wire bad_inv  = !first && (st == IDLE) && !busy && !(inv && (rest || !clear_q));
    wire bad_live = (age == T_MAX) && (st != IDLE);
    // D7's wait: an invalidate may meet a store only in its first write_step0
    // cycle, so the wait is one cycle and cannot be extended by more requests.
    reg [4:0] sd_q = 0; always @(posedge clk) sd_q <= \dut.cache_controller_inst.state_data ;
    wire bad_wait = \dut.maint_invalidate_line_pulse && (sd_q == 13) && (\dut.cache_controller_inst.state_data == 13);
    wire bad = ok && (bad_read || bad_fetch || bad_inv || bad_live || bad_wait);
    // Vacuity check: a command completed with W valid in both levels.
    wire reached = ok && !first && ran && (st == IDLE) && (l2h0 || l2h1 || !`L2_ON) && (l1h0 || l1h1);
    assign fail = VACUITY ? reached : bad;
endmodule
