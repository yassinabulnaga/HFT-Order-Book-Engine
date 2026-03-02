module binary_to_seven_seg (
  input  [3:0] in,
  output logic [6:0] out
);

  assign out[0] = ~((in == 1)  | (in == 4)  | (in == 11) | (in == 13));
  assign out[1] = ~((in == 5)  | (in == 6)  | (in == 11) | (in == 12)
                  | (in == 14) | (in == 15));
  assign out[2] = ~((in == 2)  | (in == 12) | (in == 14) | (in == 15));
  assign out[3] = ~((in == 1)  | (in == 4)  | (in == 7)  | (in == 10)
                  | (in == 15));
  assign out[4] = ~((in == 1)  | (in == 3)  | (in == 4)  | (in == 5)
                  | (in == 7)  | (in == 9));
  assign out[5] = ~((in == 1)  | (in == 2)  | (in == 3)  | (in == 7)
                  | (in == 13));
  assign out[6] = ~((in == 0)  | (in == 1)  | (in == 7)  | (in == 12));

endmodule

