module mkCancelMessage #(
  parameter PRICE_WIDTH = 15,
  parameter ID_WIDTH    = 15,
  parameter QUANT_WIDTH = 7,
  parameter STOCK_WIDTH = 7,
  parameter DATA_WIDTH  = 31
) (
  input  clk_in,
  input  reset_in,
  input  [DATA_WIDTH:0] data_in,
  input  [2:0]          mess_type_in,
  input  enable_in,
  input  valid_in,
  output [2:0]          operation_out,
  output logic [STOCK_WIDTH:0] stock_symbol_out,
  output logic [ID_WIDTH:0]    order_id_out,
  output logic [PRICE_WIDTH:0] price_out,
  output logic [QUANT_WIDTH:0] quantity_out,
  output logic                 ready_out
);

  parameter MESSAGE_TYPE   = 0;
  parameter STOCK_LOCATE   = 2;
  parameter TRACKING_NUMBER= 2;
  parameter TIMESTAMP      = 6;
  parameter ORDER_REF_NUM  = 8;
  parameter SHARES         = 4;
  parameter MATCH_NUMBER   = 8;
  parameter PRINTABLE      = 8;
  parameter PRICE          = 4;
  parameter TOTAL = MESSAGE_TYPE + STOCK_LOCATE + TRACKING_NUMBER + TIMESTAMP
                  + ORDER_REF_NUM + SHARES;

  logic [10:0]          count;
  logic [(TOTAL*8)-1:0] parsed_data = '0;
  logic                 enable_in_reg;
  logic                 ready_out_reg;
  logic [2:0]           mess_type_reg;

  assign operation_out = {1'b0, mess_type_in[0], mess_type_in[1]};

  always_comb begin
    if (~enable_in_reg && enable_in) begin
      ready_out = 1'b0;
    end else begin
      ready_out = ready_out_reg;
    end
  end

  always @(posedge clk_in) begin
    if (reset_in) begin
      count         <= 11'd0;
      enable_in_reg <= 1'b0;
      ready_out_reg <= 1'b0;
      mess_type_reg <= 3'd0;
    end else begin
      enable_in_reg <= enable_in;
      if (~enable_in_reg && enable_in) begin
        count           <= 11'd0;
        ready_out_reg   <= 1'b0;
        price_out       <= '0;
        quantity_out    <= '0;
        order_id_out    <= '0;
        stock_symbol_out<= '0;
        mess_type_reg   <= mess_type_in;
      end else begin
        casez (mess_type_reg)
          3'd2: begin
            if (valid_in && ~ready_out_reg) begin
              count       <= count + 11'd1;
              parsed_data <= {data_in, parsed_data[(TOTAL*8-1):DATA_WIDTH]};
            end
            if (count == MESSAGE_TYPE + STOCK_LOCATE + TRACKING_NUMBER + TIMESTAMP
                        + ORDER_REF_NUM + SHARES - 1
                && ~ready_out_reg) begin
              ready_out_reg <= 1'b1;
              order_id_out  <= parsed_data[(MESSAGE_TYPE + STOCK_LOCATE + TRACKING_NUMBER
                                           + TIMESTAMP)*8 +: ORDER_REF_NUM*8];
              stock_symbol_out <= parsed_data[(MESSAGE_TYPE)*8 +: STOCK_LOCATE*8];
              quantity_out  <= parsed_data[(MESSAGE_TYPE + STOCK_LOCATE + TRACKING_NUMBER
                                           + TIMESTAMP + ORDER_REF_NUM)*8 +: SHARES*8];
            end
          end
          3'd0: begin
            if (valid_in && ~ready_out_reg) begin
              count       <= count + 11'd1;
              parsed_data <= {data_in, parsed_data[(TOTAL*8-1):DATA_WIDTH]};
            end
            if (count == MESSAGE_TYPE + STOCK_LOCATE + TRACKING_NUMBER + TIMESTAMP
                        + ORDER_REF_NUM - 1
                && ~ready_out_reg) begin
              ready_out_reg <= 1'b1;
              order_id_out  <= parsed_data[(MESSAGE_TYPE + STOCK_LOCATE + TRACKING_NUMBER
                                           + TIMESTAMP)*8 +: ORDER_REF_NUM*8];
              stock_symbol_out <= parsed_data[(MESSAGE_TYPE)*8 +: STOCK_LOCATE*8];
            end
          end
          default: begin
            if (count > MESSAGE_TYPE + STOCK_LOCATE + TRACKING_NUMBER + TIMESTAMP
                         + ORDER_REF_NUM + SHARES + MATCH_NUMBER + PRINTABLE + PRICE) begin
              ready_out_reg   <= 1'b1;
              price_out       <= 56;
              quantity_out    <= 980;
              order_id_out    <= 2894;
              stock_symbol_out<= 2983;
            end else begin
              count <= count + 11'd1;
            end
          end
        endcase
      end
    end
  end

endmodule

