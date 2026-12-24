"""mmfree_cpu: pure-PyTorch CPU stand-ins for matmulfreellm's GPU kernels.

Import this after `mmfreelm` (mmfree-server.py --cpu-patch does). The package
at ridgerchu/matmulfreellm 8222c15 runs its forward pass through Triton
kernels that allocate on device="cuda" and a torch.cuda.jiterator SwiGLU, so on
a CPU-only PyTorch the first layer fails with "Torch not compiled with CUDA
enabled". Each replacement below follows the kernel it replaces:

  RMSNorm                 modules/layernorm.py  rms_norm_fn (residual add, prenorm)
  FusedRMSNormSwishGate   modules/fused_norm_gate.py  y = rmsnorm(x)*w; y*o*sigmoid(o)
  FusedBitLinear          ops/fusedbitnet.py  rmsnorm -> per-token int8 activation
                          quant (round half away from zero) -> ternary weight
                          (absmean scale) -> F.linear
  swiglu                  modules/activations.py  x*sigmoid(x)*y
  fused_recurrent_hgrn    ops/hgrn/naive.py  naive_recurrent_hgrn (the package's
                          own reference)

The ternary weights are still stored and multiplied as float tensors: this is
"does it run, and how fast" on a CPU, not a 1.58-bit kernel.
"""
import torch
import torch.nn.functional as F


def _rms(x, weight, bias, eps):
    xf = x.float()
    y = xf * torch.rsqrt(xf.pow(2).mean(-1, keepdim=True) + eps)
    if weight is not None:
        y = y * weight.float()
    if bias is not None:
        y = y + bias.float()
    return y


def _round_half_away(x):
    return torch.where(x >= 0, torch.floor(x + 0.5), torch.ceil(x - 0.5))


def apply():
    import mmfreelm.modules.layernorm as ln
    import mmfreelm.modules.fused_norm_gate as ng
    import mmfreelm.ops.fusedbitnet as fb
    import mmfreelm.layers.hgrn_bit as hl
    import mmfreelm.models.hgrn_bit.modeling_hgrn_bit as mh
    from mmfreelm.ops.hgrn.naive import naive_recurrent_hgrn

    def rmsnorm_forward(self, x, residual=None, prenorm=False, residual_in_fp32=False):
        if residual is not None:
            x = x + residual
        res = x
        y = _rms(x, self.weight, self.bias, self.eps).to(x.dtype)
        return (y, res) if prenorm else y

    def gate_forward(self, x, o, residual=None, prenorm=False, residual_in_fp32=False):
        if residual is not None:
            x = x + residual
        res = x
        y = _rms(x, self.weight, self.bias, self.eps)
        of = o.float()
        y = (y * of * torch.sigmoid(of)).to(x.dtype)
        return (y, res) if prenorm else y

    def bitlinear_forward(self, x):
        y = _rms(x, self.norm.weight, self.norm.bias, self.norm.eps)
        scale = 127.0 / y.abs().amax(-1, keepdim=True).clamp(min=1e-5)
        y = _round_half_away(y * scale).clamp(-128, 127) / scale
        if not getattr(self, "_quantized", False):
            # weights are frozen at inference: quantize once, in place (a second
            # copy does not fit in 3 GB next to the float32 model)
            with torch.no_grad():
                self.weight.data = fb.weight_quant(self.weight.detach().float()).to(self.weight.dtype)
            self._quantized = True
        return F.linear(y.to(x.dtype), self.weight, self.bias)

    def swiglu(x, y):
        return F.silu(x.float()).mul(y.float()).to(x.dtype)

    ln.RMSNorm.forward = rmsnorm_forward
    ng.FusedRMSNormSwishGate.forward = gate_forward
    fb.FusedBitLinear.forward = bitlinear_forward
    hl.swiglu = swiglu
    mh.swiglu = swiglu
    hl.fused_recurrent_hgrn = naive_recurrent_hgrn


def quantize_weights(model):
    """Quantize every FusedBitLinear weight in place now, at load time, instead
    of on the first forward pass (llama.cpp prepares its weights while loading
    too), so the first request's latency is the model's, not the conversion's."""
    import mmfreelm.ops.fusedbitnet as fb
    with torch.no_grad():
        for m in model.modules():
            if isinstance(m, fb.FusedBitLinear) and not getattr(m, "_quantized", False):
                m.weight.data = fb.weight_quant(m.weight.detach().float()).to(m.weight.dtype)
                m._quantized = True
