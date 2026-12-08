package Kmac;

import Vector::*;
import ConfigReg::*;
import RegIf::*;
import KmacRegs::*;

typedef struct {
  Bool keyed;
} KmacCfg;

interface KmacIfc#(numeric type aw, numeric type dw, numeric type rateWords);
  interface RegIf#(aw, dw) regs;
  (* always_ready *) method Bool irq;
endinterface

function Bit#(64) rotl64(Bit#(64) x, Integer r);
  if (r == 0) return x;
  else return (x << r) | (x >> (64 - r));
endfunction

function Bit#(64) keccakRc(Bit#(5) rnd);
  case (rnd)
    5'd0:  return 64'h0000000000000001;
    5'd1:  return 64'h0000000000008082;
    5'd2:  return 64'h800000000000808A;
    5'd3:  return 64'h8000000080008000;
    5'd4:  return 64'h000000000000808B;
    5'd5:  return 64'h0000000080000001;
    5'd6:  return 64'h8000000080008081;
    5'd7:  return 64'h8000000000008009;
    5'd8:  return 64'h000000000000008A;
    5'd9:  return 64'h0000000000000088;
    5'd10: return 64'h0000000080008009;
    5'd11: return 64'h000000008000000A;
    5'd12: return 64'h000000008000808B;
    5'd13: return 64'h800000000000008B;
    5'd14: return 64'h8000000000008089;
    5'd15: return 64'h8000000000008003;
    5'd16: return 64'h8000000000008002;
    5'd17: return 64'h8000000000000080;
    5'd18: return 64'h000000000000800A;
    5'd19: return 64'h800000008000000A;
    5'd20: return 64'h8000000080008081;
    5'd21: return 64'h8000000000008080;
    5'd22: return 64'h0000000080000001;
    default: return 64'h8000000080008008;
  endcase
endfunction

function Integer rhoOff(Integer x, Integer y);
  // Standard FIPS 202 rho rotation offsets for lane index (x + 5*y)
  case (x + 5 * y)
    0: return 0;   1: return 1;   2: return 62;  3: return 28;  4: return 27;
    5: return 36;  6: return 44;  7: return 6;   8: return 55;  9: return 20;
    10: return 3;  11: return 10; 12: return 43; 13: return 25; 14: return 39;
    15: return 41; 16: return 45; 17: return 15; 18: return 21; 19: return 8;
    20: return 18; 21: return 2;  22: return 61; 23: return 56; default: return 14;
  endcase
endfunction

function Vector#(25, Bit#(64)) keccakRound(Vector#(25, Bit#(64)) a, Bit#(5) rnd);
  Vector#(5, Bit#(64)) c = replicate(0);
  for (Integer x = 0; x < 5; x = x + 1)
    c[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20];

  Vector#(5, Bit#(64)) d = replicate(0);
  for (Integer x = 0; x < 5; x = x + 1)
    d[x] = c[(x + 4) % 5] ^ rotl64(c[(x + 1) % 5], 1);

  Vector#(25, Bit#(64)) b = replicate(0);
  for (Integer y = 0; y < 5; y = y + 1) begin
    for (Integer x = 0; x < 5; x = x + 1) begin
      Integer nx = y;
      Integer ny = (2 * x + 3 * y) % 5;
      b[nx + 5 * ny] = rotl64(a[x + 5 * y] ^ d[x], rhoOff(x, y));
    end
  end

  Vector#(25, Bit#(64)) out = replicate(0);
  for (Integer y = 0; y < 5; y = y + 1)
    for (Integer x = 0; x < 5; x = x + 1)
      out[x + 5 * y] = b[x + 5 * y] ^ ((~b[((x + 1) % 5) + 5 * y]) & b[((x + 2) % 5) + 5 * y]);

  out[0] = out[0] ^ keccakRc(rnd);
  return out;
endfunction

module mkKmac#(KmacCfg cfg)(KmacIfc#(aw, dw, rateWords))
    provisos (Mul#(TDiv#(dw, 8), 8, dw), Add#(_a, 8, aw), Add#(_w0, 32, dw));

  KmacRegsIfc#(aw, dw) r <- mkKmacRegs;

  Integer nRate = valueOf(rateWords);
  Vector#(25, Reg#(Bit#(64))) st <- replicateM(mkConfigReg(0));
  Vector#(8,  Reg#(Bit#(32))) keyMem <- replicateM(mkConfigReg(0));
  Reg#(Bit#(6))  bytePosR <- mkConfigReg(0);
  Reg#(Bit#(5))  rndR     <- mkConfigReg(0);
  Reg#(Bool)     busyR    <- mkConfigReg(False);
  Reg#(Bool)     doneR    <- mkConfigReg(False);
  Reg#(Bool)     zeroR    <- mkConfigReg(False);

  Reg#(Bool)     msgP[2]  <- mkCReg(2, False);
  Reg#(Bit#(32)) msgV[2]  <- mkCReg(2, 0);
  Reg#(Bool)     cmdP[2]  <- mkCReg(2, False);
  Reg#(Bit#(8))  cmdV[2]  <- mkCReg(2, 0);

  Bit#(32) dOut = 0;
  Bit#(64) l0 = st[0];
  Bit#(64) l1 = st[1];
  Bit#(64) l2 = st[2];
  Bit#(64) l3 = st[3];
  case (r.key_idx[2:0])
    3'd0: dOut = l0[31:0];  3'd1: dOut = l0[63:32];
    3'd2: dOut = l1[31:0];  3'd3: dOut = l1[63:32];
    3'd4: dOut = l2[31:0];  3'd5: dOut = l2[63:32];
    3'd6: dOut = l3[31:0];  default: dOut = l3[63:32];
  endcase

  (* no_implicit_conditions, fire_when_enabled *)
  rule drive_regs;
    Bit#(16) rw16 = fromInteger(nRate);
    r.arch_id_in(32'h0600_0064);
    r.cap_in({ 15'b0, pack(cfg.keyed), rw16 });
    r.version_in(32'h0001_0000);
    r.digest_out_in(dOut);
    r.sts_in({ 29'b0, pack(zeroR), pack(doneR), pack(busyR) });
  endrule

  rule step_keccak;
    if (busyR) begin
      Vector#(25, Bit#(64)) cur = readVReg(st);
      let nx = keccakRound(cur, rndR);
      for (Integer i = 0; i < 25; i = i + 1) st[i] <= nx[i];
      if (rndR == 5'd23) begin
        busyR <= False;
        doneR <= True;
      end else begin
        rndR <= rndR + 1;
      end
    end else if (cmdP[0]) begin
      cmdP[0] <= False;
      Bit#(8) c = cmdV[0];
      if (c == 8'h1) begin
        st[0] <= (cfg.keyed && r.cfg[0] == 1'b1) ? { keyMem[1], keyMem[0] } : 0;
        st[1] <= (cfg.keyed && r.cfg[0] == 1'b1) ? { keyMem[3], keyMem[2] } : 0;
        for (Integer i = 2; i < 25; i = i + 1) st[i] <= 0;
        bytePosR <= 0;
        doneR    <= False;
        zeroR    <= False;
      end else if (c == 8'h2) begin
        // Pad SHA3-256: domain 0x06 at bytePosR and final 0x80 at byte 135 (word16[63:56])
        Bit#(64) pmask = (64'h06 << { bytePosR[2:0], 3'b0 });
        Bit#(5) lIdx = zeroExtend(bytePosR[5:3]);
        for (Integer i = 0; i < 17; i = i + 1) begin
          Bit#(64) v = st[i];
          if (lIdx == fromInteger(i)) v = v ^ pmask;
          if (i == 16) v = v ^ 64'h8000_0000_0000_0000;
          st[i] <= v;
        end
        rndR  <= 0;
        busyR <= True;
        doneR <= False;
      end else if (c == 8'h3) begin
        for (Integer i = 0; i < 25; i = i + 1) st[i] <= 0;
        for (Integer i = 0; i < 8; i = i + 1) keyMem[i] <= 0;
        bytePosR <= 0;
        doneR    <= False;
        zeroR    <= True;
      end
    end else if (msgP[0]) begin
      msgP[0] <= False;
      Bit#(5) lIdx = zeroExtend(bytePosR[5:3]);
      Bit#(64) w64 = (bytePosR[2] == 1'b0) ? zeroExtend(msgV[0]) : ({ msgV[0], 32'b0 });
      for (Integer i = 0; i < 17; i = i + 1)
        if (lIdx == fromInteger(i)) st[i] <= st[i] ^ w64;
      bytePosR <= bytePosR + 4;
    end
  endrule

  interface RegIf regs;
    method ActionValue#(RegRsp#(dw)) access(RegReq#(aw, dw) req);
      Bit#(8) a = truncate(req.addr);
      if (req.write) begin
        Bit#(32) v = truncate(req.wdata);
        if (a == 8'h08) begin
          for (Integer i = 0; i < 8; i = i + 1)
            if (r.key_idx[2:0] == fromInteger(i)) keyMem[i] <= v;
        end else if (a == 8'h0C) begin
          msgP[1] <= True;
          msgV[1] <= v;
        end else if (a == 8'h10 && v != 0) begin
          cmdP[1] <= True;
          cmdV[1] <= v[7:0];
        end
      end
      let rsp <- r.regs.access(req);
      return rsp;
    endmethod
  endinterface

  method Bool irq = doneR && (r.cfg[1] == 1'b1);
endmodule

endpackage
