#include <CoreImage/CoreImage.h>

using namespace metal;

static float lookedLuma(float3 color) {
    return dot(color, float3(0.2126f, 0.7152f, 0.0722f));
}

// Work in a roughly perceptual space for the tone bands, then return linear premultiplied RGB.
static float3 displayColor(float4 color) {
    return sqrt(clamp(color.rgb / max(color.a, 0.0001f), 0.0f, 1.0f));
}

static float4 lookOutput(float3 color, float alpha) {
    const float3 bounded = clamp(color, 0.0f, 1.0f);
    return float4(bounded * bounded * alpha, alpha);
}

[[stitchable]] float4 animeLook(coreimage::sample_t layer, coreimage::sample_t outline, float negative) {
    const float3 base = displayColor(layer);
    const float luma = lookedLuma(base);
    const float bands = luma * 5.0f;
    const float stepped = (floor(bands) + smoothstep(0.31f, 0.68f, fract(bands))) / 5.0f;
    const float tone = mix(luma, stepped, 0.82f);
    const float3 chroma = (base - luma) * 1.15f;
    float3 paint = float3(tone) + chroma;
    paint += mix(float3(0.019f, 0.025f, 0.072f), float3(0.081f, 0.052f, -0.029f), tone)
        * (0.55f + 0.45f * (1.0f - abs(2.0f * tone - 1.0f)));
    if (negative > 0.5f) {
        paint = float3(0.095f) + (1.0f - clamp(paint, 0.0f, 1.0f)) * float3(0.85f, 0.77f, 0.88f);
        paint += mix(float3(0.014f, 0.0f, 0.034f), float3(0.034f, 0.027f, -0.014f), 1.0f - tone);
    }
    const float ink = smoothstep(0.029f, 0.23f, outline.r) * 0.89f;
    const float3 inkColor = negative > 0.5f ? float3(0.074f, 0.039f, 0.122f) : float3(0.081f, 0.060f, 0.117f);
    return lookOutput(mix(paint, inkColor, ink), layer.a);
}

[[stitchable]] float4 neonLook(coreimage::sample_t layer, coreimage::sample_t outline, coreimage::sample_t glow) {
    const float3 base = displayColor(layer);
    const float luma = lookedLuma(base);
    const float hue = clamp(0.58f + (base.r - base.b) * 0.76f - base.g * 0.24f, 0.0f, 1.0f);
    const float3 light = mix(float3(0.16f, 0.92f, 1.0f), float3(1.0f, 0.18f, 0.68f), hue);
    const float line = smoothstep(0.035f, 0.29f, outline.r);
    const float halo = smoothstep(0.008f, 0.18f, glow.r);
    const float3 shadows = float3(0.024f, 0.019f, 0.061f) + base * (0.16f + 0.31f * luma);
    const float3 emission = light * (line * 0.88f + halo * 0.54f) + float3(0.28f) * pow(line, 4.0f);
    return lookOutput(shadows + emission, layer.a);
}

[[stitchable]] float4 portraitLook(coreimage::sample_t image, coreimage::sample_t softened) {
    const float3 base = displayColor(image);
    const float3 soft = displayColor(softened);
    const float maximum = max(base.r, max(base.g, base.b));
    const float range = maximum - min(base.r, min(base.g, base.b));
    const float warmth = smoothstep(0.027f, 0.13f, base.r - base.b) * smoothstep(-0.033f, 0.060f, base.g - base.b);
    const float complexion = warmth * (1.0f - smoothstep(0.36f, 0.76f, range / max(maximum, 0.11f)));
    const float luma = lookedLuma(base);
    const float detail = abs(luma - lookedLuma(soft));
    const float protectEdges = 1.0f - smoothstep(0.022f, 0.105f, detail);
    const float blend = (0.12f + complexion * 0.55f) * protectEdges;
    const float lift = complexion * luma * (1.0f - luma) * 0.095f;
    return lookOutput(mix(base, soft, blend) + lift, image.a);
}
