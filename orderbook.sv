// ============================================================================
// order_book.sv — Single-stock order book with hash-based O(1) lookup
// ============================================================================
//
// Architecture:
//   1) Order Hash Table (BRAM): order_id → {price, quantity, side, valid}
//      - Open-addressed hash with linear probing
//      - O(1) amortized lookup for cancel/delete/execute
//      - O(1) add (hash + write)
//
//   2) Price Level Registers: price_index → aggregate_quantity
//      - Separate arrays for bid and ask sides
//      - When quantity hits 0, price level is empty
//
//   3) Best Price Tracker: tournament-style comparator tree
//      - Bid side: tracks MAX occupied price
//      - Ask side: tracks MIN occupied price
//      - Updates in O(log2(NUM_PRICE_LEVELS)) clocked stages
//
// Interface: start/busy handshake (compatible with reference design).
// One operation at a time. Busy goes high after start, low when done.
//
// Parameters:
//   ORDER_TABLE_DEPTH: number of hash table slots (power of 2)
//   NUM_PRICE_LEVELS:  number of distinct price levels (power of 2)
//   PRICE_WIDTH:       bits for price field
//   QUANTITY_WIDTH:    bits for quantity field
//   ORDER_ID_WIDTH:    bits for order ID
//
// ============================================================================

module order_book #(
    parameter ORDER_TABLE_DEPTH = 1024,  // hash table slots (power of 2)
    parameter NUM_PRICE_LEVELS  = 64,    // distinct price levels (power of 2)
    parameter PRICE_WIDTH       = 32,
    parameter QUANTITY_WIDTH    = 32,
    parameter ORDER_ID_WIDTH    = 64
)(
    input  logic                        clk,
    input  logic                        rst_n,

    // --- Command interface (start/busy handshake) ---
    input  logic                        cmd_start,      // pulse to begin operation
    input  logic [2:0]                  cmd_op,         // operation (use OP_* encoding)
    input  logic [ORDER_ID_WIDTH-1:0]   cmd_order_id,
    input  logic [PRICE_WIDTH-1:0]      cmd_price,
    input  logic [QUANTITY_WIDTH-1:0]   cmd_quantity,
    input  logic                        cmd_side,       // 0=bid(buy), 1=ask(sell)
    output logic                        busy,

    // --- Market data outputs ---
    output logic [PRICE_WIDTH-1:0]      best_bid,
    output logic                        best_bid_valid,
    output logic [PRICE_WIDTH-1:0]      best_ask,
    output logic                        best_ask_valid,
    output logic [QUANTITY_WIDTH-1:0]   bid_quantity_at_best,
    output logic [QUANTITY_WIDTH-1:0]   ask_quantity_at_best
);

    // ========================================================================
    // Operation Encoding (matches parser OP_* values)
    // ========================================================================
    localparam OP_ADD     = 3'd1;
    localparam OP_CANCEL  = 3'd3;  // reduce quantity
    localparam OP_DELETE  = 3'd4;  // remove entire order
    localparam OP_REPLACE = 3'd5;
    localparam OP_EXECUTE = 3'd6;  // reduce quantity (like cancel)

    // ========================================================================
    // Derived Parameters
    // ========================================================================
    localparam ADDR_WIDTH = $clog2(ORDER_TABLE_DEPTH);
    localparam PRICE_IDX_WIDTH = $clog2(NUM_PRICE_LEVELS);
    localparam TREE_LEVELS = $clog2(NUM_PRICE_LEVELS); // depth of comparator tree

    // ========================================================================
    // Order Table Entry
    // ========================================================================
    // Stored in BRAM. Each slot holds one order or is empty.
    typedef struct packed {
        logic                        valid;
        logic                        side;       // 0=bid, 1=ask
        logic [ORDER_ID_WIDTH-1:0]   order_id;
        logic [PRICE_WIDTH-1:0]      price;
        logic [QUANTITY_WIDTH-1:0]   quantity;
    } order_entry_t;

    localparam ENTRY_WIDTH = $bits(order_entry_t);

    // ========================================================================
    // Hash Function
    // ========================================================================
    // Simple multiplicative hash: take middle bits of (order_id * GOLDEN).
    // Good distribution for sequential IDs.
    function automatic [ADDR_WIDTH-1:0] hash_fn(input [ORDER_ID_WIDTH-1:0] id);
        logic [ORDER_ID_WIDTH-1:0] h;
        h = id * 64'h9E3779B97F4A7C15; // Knuth's golden ratio constant
        return h[ADDR_WIDTH+15 -: ADDR_WIDTH]; // take middle bits
    endfunction

    // ========================================================================
    // Price Mapper
    // ========================================================================
    // Maps a raw ITCH price to a price level index [0..NUM_PRICE_LEVELS-1].
    // Simple approach: take lower bits. In production you'd subtract a base
    // price and divide by tick size. Parameterize later.
    function automatic [PRICE_IDX_WIDTH-1:0] price_to_idx(input [PRICE_WIDTH-1:0] p);
        return p[PRICE_IDX_WIDTH-1:0];
    endfunction

    // ========================================================================
    // Order Table BRAM (dual-port: port A = read, port B = write)
    // ========================================================================
    // Using inferred BRAM. Synthesis tools will map this automatically.
    (* ram_style = "block" *)
    logic [ENTRY_WIDTH-1:0] order_table [0:ORDER_TABLE_DEPTH-1];

    // Port signals
    logic [ADDR_WIDTH-1:0]  ot_rd_addr, ot_wr_addr;
    logic [ENTRY_WIDTH-1:0] ot_rd_data, ot_wr_data;
    logic                   ot_wr_en;

    // BRAM read (1-cycle latency)
    always_ff @(posedge clk) begin
        ot_rd_data <= order_table[ot_rd_addr];
    end

    // BRAM write
    always_ff @(posedge clk) begin
        if (ot_wr_en)
            order_table[ot_wr_addr] <= ot_wr_data;
    end

    // ========================================================================
    // Price Level Quantity Registers
    // ========================================================================
    logic [QUANTITY_WIDTH-1:0] bid_qty [0:NUM_PRICE_LEVELS-1];
    logic [QUANTITY_WIDTH-1:0] ask_qty [0:NUM_PRICE_LEVELS-1];

    // Non-empty flags (1 = this price level has orders)
    logic [NUM_PRICE_LEVELS-1:0] bid_active;
    logic [NUM_PRICE_LEVELS-1:0] ask_active;

    // ========================================================================
    // Best Price Tournament Tree
    // ========================================================================
    // Bid: find MAX index among bid_active bits
    // Ask: find MIN index among ask_active bits
    //
    // We implement this combinationally for NUM_PRICE_LEVELS ≤ 64.
    // For larger sizes, pipeline it.

    // --- Best bid (highest active index) ---
    logic [PRICE_IDX_WIDTH-1:0] best_bid_idx;
    logic                       any_bid_active;

    always_comb begin
        best_bid_idx  = '0;
        any_bid_active = 1'b0;
        for (int i = 0; i < NUM_PRICE_LEVELS; i++) begin
            if (bid_active[i]) begin
                best_bid_idx  = i[PRICE_IDX_WIDTH-1:0];
                any_bid_active = 1'b1;
            end
        end
    end

    // --- Best ask (lowest active index) ---
    logic [PRICE_IDX_WIDTH-1:0] best_ask_idx;
    logic                       any_ask_active;

    always_comb begin
        best_ask_idx  = '0;
        any_ask_active = 1'b0;
        for (int i = NUM_PRICE_LEVELS - 1; i >= 0; i--) begin
            if (ask_active[i]) begin
                best_ask_idx  = i[PRICE_IDX_WIDTH-1:0];
                any_ask_active = 1'b1;
            end
        end
    end

    // ========================================================================
    // Output best prices
    // ========================================================================
    // Store a reverse mapping: index → price. Updated on ADD.
    logic [PRICE_WIDTH-1:0] idx_to_price [0:NUM_PRICE_LEVELS-1];

    always_comb begin
        best_bid       = idx_to_price[best_bid_idx];
        best_bid_valid = any_bid_active;
        best_ask       = idx_to_price[best_ask_idx];
        best_ask_valid = any_ask_active;
        bid_quantity_at_best = bid_qty[best_bid_idx];
        ask_quantity_at_best = ask_qty[best_ask_idx];
    end

    // ========================================================================
    // FSM
    // ========================================================================
    typedef enum logic [3:0] {
        S_IDLE,
        S_HASH,           // compute hash, issue BRAM read
        S_PROBE_WAIT,     // wait 1 cycle for BRAM read latency
        S_PROBE_CHECK,    // check if slot matches / empty / collision
        S_ADD_WRITE,      // write new entry to hash table
        S_ADD_UPDATE_PL,  // update price level registers
        S_FIND_WAIT,      // BRAM read wait during cancel/delete/execute
        S_FIND_CHECK,     // check slot for cancel/delete/execute
        S_MODIFY_WRITE,   // write modified/cleared entry back
        S_MODIFY_PL,      // update price level after modify
        S_DONE
    } state_t;

    state_t state;

    // Latched command
    logic [2:0]                  op_reg;
    logic [ORDER_ID_WIDTH-1:0]   id_reg;
    logic [PRICE_WIDTH-1:0]      price_reg;
    logic [QUANTITY_WIDTH-1:0]   qty_reg;
    logic                        side_reg;

    // Probe state
    logic [ADDR_WIDTH-1:0]      probe_addr;
    logic [7:0]                 probe_count; // collision counter (limit search)
    localparam MAX_PROBE = 16;               // max linear probe depth

    // Decoded read entry
    order_entry_t               rd_entry;
    assign rd_entry = ot_rd_data;

    // Price level update signals
    logic [PRICE_IDX_WIDTH-1:0] pl_idx;       // which price level to update
    logic                       pl_side;      // which side
    logic signed [QUANTITY_WIDTH:0] pl_delta; // signed quantity change

    // ========================================================================
    // FSM Logic
    // ========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state       <= S_IDLE;
            busy        <= 1'b0;
            ot_wr_en    <= 1'b0;
            ot_rd_addr  <= '0;
            ot_wr_addr  <= '0;
            ot_wr_data  <= '0;
            probe_addr  <= '0;
            probe_count <= '0;
            op_reg      <= '0;
            id_reg      <= '0;
            price_reg   <= '0;
            qty_reg     <= '0;
            side_reg    <= 1'b0;
            pl_idx      <= '0;
            pl_side     <= 1'b0;
            pl_delta    <= '0;

            for (int i = 0; i < NUM_PRICE_LEVELS; i++) begin
                bid_qty[i]      <= '0;
                ask_qty[i]      <= '0;
                idx_to_price[i] <= '0;
            end
            bid_active <= '0;
            ask_active <= '0;
        end else begin
            ot_wr_en <= 1'b0; // default: no write

            case (state)

                // ============================================================
                S_IDLE: begin
                    if (cmd_start && !busy) begin
                        busy      <= 1'b1;
                        op_reg    <= cmd_op;
                        id_reg    <= cmd_order_id;
                        price_reg <= cmd_price;
                        qty_reg   <= cmd_quantity;
                        side_reg  <= cmd_side;
                        state     <= S_HASH;
                    end
                end

                // ============================================================
                // Compute hash, start BRAM read
                // ============================================================
                S_HASH: begin
                    probe_addr  <= hash_fn(id_reg);
                    ot_rd_addr  <= hash_fn(id_reg);
                    probe_count <= '0;

                    if (op_reg == OP_ADD)
                        state <= S_PROBE_WAIT;
                    else
                        state <= S_FIND_WAIT;
                end

                // ============================================================
                // ADD path: probe for empty slot
                // ============================================================
                S_PROBE_WAIT: begin
                    // 1-cycle BRAM read latency
                    state <= S_PROBE_CHECK;
                end

                S_PROBE_CHECK: begin
                    if (!rd_entry.valid) begin
                        // Empty slot found — write the new entry
                        state <= S_ADD_WRITE;
                    end else if (rd_entry.order_id == id_reg) begin
                        // Duplicate order_id — overwrite (shouldn't happen in
                        // clean data, but handle gracefully)
                        state <= S_ADD_WRITE;
                    end else if (probe_count >= MAX_PROBE) begin
                        // Table full / too many collisions — drop order
                        state <= S_DONE;
                    end else begin
                        // Collision — linear probe next slot
                        probe_addr  <= probe_addr + 1;
                        ot_rd_addr  <= probe_addr + 1;
                        probe_count <= probe_count + 8'd1;
                        state       <= S_PROBE_WAIT;
                    end
                end

                S_ADD_WRITE: begin
                    ot_wr_en   <= 1'b1;
                    ot_wr_addr <= probe_addr;
                    ot_wr_data <= {1'b1, side_reg, id_reg, price_reg, qty_reg};
                    pl_idx     <= price_to_idx(price_reg);
                    pl_side    <= side_reg;
                    state      <= S_ADD_UPDATE_PL;
                end

                S_ADD_UPDATE_PL: begin
                    // Update price level quantity and active flags
                    if (!pl_side) begin
                        bid_qty[pl_idx]      <= bid_qty[pl_idx] + qty_reg;
                        bid_active[pl_idx]   <= 1'b1;
                    end else begin
                        ask_qty[pl_idx]      <= ask_qty[pl_idx] + qty_reg;
                        ask_active[pl_idx]   <= 1'b1;
                    end
                    idx_to_price[pl_idx] <= price_reg;
                    state <= S_DONE;
                end

                // ============================================================
                // CANCEL / DELETE / EXECUTE path: find order by probing
                // ============================================================
                S_FIND_WAIT: begin
                    state <= S_FIND_CHECK;
                end

                S_FIND_CHECK: begin
                    if (rd_entry.valid && rd_entry.order_id == id_reg) begin
                        // Found the order
                        pl_idx  <= price_to_idx(rd_entry.price);
                        pl_side <= rd_entry.side;
                        state   <= S_MODIFY_WRITE;
                    end else if (!rd_entry.valid || probe_count >= MAX_PROBE) begin
                        // Order not found — no-op
                        state <= S_DONE;
                    end else begin
                        // Linear probe
                        probe_addr  <= probe_addr + 1;
                        ot_rd_addr  <= probe_addr + 1;
                        probe_count <= probe_count + 8'd1;
                        state       <= S_FIND_WAIT;
                    end
                end

                S_MODIFY_WRITE: begin
                    ot_wr_addr <= probe_addr;
                    ot_wr_en   <= 1'b1;

                    if (op_reg == OP_DELETE) begin
                        // Clear the slot
                        ot_wr_data <= '0;
                        pl_delta   <= -{{1'b0}, rd_entry.quantity};
                    end else if (op_reg == OP_CANCEL || op_reg == OP_EXECUTE) begin
                        // Reduce quantity
                        if (qty_reg >= rd_entry.quantity) begin
                            // Fully consumed — delete
                            ot_wr_data <= '0;
                            pl_delta   <= -{{1'b0}, rd_entry.quantity};
                        end else begin
                            // Partial reduce
                            ot_wr_data <= {1'b1, rd_entry.side, rd_entry.order_id,
                                           rd_entry.price,
                                           rd_entry.quantity - qty_reg};
                            pl_delta   <= -{{1'b0}, qty_reg};
                        end
                    end else if (op_reg == OP_REPLACE) begin
                        // Remove old order entirely, will add new one after
                        ot_wr_data <= '0;
                        pl_delta   <= -{{1'b0}, rd_entry.quantity};
                    end else begin
                        ot_wr_data <= ot_rd_data; // no change (shouldn't reach here)
                        pl_delta   <= '0;
                    end

                    state <= S_MODIFY_PL;
                end

                S_MODIFY_PL: begin
                    // Apply quantity delta to price level
                    if (!pl_side) begin
                        if (bid_qty[pl_idx] <= QUANTITY_WIDTH'(-pl_delta)) begin
                            bid_qty[pl_idx]    <= '0;
                            bid_active[pl_idx] <= 1'b0;
                        end else begin
                            bid_qty[pl_idx] <= QUANTITY_WIDTH'(
                                $signed({1'b0, bid_qty[pl_idx]}) + pl_delta
                            );
                        end
                    end else begin
                        if (ask_qty[pl_idx] <= QUANTITY_WIDTH'(-pl_delta)) begin
                            ask_qty[pl_idx]    <= '0;
                            ask_active[pl_idx] <= 1'b0;
                        end else begin
                            ask_qty[pl_idx] <= QUANTITY_WIDTH'(
                                $signed({1'b0, ask_qty[pl_idx]}) + pl_delta
                            );
                        end
                    end

                    // For REPLACE: after removing old, add the new order.
                    // Re-enter the ADD path with the new price/qty from cmd.
                    if (op_reg == OP_REPLACE) begin
                        // Overwrite op_reg so the ADD path runs once
                        op_reg <= OP_ADD;
                        state  <= S_HASH;
                    end else begin
                        state <= S_DONE;
                    end
                end

                // ============================================================
                S_DONE: begin
                    busy  <= 1'b0;
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;

            endcase
        end
    end

    // ========================================================================
    // Initialize BRAM to zeros (for simulation; synthesis ignores this)
    // ========================================================================
    initial begin
        for (int i = 0; i < ORDER_TABLE_DEPTH; i++)
            order_table[i] = '0;
    end

endmodule