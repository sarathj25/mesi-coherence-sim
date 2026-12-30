// Testbench for mesi_system: random traffic, coherence checks, statistics.
//
// Every core issues random reads and writes. Three kinds of check run on
// every cycle or every response:
//
//   1. Data value: a read must return the last value written to that address
//      by anyone. A "golden" memory is updated at the moment each write is
//      performed; since the bus serializes every coherence action, it is the
//      exact reference.
//   2. Single writer, multiple readers: for each address, either one cache
//      holds it in M or E and every other cache has it Invalid, or any number
//      hold it in S.
//   3. Memory is current when no cache holds the line dirty: if no cache is in
//      M for an address, memory equals the golden value.
//
// Workloads (+WORKLOAD=<name>):
//   private      each core works on its own 8 words: no coherence traffic at all
//   shared_read  all cores read one shared 8-word table (2% writes): lines settle in S
//   contended    all cores read and write the same 4 words: lines ping-pong
//   mixed        60% private, 30% a shared table, 10% the hot words
//
// Other plusargs: +REQS=<requests per core> +SEED=<n>

`timescale 1ns/1ps

module tb_mesi;
    localparam int N = 4, SETS = 8, ADDR_W = 6;
    localparam int WORDS = 1 << ADDR_W;
    localparam int IDX_W = $clog2(SETS);

    logic clk = 0, rst_n = 0;
    logic              req_valid [N];
    logic              req_write [N];
    logic [ADDR_W-1:0] req_addr  [N];
    logic [31:0]       req_wdata [N];
    logic              resp_valid[N];
    logic [31:0]       resp_rdata[N];
    logic              resp_hit  [N];

    mesi_system #(.N(N), .SETS(SETS), .ADDR_W(ADDR_W)) dut (.*);

    always #5 clk = ~clk;

    string workload = "mixed";
    int unsigned reqs = 2000, seed = 1;
    initial begin
        void'($value$plusargs("WORKLOAD=%s", workload));
        void'($value$plusargs("REQS=%d", reqs));
        void'($value$plusargs("SEED=%d", seed));
        void'($urandom(seed));
    end

    // ------------------------------------------------------------ golden memory
    logic [31:0] golden [WORDS];
    initial for (int a = 0; a < WORDS; a++) golden[a] = '0;

    // ------------------------------------------------------------- statistics
    int issued [N], done [N], hits [N], misses [N];
    longint miss_cycles [N];
    int start_cycle [N];
    int cycle = 0, errors = 0;
    always @(posedge clk) cycle++;

    function automatic logic [ADDR_W-1:0] pick_addr(int c);
        int r = $urandom_range(99);
        case (workload)
            "private":     return ADDR_W'(c * 16 + $urandom_range(7));               // 8 own words: fits the cache
            "shared_read": return ADDR_W'($urandom_range(7));                        // one shared 8-word table
            "contended":   return ADDR_W'($urandom_range(3));                        // 4 hot words
            default:       return (r < 60) ? ADDR_W'(c * 16 + $urandom_range(7))     // mixed
                                 : (r < 90) ? ADDR_W'(8 + $urandom_range(7))
                                 :            ADDR_W'($urandom_range(3));
        endcase
    endfunction

    function automatic logic pick_write();
        case (workload)
            "shared_read": return $urandom_range(99) < 2;     // almost all reads
            "contended":   return $urandom_range(99) < 50;
            default:       return $urandom_range(99) < 30;
        endcase
    endfunction

    // ------------------------------------------------------------------ cores
    for (genvar c = 0; c < N; c++) begin : g_core
        initial begin
            req_valid[c] = 0;
            req_write[c] = 0;
            req_addr[c]  = '0;
            req_wdata[c] = '0;
            issued[c] = 0; done[c] = 0; hits[c] = 0; misses[c] = 0; miss_cycles[c] = 0;
            wait (rst_n);
            while (issued[c] < reqs) begin
                @(negedge clk);
                req_valid[c] <= 1;
                req_write[c] <= pick_write();
                req_addr[c]  <= pick_addr(c);
                req_wdata[c] <= {8'(c), 24'($urandom)};       // tag data with the writer's id
                start_cycle[c] = cycle + 1;
                issued[c]++;
                @(posedge clk iff resp_valid[c]);
                req_valid[c] <= 0;
                repeat ($urandom_range(2)) @(posedge clk);      // think time
            end
        end

        // Check each response against the golden memory at the moment it is performed.
        always @(posedge clk) if (resp_valid[c]) begin
            done[c]++;
            if (resp_hit[c]) hits[c]++;
            else begin
                misses[c]++;
                miss_cycles[c] += cycle - start_cycle[c];
            end
            if (req_write[c]) begin
                golden[req_addr[c]] = req_wdata[c];
            end else if (resp_rdata[c] !== golden[req_addr[c]]) begin
                $error("core %0d read addr %0d: got 0x%08h, expected 0x%08h", c, req_addr[c], resp_rdata[c], golden[req_addr[c]]);
                errors++;
            end
        end
    end

    // -------------------------------------------------- coherence invariants
    int swmr_violations = 0, stale_memory = 0;
    always @(negedge clk) if (rst_n) begin
        for (int a = 0; a < WORDS; a++) begin
            int ix, owners, sharers;
            logic dirty;
            ix = a % SETS;
            owners = 0; sharers = 0; dirty = 0;
            for (int c = 0; c < N; c++) begin
                if (dut.state[c][ix] != 0 && dut.tag[c][ix] == a / SETS) begin
                    if (dut.state[c][ix] == 3 || dut.state[c][ix] == 2) owners++;   // M or E
                    else sharers++;                                                  // S
                    if (dut.state[c][ix] == 3) dirty = 1;
                end
            end
            if (owners > 1 || (owners == 1 && sharers > 0)) begin
                if (swmr_violations < 5) $error("SWMR violated at addr %0d: %0d owners, %0d sharers", a, owners, sharers);
                swmr_violations++;
            end
            if (!dirty && dut.mem[a] !== golden[a]) begin
                // allow the cycle in which a write hit has been performed in the
                // golden model but not yet clocked into the cache arrays
                if (stale_memory < 5 && !dut.completing) $error("memory stale at addr %0d", a);
                if (!dut.completing) stale_memory++;
            end
        end
    end

    // ------------------------------------------------------------------ report
    initial begin
        int tot_req, tot_hit, tot_miss;
        longint tot_mc;
        repeat (3) @(posedge clk);
        rst_n = 1;
        for (int c = 0; c < N; c++) wait (done[c] >= reqs);
        repeat (2) @(posedge clk);
        tot_req = 0; tot_hit = 0; tot_miss = 0; tot_mc = 0;
        for (int c = 0; c < N; c++) begin
            tot_req += done[c]; tot_hit += hits[c]; tot_miss += misses[c]; tot_mc += miss_cycles[c];
        end
        $display("------------------------------------------------------------------");
        $display("MESI, %0d cores, %0d-line caches, workload: %s, %0d requests per core", N, SETS, workload, reqs);
        $display("  requests           : %0d", tot_req);
        $display("  hit rate           : %0.1f%%", 100.0 * tot_hit / tot_req);
        $display("  miss rate          : %0.1f%%", 100.0 * tot_miss / tot_req);
        $display("  avg miss penalty   : %0.1f cycles (hit = 1 cycle)", (tot_miss > 0) ? 1.0 * tot_mc / tot_miss : 0.0);
        $display("  bus BusRd/BusRdX/BusUpgr : %0d / %0d / %0d", dut.cnt_busrd, dut.cnt_busrdx, dut.cnt_busupgr);
        $display("  fills from memory / from an M cache : %0d / %0d", dut.cnt_mem_fill, dut.cnt_c2c);
        $display("  invalidations      : %0d", dut.cnt_invalidations);
        $display("  dirty writebacks   : %0d", dut.cnt_writeback);
        $display("  total cycles       : %0d", cycle);
        $display("  read mismatches    : %0d", errors);
        $display("  SWMR violations    : %0d", swmr_violations);
        $display("  stale-memory checks failed : %0d", stale_memory);
        $display("RESULT: %s", (errors == 0 && swmr_violations == 0 && stale_memory == 0) ? "PASS" : "FAIL");
        $finish;
    end

    initial begin
        #20ms;
        $display("RESULT: FAIL (timeout)");
        $finish;
    end
endmodule
