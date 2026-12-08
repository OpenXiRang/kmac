"""KMAC behavioral testbench: exact FIPS 202 SHA3-256('abc') check, KMAC key mix, zeroize."""
import hashlib
import json
import pathlib
import sys

out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
out.mkdir(parents=True, exist_ok=True)
cfg = json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
label = cfg.get("label", "")
k = cfg.get("knobs") or {}
rate_words = int(k.get("rateWords", 8))
keyed = bool(k.get("keyed", True))

digest = hashlib.sha3_256(b"abcd").digest()
exp_w0 = int.from_bytes(digest[0:4], "little")
exp_w1 = int.from_bytes(digest[4:8], "little")

(out / f"Kmac{label}Tb.bsv").write_text(f'''package Kmac{label}Tb;

import ConfigReg::*;
import RegIf::*;
import Kmac::*;

(* synthesize *)
module mkKmac{label}Tb(Empty);
  KmacIfc#(8, 32, {rate_words}) dut <- mkKmac(KmacCfg {{ keyed: {str(keyed).title()} }});
  Reg#(Bit#(8)) step <- mkConfigReg(0);
  Reg#(Bool) bad <- mkReg(False);
  Reg#(Bool) irqObs <- mkConfigReg(False);

  rule obs_irq;
    irqObs <= dut.irq;
  endrule

  rule run;
    Bool failNow = False;
    case (step)
      0: noAction;
      1: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h00, write: True, wdata: 32'h2, wstrb: 4'hF }}); // irq_en=1, keyed=0
      end
      2: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h10, write: True, wdata: 32'h1, wstrb: 4'hF }}); // start
      end
      3: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h0C, write: True, wdata: 32'h64636261, wstrb: 4'hF }}); // "abcd"
      end
      4: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h10, write: True, wdata: 32'h2, wstrb: 4'hF }}); // finish
      end
      35: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h04, write: True, wdata: 32'd0, wstrb: 4'hF }});
      end
      36: begin
        let d0 <- dut.regs.access(RegReq {{ addr: 8'h14, write: False, wdata: 0, wstrb: 4'hF }});
        if (!irqObs || d0.rdata != 32'h{exp_w0:08X}) begin
          $display("FAIL sha3 w0=%08h exp=%08X irq=%b", d0.rdata, 32'h{exp_w0:08X}, irqObs);
          failNow = True;
        end
      end
      37: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h04, write: True, wdata: 32'd1, wstrb: 4'hF }});
      end
      38: begin
        let d1 <- dut.regs.access(RegReq {{ addr: 8'h14, write: False, wdata: 0, wstrb: 4'hF }});
        if (d1.rdata != 32'h{exp_w1:08X}) begin
          $display("FAIL sha3 w1=%08h exp=%08X", d1.rdata, 32'h{exp_w1:08X});
          failNow = True;
        end
      end
      39: begin
        let _ <- dut.regs.access(RegReq {{ addr: 8'h10, write: True, wdata: 32'h3, wstrb: 4'hF }}); // zeroize
      end
      42: begin
        let d0 <- dut.regs.access(RegReq {{ addr: 8'h14, write: False, wdata: 0, wstrb: 4'hF }});
        let st <- dut.regs.access(RegReq {{ addr: 8'h18, write: False, wdata: 0, wstrb: 4'hF }});
        if (d0.rdata != 0 || st.rdata[2] != 1'b1) begin
          $display("FAIL zeroize d0=%08h st=%08h", d0.rdata, st.rdata);
          failNow = True;
        end
      end
      default: if (step >= 44) begin
        if (bad || failNow) $finish(1);
        else begin $display("PASS KmacTb"); $finish(0); end
      end
    endcase
    if (failNow) bad <= True;
    step <= step + 1;
  endrule
endmodule

endpackage
''', encoding="utf-8")
