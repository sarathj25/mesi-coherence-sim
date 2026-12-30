// A snooping MESI cache-coherence system: N private caches on one shared bus.
//
// Each core has a direct-mapped cache of SETS one-word lines. Every line is in
// one of four MESI states:
//
//   M  Modified   only copy, dirty (memory is stale)
//   E  Exclusive  only copy, clean
//   S  Shared     one of possibly several clean copies
//   I  Invalid    not present
//
// A request that the local cache can finish alone is a hit and takes 1 cycle:
//   read  in M, E or S
//   write in M, or in E (E -> M silently: no one else has a copy)
// Everything else needs the bus, one transaction at a time, round robin:
//   BusRd    read miss          others: M -> S (flush), E -> S, S stays
//   BusRdX   write miss         others: any -> I (M flushes first)
//   BusUpgr  write hit in S     others: S -> I; no data moves
// The requester ends in E after a BusRd nobody else answered, S if someone
// else holds the line, and M after BusRdX or BusUpgr.
//
// Latency of a bus transaction:
//   UPG_LAT                for BusUpgr (address only)
//   C2C_LAT                when another cache holds the line in M and supplies it
//   MEM_LAT                otherwise (data comes from memory)
//   + WB_LAT               if the requester first has to write back a dirty victim
//
// +define+MESI_BUG_UPGRADE injects a classic bug (BusUpgr leaves the other
// sharers valid) to show that the testbench's checks catch it.
//
// All snoop effects are applied in the cycle the transaction completes, so the
// bus serializes every coherence action. That is what makes a single
// "golden" memory a valid reference for the testbench.

module mesi_system #(
    parameter int N       = 4,               // cores / caches
    parameter int SETS    = 8,               // lines per cache
    parameter int ADDR_W  = 6,               // word address bits (64 words of memory)
    parameter int MEM_LAT = 10,
    parameter int C2C_LAT = 5,
    parameter int UPG_LAT = 2,
    parameter int WB_LAT  = 5
) (
    input  logic              clk,
    input  logic              rst_n,
    // one request port per core: hold req_valid until resp_valid pulses
    input  logic              req_valid [N],
    input  logic              req_write [N],
    input  logic [ADDR_W-1:0] req_addr  [N],
    input  logic [31:0]       req_wdata [N],
    output logic              resp_valid[N],
    output logic [31:0]       resp_rdata[N],
    output logic              resp_hit  [N]   // served by the local cache, without the bus
);
    localparam int IDX_W = $clog2(SETS);
    localparam int TAG_W = ADDR_W - IDX_W;

    typedef enum logic [1:0] {I = 2'd0, S = 2'd1, E = 2'd2, M = 2'd3} mesi_t;
    typedef enum logic [1:0] {BUS_RD, BUS_RDX, BUS_UPGR} bus_t;

    // ---------------------------------------------------------- cache arrays
    mesi_t             state [N][SETS];
    logic [TAG_W-1:0]  tag   [N][SETS];
    logic [31:0]       data  [N][SETS];
    logic [31:0]       mem   [1 << ADDR_W];

    // ------------------------------------------------------ per-core requests
    logic              busy  [N];            // request accepted, waiting for the bus
    logic              q_write [N];
    logic [ADDR_W-1:0] q_addr  [N];
    logic [31:0]       q_wdata [N];

    // ------------------------------------------------------------------- bus
    logic              bus_busy;
    int                bus_core;
    bus_t              bus_kind;
    int                bus_cnt;
    int                rr_next;               // round-robin pointer

    // statistics, read by the testbench
    int cnt_busrd, cnt_busrdx, cnt_busupgr, cnt_c2c, cnt_mem_fill, cnt_writeback, cnt_invalidations;

    function automatic logic [IDX_W-1:0] idx_of(logic [ADDR_W-1:0] a);
        return a[IDX_W-1:0];
    endfunction
    function automatic logic [TAG_W-1:0] tag_of(logic [ADDR_W-1:0] a);
        return a[ADDR_W-1:IDX_W];
    endfunction
    function automatic logic holds(int c, logic [ADDR_W-1:0] a);
        return state[c][idx_of(a)] != I && tag[c][idx_of(a)] == tag_of(a);
    endfunction

    // A transaction completes this cycle when its countdown has reached zero.
    logic completing;
    assign completing = bus_busy && bus_cnt == 0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int c = 0; c < N; c++) begin
                busy[c] <= 1'b0;
                resp_valid[c] <= 1'b0;
                resp_hit[c] <= 1'b0;
                resp_rdata[c] <= '0;
                for (int s = 0; s < SETS; s++) begin
                    state[c][s] <= I;
                    tag[c][s] <= '0;
                    data[c][s] <= '0;
                end
            end
            for (int a = 0; a < (1 << ADDR_W); a++) mem[a] <= '0;
            bus_busy <= 1'b0;
            bus_core <= 0;
            bus_kind <= BUS_RD;
            bus_cnt <= 0;
            rr_next <= 0;
            {cnt_busrd, cnt_busrdx, cnt_busupgr, cnt_c2c, cnt_mem_fill, cnt_writeback, cnt_invalidations} <= '0;
        end else begin
            for (int c = 0; c < N; c++) resp_valid[c] <= 1'b0;

            // ---------------------------------------------- 1. local hits and new misses
            for (int c = 0; c < N; c++) begin
                if (req_valid[c] && !busy[c] && !resp_valid[c]) begin
                    automatic logic [ADDR_W-1:0] a = req_addr[c];
                    automatic logic [IDX_W-1:0] ix = idx_of(a);
                    automatic logic hit = holds(c, a);
                    // Hold off a local access to the set the bus is updating this
                    // cycle, so the two cannot overwrite each other.
                    automatic logic conflict = completing && idx_of(q_addr[bus_core]) == ix;
                    if (conflict) begin
                        // try again next cycle
                    end else if (!req_write[c] && hit) begin
                        resp_valid[c] <= 1'b1;
                        resp_hit[c]   <= 1'b1;
                        resp_rdata[c] <= data[c][ix];
                    end else if (req_write[c] && hit && (state[c][ix] == M || state[c][ix] == E)) begin
                        state[c][ix]  <= M;           // E -> M needs no bus: nobody else has it
                        data[c][ix]   <= req_wdata[c];
                        resp_valid[c] <= 1'b1;
                        resp_hit[c]   <= 1'b1;
                        resp_rdata[c] <= req_wdata[c];
                    end else begin
                        busy[c]    <= 1'b1;           // needs the bus
                        q_write[c] <= req_write[c];
                        q_addr[c]  <= a;
                        q_wdata[c] <= req_wdata[c];
                    end
                end
            end

            // ---------------------------------------------- 2. grant the bus
            if (!bus_busy) begin
                for (int k = 0; k < N; k++) begin
                    automatic int c = (rr_next + k) % N;
                    if (busy[c]) begin
                        automatic logic [ADDR_W-1:0] a = q_addr[c];
                        automatic logic [IDX_W-1:0] ix = idx_of(a);
                        automatic logic owner_m = 1'b0;
                        automatic int lat;
                        for (int o = 0; o < N; o++)
                            if (o != c && holds(o, a) && state[o][ix] == M) owner_m = 1'b1;
                        // The kind is chosen now, from the current state: a line
                        // that was S when the request arrived may have been
                        // invalidated since, turning an upgrade into a BusRdX.
                        if (q_write[c] && holds(c, a) && state[c][ix] == S) begin
                            bus_kind <= BUS_UPGR;
                            lat = UPG_LAT;
                        end else begin
                            bus_kind <= q_write[c] ? BUS_RDX : BUS_RD;
                            lat = owner_m ? C2C_LAT : MEM_LAT;
                            if (state[c][ix] == M && tag[c][ix] != tag_of(a)) lat += WB_LAT;
                        end
                        bus_busy <= 1'b1;
                        bus_core <= c;
                        bus_cnt  <= lat - 1;
                        rr_next  <= (c + 1) % N;
                        break;
                    end
                end
            end else if (bus_cnt != 0) begin
                bus_cnt <= bus_cnt - 1;
            end

            // ---------------------------------------------- 3. complete the transaction
            if (completing) begin
                automatic int c = bus_core;
                automatic logic [ADDR_W-1:0] a = q_addr[c];
                automatic logic [IDX_W-1:0] ix = idx_of(a);
                automatic logic [31:0] line = mem[a];
                automatic logic others = 1'b0;
                automatic int invalidated = 0;
                // dirty victim of a different address goes back to memory first
                if (bus_kind != BUS_UPGR && state[c][ix] == M && tag[c][ix] != tag_of(a)) begin
                    mem[{tag[c][ix], ix}] <= data[c][ix];
                    cnt_writeback <= cnt_writeback + 1;
                end
                // snoop every other cache
                for (int o = 0; o < N; o++) begin
                    if (o != c && holds(o, a)) begin
                        others = 1'b1;
                        if (state[o][ix] == M) begin
                            line = data[o][ix];          // owner supplies the newest data
                            mem[a] <= data[o][ix];       // and memory is brought up to date
                        end
                        if (bus_kind == BUS_RD) begin
                            state[o][ix] <= S;
`ifdef MESI_BUG_UPGRADE
                        end else if (bus_kind == BUS_UPGR) begin
                            // injected bug: an upgrade forgets to invalidate the other sharers
`endif
                        end else begin
                            state[o][ix] <= I;
                            invalidated++;
                        end
                    end
                end
                cnt_invalidations <= cnt_invalidations + invalidated;
                // requester
                case (bus_kind)
                    BUS_RD: begin
                        state[c][ix] <= others ? S : E;
                        tag[c][ix]   <= tag_of(a);
                        data[c][ix]  <= line;
                        resp_rdata[c] <= line;
                        cnt_busrd <= cnt_busrd + 1;
                    end
                    BUS_RDX: begin
                        state[c][ix] <= M;
                        tag[c][ix]   <= tag_of(a);
                        data[c][ix]  <= q_wdata[c];
                        resp_rdata[c] <= q_wdata[c];
                        cnt_busrdx <= cnt_busrdx + 1;
                    end
                    BUS_UPGR: begin
                        state[c][ix] <= M;
                        data[c][ix]  <= q_wdata[c];
                        resp_rdata[c] <= q_wdata[c];
                        cnt_busupgr <= cnt_busupgr + 1;
                    end
                    default: ;
                endcase
                resp_valid[c] <= 1'b1;
                resp_hit[c]   <= 1'b0;
                busy[c]       <= 1'b0;
                bus_busy      <= 1'b0;
            end
            if (completing && bus_kind != BUS_UPGR) begin
                automatic logic m_owner = 1'b0;
                for (int o = 0; o < N; o++)
                    if (o != bus_core && holds(o, q_addr[bus_core]) && state[o][idx_of(q_addr[bus_core])] == M)
                        m_owner = 1'b1;
                if (m_owner) cnt_c2c <= cnt_c2c + 1;
                else         cnt_mem_fill <= cnt_mem_fill + 1;
            end
        end
    end
endmodule
