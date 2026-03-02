// ============================================================================
// itch_parser.sv — Unified single-pipeline ITCH message parser
// ============================================================================
//
// MoldUDP64 framing:
//   Session(10) + Sequence(8) + MsgCount(2),
//   then MsgCount × { msg_len(2) + msg_body(msg_len) }
//
// Single shift register + counter. No sub-modules.
// Supports: Add, Add+Attrib, Cancel, Delete, Replace, Execute, Execute+Price.
// Unknown types: skip by length, emit OP_NOP with msg_valid_op=0.
//
// Shift register convention (LOCKED):
//   Left-shift: sr <= {sr[SR_BITS-9:0], data_in}
//   New byte enters at bit [7:0]. After collecting N body bytes:
//     byte[k] sits at sr[ (N-1-k)*8 +: 8 ]
//   Field at byte_offset B, width W bytes, for body of N bytes:
//     sr[ (N-1-B)*8+7  -:  W*8 ]
//   Positions are per-message-type (N varies), computed as localparams.
//
// No bit reversals. MSB-first wire → MSB-first internal → MSB-first output.
//
// ============================================================================

typedef enum logic [2:0] {
    OP_NOP          = 3'd0,
    OP_ADD_ORDER    = 3'd1,   // 'A' 0x41
    OP_ADD_ORDER_AP = 3'd2,   // 'F' 0x46
    OP_CANCEL       = 3'd3,   // 'X' 0x58
    OP_DELETE       = 3'd4,   // 'D' 0x44
    OP_REPLACE      = 3'd5,   // 'U' 0x55
    OP_EXECUTE      = 3'd6,   // 'E' 0x45
    OP_EXECUTE_P    = 3'd7    // 'C' 0x43
} msg_op_t;

module itch_parser #(
    parameter MOLD_HEADER_PRESENT = 1
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic [7:0]  data_in,
    input  logic        data_valid,
    input  logic        pkt_sop,
    input  logic        pkt_eop,
    output logic        msg_done,
    output msg_op_t     msg_op,
    output logic [63:0] msg_order_id,
    output logic        msg_side,       // 0=buy 1=sell
    output logic [31:0] msg_quantity,
    output logic [63:0] msg_stock,
    output logic [31:0] msg_price,
    output logic [63:0] msg_new_order_id,
    output logic        msg_valid_op
);

    // ========================================================================
    // Shift Register Sizing
    // ========================================================================
    localparam SR_BYTES = 40;
    localparam SR_BITS  = SR_BYTES * 8; // 320

    localparam MOLD_SKIP_BYTES = 18;

    // ========================================================================
    // ITCH Field Byte Lengths
    // ========================================================================
    localparam F_LOCATE     = 2;
    localparam F_TRACKING   = 2;
    localparam F_TIMESTAMP  = 6;
    localparam F_ORDER_REF  = 8;
    localparam F_SIDE       = 1;
    localparam F_SHARES     = 4;
    localparam F_STOCK      = 8;
    localparam F_PRICE      = 4;
    localparam F_ATTRIB     = 4;
    localparam F_NEW_REF    = 8;
    localparam F_MATCH      = 8;
    localparam F_PRINTABLE  = 1;

    // ========================================================================
    // Body Lengths (bytes AFTER the 1-byte message type)
    // ========================================================================
    localparam N_ADD    = 2+2+6+8+1+4+8+4;       // 35
    localparam N_ADDAP  = N_ADD + F_ATTRIB;       // 39
    localparam N_CXL    = 2+2+6+8+4;             // 22
    localparam N_DEL    = 2+2+6+8;               // 18
    localparam N_RPL    = 2+2+6+8+8+4+4;         // 34
    localparam N_EXE    = 2+2+6+8+4+8;           // 30
    localparam N_EXEP   = N_EXE + 1 + 4;         // 35

    // ========================================================================
    // Per-type field MSB positions
    // ========================================================================
    // For body of N bytes, field at byte_offset B, width W:
    //   MSB = (N-1-B)*8 + 7
    //   slice = sr[MSB -: W*8]
    //
    // Common header: locate@0, tracking@2, timestamp@4, order_ref@10

    // --- Add Order (N=35) ---
    localparam ADD_MSB_REF    = (N_ADD-1-10)*8 + 7;  // 199
    localparam ADD_MSB_SIDE   = (N_ADD-1-18)*8 + 7;  // 135
    localparam ADD_MSB_SHARES = (N_ADD-1-19)*8 + 7;  // 127
    localparam ADD_MSB_STOCK  = (N_ADD-1-23)*8 + 7;  // 95
    localparam ADD_MSB_PRICE  = (N_ADD-1-31)*8 + 7;  // 31

    // --- Add+Attrib (N=39): same field offsets, different N ---
    localparam ADDAP_MSB_REF    = (N_ADDAP-1-10)*8 + 7; // 231
    localparam ADDAP_MSB_SIDE   = (N_ADDAP-1-18)*8 + 7; // 167
    localparam ADDAP_MSB_SHARES = (N_ADDAP-1-19)*8 + 7; // 159
    localparam ADDAP_MSB_STOCK  = (N_ADDAP-1-23)*8 + 7; // 127
    localparam ADDAP_MSB_PRICE  = (N_ADDAP-1-31)*8 + 7; // 63

    // --- Cancel (N=22) ---
    localparam CXL_MSB_REF    = (N_CXL-1-10)*8 + 7; // 95
    localparam CXL_MSB_SHARES = (N_CXL-1-18)*8 + 7; // 31

    // --- Delete (N=18) ---
    localparam DEL_MSB_REF    = (N_DEL-1-10)*8 + 7;  // 63

    // --- Replace (N=34) ---
    localparam RPL_MSB_REF     = (N_RPL-1-10)*8 + 7; // 191
    localparam RPL_MSB_NEW_REF = (N_RPL-1-18)*8 + 7; // 127
    localparam RPL_MSB_SHARES  = (N_RPL-1-26)*8 + 7; // 63
    localparam RPL_MSB_PRICE   = (N_RPL-1-30)*8 + 7; // 31

    // --- Execute (N=30) ---
    localparam EXE_MSB_REF    = (N_EXE-1-10)*8 + 7;  // 159
    localparam EXE_MSB_SHARES = (N_EXE-1-18)*8 + 7;  // 95

    // --- Execute+Price (N=35) ---
    localparam EXEP_MSB_REF    = (N_EXEP-1-10)*8 + 7; // 199
    localparam EXEP_MSB_SHARES = (N_EXEP-1-18)*8 + 7; // 135
    localparam EXEP_MSB_PRICE  = (N_EXEP-1-31)*8 + 7; // 31

    // ========================================================================
    // FSM States
    // ========================================================================
    typedef enum logic [3:0] {
        S_IDLE,
        S_MOLD_SKIP,
        S_MOLD_CNT_HI,
        S_MOLD_CNT_LO,
        S_GET_LEN_HI,
        S_GET_LEN_LO,
        S_MSG_TYPE,
        S_COLLECT,
        S_EMIT
    } state_t;

    // ========================================================================
    // Registers
    // ========================================================================
    state_t             state;
    logic [SR_BITS-1:0] shift_reg;
    logic [15:0]        msg_len_reg;
    logic [15:0]        msg_count;
    logic [7:0]         byte_cnt;
    logic [7:0]         skip_cnt;
    logic [7:0]         msg_type_reg;
    msg_op_t            op_reg;
    logic               known_reg;

    // ========================================================================
    // Combinational: message type decode (used in S_MSG_TYPE)
    // ========================================================================
    msg_op_t        op_decoded;
    logic [7:0]     body_len_decoded;
    logic           is_known_decoded;

    always_comb begin
        is_known_decoded = 1'b1;
        case (data_in) //this will flag for diff letters but its ok since we only check it at S_MSG_TYPE
            8'h41: begin op_decoded = OP_ADD_ORDER;    body_len_decoded = N_ADD[7:0];   end
            8'h46: begin op_decoded = OP_ADD_ORDER_AP; body_len_decoded = N_ADDAP[7:0]; end
            8'h58: begin op_decoded = OP_CANCEL;       body_len_decoded = N_CXL[7:0];   end
            8'h44: begin op_decoded = OP_DELETE;        body_len_decoded = N_DEL[7:0];   end
            8'h55: begin op_decoded = OP_REPLACE;       body_len_decoded = N_RPL[7:0];   end
            8'h45: begin op_decoded = OP_EXECUTE;       body_len_decoded = N_EXE[7:0];   end
            8'h43: begin op_decoded = OP_EXECUTE_P;     body_len_decoded = N_EXEP[7:0];  end
            default: begin
                op_decoded       = OP_NOP;
                body_len_decoded = msg_len_reg[7:0] - 8'd1; // skip entire body -- dont recognize the msg type
                is_known_decoded = 1'b0;
            end
        endcase
    end

    // ========================================================================
    // Main FSM
    // ========================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state            <= S_IDLE;
            shift_reg        <= '0;
            msg_len_reg      <= '0;
            msg_count        <= '0;
            byte_cnt         <= '0;
            skip_cnt         <= '0;
            msg_type_reg     <= '0;
            op_reg           <= OP_NOP;
            known_reg        <= 1'b0;
            msg_done         <= 1'b0;
            msg_op           <= OP_NOP;
            msg_order_id     <= '0;
            msg_side         <= 1'b0;
            msg_quantity     <= '0;
            msg_stock        <= '0;
            msg_price        <= '0;
            msg_new_order_id <= '0;
            msg_valid_op     <= 1'b0;
        end else begin
            msg_done <= 1'b0; // default: clear pulse

            case (state)

                S_IDLE: begin
                    if (data_valid && pkt_sop) begin
                        if (MOLD_HEADER_PRESENT) begin
                            skip_cnt <= 8'd1;
                            state    <= S_MOLD_SKIP;
                        end else begin
                            msg_len_reg[15:8] <= data_in;
                            state             <= S_GET_LEN_LO;
                        end
                    end
                end

                // Skip Session(10) + Seq(8) = 18 bytes. Byte 0 consumed in IDLE.
                S_MOLD_SKIP: begin
                    if (data_valid) begin
                        if (skip_cnt == MOLD_SKIP_BYTES[7:0] - 8'd1) // 18-1
                            state <= S_MOLD_CNT_HI;
                        else
                            skip_cnt <= skip_cnt + 8'd1;
                    end
                end

                S_MOLD_CNT_HI: begin
                    if (data_valid) begin
                        msg_count[15:8] <= data_in;
                        state           <= S_MOLD_CNT_LO;
                    end
                end

                S_MOLD_CNT_LO: begin
                    if (data_valid) begin
                        msg_count[7:0] <= data_in;
                        if ({msg_count[15:8], data_in} == 16'd0) //if empty packet idle
                            state <= S_IDLE;
                        else
                            state <= S_GET_LEN_HI;
                    end
                end

                S_GET_LEN_HI: begin
                    if (data_valid) begin
                        msg_len_reg[15:8] <= data_in;
                        state             <= S_GET_LEN_LO;
                    end
                end

                S_GET_LEN_LO: begin
                    if (data_valid) begin
                        msg_len_reg[7:0] <= data_in;
                        state            <= S_MSG_TYPE;
                    end
                end

                S_MSG_TYPE: begin
                    if (data_valid) begin
                        msg_type_reg <= data_in; //ITCH Type Byte 
                        op_reg       <= op_decoded; // What does this correspond to in our decoder
                        known_reg    <= is_known_decoded; //does this correspond to supported message types
                        if (body_len_decoded == 8'd0) begin
                            state <= S_EMIT; //empty message nothing to collect
                        end else begin
                            byte_cnt  <= body_len_decoded - 8'd1; //how many bytes remain after?
                            shift_reg <= '0;
                            state     <= S_COLLECT;
                        end
                    end
                end

                // Left-shift: new byte at LSB, first byte migrates to MSB side.
                S_COLLECT: begin
                    if (data_valid) begin
                        shift_reg <= {shift_reg[SR_BITS-9:0], data_in}; //shift [311:0] left and add new data next
                        if (byte_cnt == 8'd0)
                            state <= S_EMIT;
                        else
                            byte_cnt <= byte_cnt - 8'd1;
                    end
                end

                // Extract fields, pulse msg_done, loop or idle.
                S_EMIT: begin
                    msg_done     <= 1'b1;
                    msg_op       <= op_reg;
                    msg_valid_op <= known_reg;

                    case (op_reg)
                        OP_ADD_ORDER: begin
                            msg_order_id <= shift_reg[ADD_MSB_REF    -: F_ORDER_REF*8];
                            msg_new_order_id <= '0;
                            msg_side     <= (shift_reg[ADD_MSB_SIDE  -: F_SIDE*8] != 8'h42);
                            msg_quantity <= shift_reg[ADD_MSB_SHARES -: F_SHARES*8];
                            msg_stock    <= shift_reg[ADD_MSB_STOCK  -: F_STOCK*8];
                            msg_price    <= shift_reg[ADD_MSB_PRICE  -: F_PRICE*8];
                        end

                        OP_ADD_ORDER_AP: begin
                            msg_order_id <= shift_reg[ADDAP_MSB_REF    -: F_ORDER_REF*8];
                            msg_new_order_id <= '0;
                            msg_side     <= (shift_reg[ADDAP_MSB_SIDE  -: F_SIDE*8] != 8'h42);
                            msg_quantity <= shift_reg[ADDAP_MSB_SHARES -: F_SHARES*8];
                            msg_stock    <= shift_reg[ADDAP_MSB_STOCK  -: F_STOCK*8];
                            msg_price    <= shift_reg[ADDAP_MSB_PRICE  -: F_PRICE*8];
                        end

                        OP_CANCEL: begin
                            msg_order_id <= shift_reg[CXL_MSB_REF    -: F_ORDER_REF*8];
                            msg_new_order_id <= '0;
                            msg_quantity <= shift_reg[CXL_MSB_SHARES -: F_SHARES*8];
                            msg_side     <= 1'b0;
                            msg_stock    <= '0;
                            msg_price    <= '0;
                        end

                        OP_DELETE: begin
                            msg_order_id <= shift_reg[DEL_MSB_REF -: F_ORDER_REF*8];
                            msg_new_order_id <= '0;
                            msg_side     <= 1'b0;
                            msg_quantity <= '0;
                            msg_stock    <= '0;
                            msg_price    <= '0;
                        end

                        OP_REPLACE: begin
                            msg_order_id     <= shift_reg[RPL_MSB_REF     -: F_ORDER_REF*8];
                            msg_new_order_id <= shift_reg[RPL_MSB_NEW_REF -: F_NEW_REF*8];
                            msg_quantity     <= shift_reg[RPL_MSB_SHARES  -: F_SHARES*8];
                            msg_price        <= shift_reg[RPL_MSB_PRICE   -: F_PRICE*8];
                            msg_side         <= 1'b0;
                            msg_stock        <= '0;
                        end

                        OP_EXECUTE: begin
                            msg_order_id <= shift_reg[EXE_MSB_REF    -: F_ORDER_REF*8];
                            msg_new_order_id <= '0;
                            msg_quantity <= shift_reg[EXE_MSB_SHARES -: F_SHARES*8];
                            msg_side     <= 1'b0;
                            msg_stock    <= '0;
                            msg_price    <= '0;
                        end

                        OP_EXECUTE_P: begin
                            msg_order_id <= shift_reg[EXEP_MSB_REF    -: F_ORDER_REF*8];
                            msg_new_order_id <= '0;
                            msg_quantity <= shift_reg[EXEP_MSB_SHARES -: F_SHARES*8];
                            msg_price    <= shift_reg[EXEP_MSB_PRICE  -: F_PRICE*8];
                            msg_side     <= 1'b0;
                            msg_stock    <= '0;
                        end

                        default: begin // OP_NOP
                            msg_order_id <= '0;
                            msg_new_order_id <= '0;
                            msg_side     <= 1'b0;
                            msg_quantity <= '0;
                            msg_stock    <= '0;
                            msg_price    <= '0;
                        end
                    endcase

                    msg_count <= msg_count - 16'd1;
                    if (msg_count > 16'd1)
                        state <= S_GET_LEN_HI;
                    else
                        state <= S_IDLE;
                end

                default: state <= S_IDLE;

            endcase

            // Safety: pkt_eop mid-parse → abort to IDLE
if (data_valid && pkt_eop && state != S_EMIT && state != S_IDLE) begin
    if (!(state == S_COLLECT && byte_cnt == 8'd0)) begin
        state    <= S_IDLE;
        msg_done <= 1'b0;
    end
end
        end
    end

endmodule