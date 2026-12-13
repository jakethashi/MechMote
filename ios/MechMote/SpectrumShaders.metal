#include <metal_stdlib>
using namespace metal;

struct SpectrumVertex {
    float4 position [[position]];
    float2 uv;
};

vertex SpectrumVertex spectrumVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return { float4(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1), uv };
}

fragment float4 spectrumFragment(SpectrumVertex in [[stage_in]],
                                 device const ushort *levels [[buffer(0)]],
                                 constant short *slots [[buffer(1)]],
                                 device const uchar4 *palette [[buffer(2)]],
                                 constant float4 &view [[buffer(3)]]) {
    const int height = 72;
    float x = in.uv.x * view.x;
    int column = int(floor(x + view.z));
    int row = clamp(int(in.uv.y * height), 0, height - 1);
    short slot = x < view.w && column >= 0 && column < int(view.y) ? slots[column] : -1;
    if (slot >= 0) {
        if ((slot & 0x4000) && row == height-1) {
            return float4(98,200,214,255)/255.0;
        }
        slot &= ~0x4000;
        return float4(palette[levels[slot * height + height - 1 - row]]) / 255.0;
    }
    if (slot == -2) {
        return row == height-1 ? float4(220,178,109,255)/255.0 : float4(62,72,84,255)/255.0;
    }
    return float4(10, 12, 21, 255) / 255.0;
}
