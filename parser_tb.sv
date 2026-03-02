// ============================================================================
// itch_parser_tb.sv — Testbench for unified ITCH parser
// ============================================================================
//
// Streams a MoldUDP64 packet containing 4 messages:
//   1) Add Order ('A')    — verify all fields
//   2) Cancel ('X')       — verify order_id, quantity
//   3) Unknown ('Z')      — verify skip, msg_valid_op=0
//   4) Delete ('D')       — verify order_id
//
// Expects 4 msg_done pulses with correct field values.
// ============================================================================

`timescale 1ns / 1ps

module itch_parser_tb;

    logic        clk;
    logic        rst_n;
    logic [7:0]  data_in;
    logic        data_valid;
    logic        pkt_sop;
    logic        pkt_eop;

    logic        msg_done;
    msg_op_t     msg_op;
    logic [63:0] msg_order_id;
    logic        msg_side;
    logic [31:0] msg_quantity;
    logic [63:0] msg_stock;
    logic [31:0] msg_price;
    logic [63:0] msg_new_order_id;
    logic        msg_valid_op;

    itch_parser #(.MOLD_HEADER_PRESENT(1)) dut (.*);

    // Clock: 10ns period
    initial clk = 0;
    always #5 clk = ~clk;

    // ========================================================================
    // Packet builder
    // ========================================================================
    localparam MAX_PKT = 256;
    logic [7:0] pkt_bytes [0:MAX_PKT-1];
    int         pkt_len;

    task automatic append_byte(input logic [7:0] b);
        pkt_bytes[pkt_len] = b;
        pkt_len = pkt_len + 1;
    endtask

    task automatic append_be16(input logic [15:0] val);
        append_byte(val[15:8]);
        append_byte(val[7:0]);
    endtask

    task automatic append_be32(input logic [31:0] val);
        append_byte(val[31:24]);
        append_byte(val[23:16]);
        append_byte(val[15:8]);
        append_byte(val[7:0]);
    endtask

    task automatic append_be48(input logic [47:0] val);
        append_byte(val[47:40]);
        append_byte(val[39:32]);
        append_byte(val[31:24]);
        append_byte(val[23:16]);
        append_byte(val[15:8]);
        append_byte(val[7:0]);
    endtask

    task automatic append_be64(input logic [63:0] val);
        append_byte(val[63:56]);
        append_byte(val[55:48]);
        append_byte(val[47:40]);
        append_byte(val[39:32]);
        append_byte(val[31:24]);
        append_byte(val[23:16]);
        append_byte(val[15:8]);
        append_byte(val[7:0]);
    endtask

    // ========================================================================
    // Expected values
    // ========================================================================
    localparam [63:0] ADD_ORDER_REF = 64'h0000000000001234;
    localparam [31:0] ADD_SHARES    = 32'h00000064;       // 100
    localparam [63:0] ADD_STOCK     = 64'h4141504C20202020; // "AAPL    "
    localparam [31:0] ADD_PRICE     = 32'h000186A0;        // $10.0000

    localparam [63:0] CXL_ORDER_REF = 64'h0000000000001234;
    localparam [31:0] CXL_SHARES    = 32'h00000032;       // 50

    localparam [63:0] DEL_ORDER_REF = 64'h0000000000005678;

    // ========================================================================
    // Build packet
    // ========================================================================
    task automatic build_packet();
        pkt_len = 0;

        // MoldUDP64 header: Session(10) + Seq(8) + MsgCount(2)
        begin : mold_hdr
            integer i;
            for (i = 0; i < 10; i = i + 1) append_byte(8'hAA); // session
            for (i = 0; i <  8; i = i + 1) append_byte(8'h00); // seq num
        end
        append_be16(16'd4); // 4 messages

        // --- Msg 1: Add Order ('A'), len=36 ---
        append_be16(16'd36);
        append_byte(8'h41);                     // 'A'
        append_be16(16'h0001);                  // locate
        append_be16(16'h0002);                  // tracking
        append_be48(48'h000000000003);          // timestamp
        append_be64(ADD_ORDER_REF);             // order_ref
        append_byte(8'h42);                     // side 'B'
        append_be32(ADD_SHARES);                // shares
        append_be64(ADD_STOCK);                 // stock
        append_be32(ADD_PRICE);                 // price

        // --- Msg 2: Cancel ('X'), len=23 ---
        append_be16(16'd23);
        append_byte(8'h58);                     // 'X'
        append_be16(16'h0001);
        append_be16(16'h0002);
        append_be48(48'h000000000004);
        append_be64(CXL_ORDER_REF);
        append_be32(CXL_SHARES);

        // --- Msg 3: Unknown ('Z'), len=10 ---
        append_be16(16'd10);
        append_byte(8'h5A);                     // 'Z'
        begin : unk_body
            integer i;
            for (i = 0; i < 9; i = i + 1) append_byte(8'hFF);
        end

        // --- Msg 4: Delete ('D'), len=19 ---
        append_be16(16'd19);
        append_byte(8'h44);                     // 'D'
        append_be16(16'h0001);
        append_be16(16'h0002);
        append_be48(48'h000000000005);
        append_be64(DEL_ORDER_REF);
    endtask

    // ========================================================================
    // Stream packet
    // ========================================================================
    task automatic stream_packet();
        integer i;
        for (i = 0; i < pkt_len; i = i + 1) begin
            @(posedge clk);
            data_in    <= pkt_bytes[i];
            data_valid <= 1'b1;
            pkt_sop    <= (i == 0) ? 1'b1 : 1'b0;
            pkt_eop    <= (i == pkt_len - 1) ? 1'b1 : 1'b0;
        end
        @(posedge clk);
        data_valid <= 1'b0;
        pkt_sop    <= 1'b0;
        pkt_eop    <= 1'b0;
    endtask

    // ========================================================================
    // Checker
    // ========================================================================
    int msg_num;
    int errors;

    task automatic check_outputs();
        msg_num = 0;
        errors  = 0;
        while (msg_num < 4) begin
            @(posedge clk);
            if (msg_done) begin
                msg_num = msg_num + 1;
                $display("[%0t] MSG #%0d: op=%0d valid=%0b id=%016h qty=%08h price=%08h stock=%016h side=%0b",
                         $time, msg_num, msg_op, msg_valid_op, msg_order_id,
                         msg_quantity, msg_price, msg_stock, msg_side);
                case (msg_num)
                    1: begin
                        if (msg_op       !== OP_ADD_ORDER)  begin $display("  ERR: op");    errors = errors+1; end
                        if (msg_valid_op !== 1'b1)          begin $display("  ERR: valid"); errors = errors+1; end
                        if (msg_order_id !== ADD_ORDER_REF) begin $display("  ERR: id");    errors = errors+1; end
                        if (msg_side     !== 1'b0)          begin $display("  ERR: side");  errors = errors+1; end
                        if (msg_quantity !== ADD_SHARES)     begin $display("  ERR: qty");   errors = errors+1; end
                        if (msg_stock    !== ADD_STOCK)      begin $display("  ERR: stock"); errors = errors+1; end
                        if (msg_price    !== ADD_PRICE)      begin $display("  ERR: price"); errors = errors+1; end
                    end
                    2: begin
                        if (msg_op       !== OP_CANCEL)     begin $display("  ERR: op");    errors = errors+1; end
                        if (msg_order_id !== CXL_ORDER_REF) begin $display("  ERR: id");    errors = errors+1; end
                        if (msg_quantity !== CXL_SHARES)     begin $display("  ERR: qty");   errors = errors+1; end
                    end
                    3: begin
                        if (msg_op       !== OP_NOP)        begin $display("  ERR: op");    errors = errors+1; end
                        if (msg_valid_op !== 1'b0)          begin $display("  ERR: valid"); errors = errors+1; end
                    end
                    4: begin
                        if (msg_op       !== OP_DELETE)      begin $display("  ERR: op");    errors = errors+1; end
                        if (msg_order_id !== DEL_ORDER_REF) begin $display("  ERR: id");    errors = errors+1; end
                    end
                endcase
            end
        end
    endtask

    // ========================================================================
    // Main
    // ========================================================================
    initial begin
        $dumpfile("itch_parser_tb.vcd");
        $dumpvars(0, itch_parser_tb);

        rst_n      = 1'b0;
        data_in    = 8'h00;
        data_valid = 1'b0;
        pkt_sop    = 1'b0;
        pkt_eop    = 1'b0;
        errors     = 0;

        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        build_packet();
        $display("=== Packet: %0d bytes, 4 messages ===", pkt_len);

        fork
            stream_packet();
            check_outputs();
        join

        repeat (10) @(posedge clk);
        if (errors == 0)
            $display("=== PASS: %0d messages, 0 errors ===", msg_num);
        else
            $display("=== FAIL: %0d errors ===", errors);
        $finish;
    end

    initial begin
        #200000;
        $display("=== TIMEOUT ===");
        $finish;
    end

endmodule