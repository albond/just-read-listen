#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// The veil over a block of text on a comic page while its translation is pending (TranslationFog.swift),
// drawn as a colour effect over a rectangle slightly larger than the block.
// Parameters: block (x, y, width, height), time, dissolve (0 full veil, 1 none), style (1-3), paper colour, seed, size.

static float hash(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float noise(float2 p) {
    float2 i = floor(p), f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash(i), hash(i + float2(1, 0)), u.x), mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), u.x), u.y);
}

static float fbm(float2 p) {
    float sum = 0.0, amplitude = 0.5;
    for (int i = 0; i < 4; i++) {
        sum += amplitude * noise(p);
        p = p * 2.03 + float2(17.1, 9.2);
        amplitude *= 0.5;
    }
    return sum / 0.9375;
}

// Distance to a rounded box of half size `half` and corner `radius` around the origin, negative inside.
static float roundedBox(float2 p, float2 halfSize, float radius) {
    float2 q = abs(p) - halfSize + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

// Lays a colour (premultiplied) over another.
static float4 over(float4 top, float4 under) {
    return top + under * (1.0 - top.a);
}

[[ stitchable ]] half4 translationFog(float2 position, half4 color, float4 block, float time, float dissolve, float style,
                                      half4 paper, float seed, float2 size) {
    float2 halfSize = block.zw * 0.5;
    float2 centre = block.xy + halfSize;
    float2 q = position - centre;
    // The size everything is measured in: the block's smaller half, within reason.
    float unit = clamp(min(halfSize.x, halfSize.y), 8.0, 48.0);
    float radius = min(min(halfSize.x, halfSize.y) * 0.6, unit);
    // How far the veil may reach past the block, in points: a little, so it never spreads over the art around or
    // runs into the veil of a block beside it.
    float reach = min(unit * 0.5, 9.0);
    float box = roundedBox(q, halfSize, radius);
    float2 s = float2(seed * 7.13, seed * 3.71);
    float4 result = float4(0.0);

    if (style < 1.5) {
        // The violet mist: a cloud shaped to the block, its edge billowing out.
        float puff = fbm(position / (unit * 0.9) + float2(time * 0.17, -time * 0.11) + s);
        // Lumps of cloud a little past the block all round, as a mist shaped to it, not a box.
        float edge = box - (puff - 0.45) * reach * 2.0 - reach * 0.35;
        float inside = 1.0 - smoothstep(-unit * 0.35, unit * 0.05, edge);
        float drift = fbm(position / (unit * 1.5) + float2(time * 0.12, time * 0.05) + s * 3.0);
        float swirl = fbm(position / (unit * 0.55) - float2(time * 0.22, -time * 0.08) + s);
        float3 deep = float3(0.47, 0.31, 0.95), lavender = float3(0.78, 0.69, 1.0), white = float3(0.97, 0.94, 1.0);
        float3 mist = mix(deep, lavender, drift);
        mist = mix(mist, white, smoothstep(0.55, 0.9, swirl) * 0.5);
        // Thicker towards its edge, thin enough in the middle for the original to show through.
        float thick = smoothstep(-unit * 0.9, 0.0, edge);
        float mistAlpha = inside * (0.42 + 0.2 * drift + 0.2 * thick);
        result = float4(mist * mistAlpha, mistAlpha);

        // The glowing rim, flickering along its length, and the halo outside it.
        float angle = atan2(q.y / max(halfSize.y, 1.0), q.x / max(halfSize.x, 1.0));
        float flicker = 0.65 + 0.35 * noise(float2(angle * 5.0 + seed, time * 7.0));
        float3 glow = mix(float3(0.62, 0.42, 1.0), float3(0.42, 0.82, 1.0), noise(position / unit * 1.7 + time * 0.8));
        float rim = exp(-abs(edge) / (unit * 0.09 + 1.4)) * flicker;
        float halo = exp(-max(edge, 0.0) / (reach * 0.6)) * (1.0 - inside) * 0.45;
        float lit = rim * 0.85 + halo;
        result.rgb += glow * lit + float3(1.0) * pow(rim, 4.0) * 0.5;
        result.a += lit * 0.6 * (1.0 - result.a);

        // Thin lightning wisps crackling round the rim: ridges of a noise that jumps several times a second.
        float tick = floor(time * 9.0);
        // Close round the rim: the wisps never reach over to a block or panel beside it.
        float band = smoothstep(reach * 0.8, 0.0, edge) * smoothstep(-unit * 0.4, 0.0, edge);
        // A turned, layered noise, so the ridges wander like sparks and never line up with the screen.
        float2 at = float2x2(0.8, -0.6, 0.6, 0.8) * (position / (unit * 0.6)) + float2(tick * 1.73, tick * 0.91) + s;
        float ridge = 1.0 - abs(fbm(at) * 2.0 - 1.0);
        float gate = step(0.45, noise(position / (unit * 2.5) + float2(tick * 0.37, seed)));
        float bolt = pow(ridge, 18.0) * band * gate;
        result.rgb += float3(0.80, 0.84, 1.0) * bolt * 1.2;
        result.a += bolt * (1.0 - result.a);
    } else if (style < 2.5) {
        // Frosted glass: a pale pane with soft edges, grain in it, and sparkles coming and going.
        float puff = fbm(position / unit + s);
        float edge = box - (puff - 0.5) * unit * 0.3;
        float inside = 1.0 - smoothstep(-unit * 0.25, unit * 0.1, edge);
        float grain = fbm(position / (unit * 0.25) + s);
        float3 frost = mix(float3(0.88, 0.92, 0.98), float3(0.99, 0.995, 1.0), grain);
        float alpha = inside * (0.78 + 0.1 * grain);
        result = float4(frost * alpha, alpha);
        float rim = exp(-abs(edge) / 1.5) * 0.35;
        result = over(float4(float3(1.0) * rim, rim), result);
        // Sparkles: one place a cell, each twinkling on its own beat.
        float cell = unit * 0.45;
        float2 id = floor(position / cell);
        float2 local = fract(position / cell) - 0.5;
        float2 spot = float2(hash(id + s), hash(id + s + 3.1)) - 0.5;
        float2 d = (local - spot * 0.7) * cell;
        float beat = pow(max(sin(time * (1.5 + hash(id) * 2.0) + hash(id + 9.7) * 6.283), 0.0), 10.0);
        float star = (exp(-length(d) / 1.1) + exp(-abs(d.x) / 0.5) * exp(-abs(d.y) / 3.5) + exp(-abs(d.y) / 0.5) * exp(-abs(d.x) / 3.5));
        float sparkle = star * beat * inside * step(0.55, hash(id + 1.3));
        result.rgb += float3(0.85, 0.92, 1.0) * sparkle;
        result.a += sparkle * (1.0 - result.a);
    } else {
        // A haze of the paper's own colour with a band of light running over it.
        float puff = fbm(position / unit + s);
        float edge = box - (puff - 0.5) * unit * 0.25;
        float inside = 1.0 - smoothstep(-unit * 0.35, unit * 0.15, edge);
        float3 tone = float3(paper.rgb);
        float run = (q.x + q.y * 0.6) / max(halfSize.x * 2.0 + halfSize.y, 1.0);
        float phase = fract(time * 0.4 + seed * 0.13) * 3.0 - 1.5;
        float shine = exp(-pow((run - phase) * 5.0, 2.0));
        float3 hazy = mix(tone, mix(tone, float3(1.0), 0.6), shine * 0.7);
        float alpha = inside * (0.86 + 0.08 * fbm(position / (unit * 0.7) + time * 0.1));
        result = float4(hazy * alpha, alpha);
    }

    // Dissolving: the veil breaks up where a slow noise is low first, its fraying front lit for a moment.
    if (dissolve > 0.0) {
        float scatter = fbm(position / (unit * 0.7) + s * 5.0);
        float threshold = dissolve * 1.3 - 0.12;
        float keep = smoothstep(threshold, threshold + 0.16, scatter);
        float front = smoothstep(threshold - 0.1, threshold, scatter) * (1.0 - keep) * (1.0 - dissolve);
        float3 flare = style < 1.5 ? float3(0.7, 0.6, 1.0) : float3(1.0);
        float frontAlpha = front * min(result.a * 2.0, 1.0) * 0.8;
        result = result * keep + float4(flare * frontAlpha, frontAlpha);
    }
    float border = min(min(position.x, size.x - position.x), min(position.y, size.y - position.y));
    // block.xy is the room left round the block.
    result *= smoothstep(0.0, min(block.x, block.y) * 0.7, border);
    result = clamp(result, 0.0, 1.0);
    return half4(result);
}
