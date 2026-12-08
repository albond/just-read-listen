#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Page-turn shader: a sheet of paper rolled over a cylinder, with its shadow on the page beneath.
// Parameters: page rect, contact-line origin and normal, cylinder radius, paper colour, pixel size, back page, mirror flag.

// Lays a translucent black shadow over a premultiplied colour. Works over empty parts of the layer too,
// so the shadow also falls on the other page of a spread.
static half4 shadowOver(half4 color, float amount) {
    half s = half(clamp(amount, 0.0, 1.0));
    return half4(color.rgb * (1.0h - s), s + color.a * (1.0h - s));
}

static half4 shadow(float amount) {
    return half4(0.0h, 0.0h, 0.0h, half(clamp(amount, 0.0, 1.0)));
}

// Light on the sheet where it bends over the roll. The light comes from above the page, so a part of the sheet
// is the brighter the more it faces up: it darkens smoothly as it tilts away and is darkest where it stands on
// edge. `t` runs from 0 where the sheet is flat to 1 where it stands on edge; at 0 the light equals the flat
// sheet's, so there is never a step in brightness, only a gradual shade. The shade deepens near the edge, so the
// outline of the roll reads clearly.
static float tiltLight(float t) {
    float facing = sqrt(max(1.0 - t * t, 0.0));
    return 0.64 + 0.36 * pow(facing, 0.7);
}

// How far a point of the sheet lies outside the sheet (negative inside).
static float outside(float2 source, float2 low, float2 high) {
    float2 out = max(low - source, source - high);
    return max(out.x, out.y);
}

// How much of a pixel at this point is covered by the sheet.
static float coverage(float2 source, float2 low, float2 high, float pixel) {
    return clamp(0.5 - outside(source, low, high) / pixel, 0.0, 1.0);
}

static float edgeDistance(float2 source, float2 low, float2 high) {
    return length(source - clamp(source, low, high));
}

// The shadow a part of the sheet throws on the page underneath, `distance` away from that part's edge. The
// light comes from above, so the higher the paper stands (`height`, in roll radii: 0 on the page, 2 for the
// sheet lying back on top), the wider and softer its shadow. Every part of the sheet uses this one rule, so the
// shadow never changes abruptly where one part of the sheet meets the next.
static float castShadow(float distance, float height, float radius) {
    float width = 10.0 + 0.14 * radius * height;
    float fade = 1.0 - smoothstep(0.0, width, distance);
    return fade * fade * (0.12 + 0.08 * height);
}

[[ stitchable ]] half4 pageCurl(float2 position, SwiftUI::Layer layer, float4 page, float2 origin, float2 normal,
                                float radius, half4 paper, float pixel, float useBack, float flipBack,
                                texture2d<half> back) {
    bool over = radius < 0.0;
    if (over) {
        radius = 0.0;
    } else if (radius < 0.01) {
        return layer.sample(position);
    }
    const float pi = 3.14159265;
    float2 low = page.xy, high = page.xy + page.zw;
    float d = dot(position - origin, normal);

    if (over && d >= 0.0) {
        // The sheet has gone over: nothing of it is left here, and lying flat it throws no shadow.
        return half4(0.0h);
    }
    if (d > radius) {
        // The sheet has left this place. The outline of the roll stands one radius above the page; its shadow
        // fades with the distance from the roll and, past the end of the sheet, from that end too, so it rounds
        // off instead of running on.
        float2 rim = position - normal * (d - radius);
        float2 rimSource = rim + normal * (radius * pi / 2.0 - radius);
        float distance = length(float2(d - radius, edgeDistance(rimSource, low, high)));
        return shadow(castShadow(distance, 1.0, radius) * 1.6);
    }

    // What lies under the back of the turned sheet here, the point of the sheet whose back may lie on top, and
    // how high that back stands.
    half4 under;
    float2 backSource;
    float backHeight;
    float backLight = 1.0;

    if (d < 0.0) {
        // Flat side: the turned part of the sheet may lie on top here, two radii above the page.
        backSource = position + normal * (pi * radius - 2.0 * d);
        backHeight = 2.0;
        under = layer.sample(position);
    } else {
        // On the cylinder: the far half (going over the top) hides the near half (climbing).
        float angle = asin(clamp(d / radius, 0.0, 1.0));
        float lift = d / radius;
        float rise = 1.0 - cos(angle);
        backSource = position + normal * (radius * (pi - angle) - d);
        backHeight = 2.0 - rise;
        backLight = tiltLight(lift);
        float2 frontSource = position + normal * (radius * angle - d);
        // Past the edge of the climbing sheet the page underneath shows through the gap, in the shadow of the
        // lifted edge.
        half4 gap = shadow(castShadow(edgeDistance(frontSource, low, high), rise, radius));
        half4 front = layer.sample(clamp(frontSource, low, high));
        front.rgb *= half(tiltLight(lift));
        under = mix(gap, front, half(coverage(frontSource, low, high, pixel)));
    }

    // The back of the sheet throws its shadow on whatever lies under it.
    if (!over) { under = shadowOver(under, castShadow(edgeDistance(backSource, low, high), backHeight, radius)); }

    float covered = coverage(backSource, low, high, pixel);
    if (covered <= 0.0) { return under; }
    half4 print = layer.sample(clamp(backSource, low, high));
    half3 color;
    if (useBack > 0.5) {
        // Printed on both sides: the other side carries its own page, read from the far edge, with only a trace
        // of the front showing through.
        constexpr sampler linearSampler(address::clamp_to_edge, filter::linear);
        float2 uv = clamp((backSource - low) / page.zw, 0.0, 1.0);
        uv.x = flipBack > 0.5 ? uv.x : 1.0 - uv.x;
        color = back.sample(linearSampler, uv).rgb + (print.rgb - paper.rgb * print.a) * 0.05h;
    } else {
        // The back of a sheet printed on one side: paper a shade toward grey, so it reads as the reverse side,
        // with the print of the front showing through, mirrored. The front at the same point of the sheet is
        // exactly what lies under `backSource` in the flat layer, so the mirror comes for free.
        // Thin paper: on a light page the print shows through at about 40%; on a dark page light print shows more.
        half lum = dot(paper.rgb, half3(0.333h));
        half through = 0.40h + 0.35h * (1.0h - lum);
        half3 base = mix(paper.rgb, half3(0.5h), 0.08h);
        color = base + (print.rgb - paper.rgb * print.a) * through;
    }
    color = clamp(color * half(backLight), half3(0.0h), half3(1.0h));
    return mix(under, half4(color, 1.0h), half(covered));
}
