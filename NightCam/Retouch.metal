#include <CoreImage/CoreImage.h>

using namespace metal;

// Clear skin and body hair. Both work on the camera picture before any filter, in a roughly perceptual
// space, and only lighten small dark or red details on skin: muscle lines, shading, the belly button and
// nipples are larger than what they touch, so they stay.

namespace retouch {

inline float3 perceptual(float4 color) {
    return sqrt(clamp(color.rgb / max(color.a, 0.0001f), 0.0f, 1.0f));
}

inline float luma(float3 color) {
    return dot(color, float3(0.299f, 0.587f, 0.114f));
}

// Brightness, blue difference, red difference.
inline float3 ycc(float3 color) {
    const float y = luma(color);
    return float3(y, (color.b - y) * 0.564f, (color.r - y) * 0.713f);
}

inline float3 rgb(float3 ycc) {
    const float r = ycc.x + ycc.z / 0.713f;
    const float b = ycc.x + ycc.y / 0.564f;
    const float g = (ycc.x - 0.299f * r - 0.114f * b) / 0.587f;
    return float3(r, g, b);
}

// Warm, moderately saturated and not too dark: skin from pale to deep, but not shorts, head hair or eyes.
inline float skin(float3 color) {
    const float3 c = ycc(color);
    return smoothstep(0.012f, 0.035f, c.z)
        * (1.0f - smoothstep(-0.02f, 0.01f, c.y))
        * (1.0f - smoothstep(0.20f, 0.30f, c.z))
        * smoothstep(0.06f, 0.14f, c.x);
}

// 1 away from a head, 0 on it. `head` is a center and radii; zero radii means no head.
inline float awayFromHead(float4 head, float2 position) {
    if (head.z <= 0.0f || head.w <= 0.0f) return 1.0f;
    return smoothstep(0.85f, 1.15f, length((position - head.xy) / head.zw));
}

inline float onBody(float matte, float4 head0, float4 head1, float2 position) {
    return smoothstep(0.25f, 0.6f, matte) * awayFromHead(head0, position) * awayFromHead(head1, position);
}

}

// How much darker each pixel is than a closing that fills only hair-thin lines, above the noise.
[[stitchable]] float4 retouchHairDetail(coreimage::sample_t image, coreimage::sample_t thinClosed) {
    const float original = retouch::luma(retouch::perceptual(image));
    const float filled = retouch::luma(retouch::perceptual(thinClosed));
    const float detail = max((filled - original) / max(filled, 0.06f) - 0.02f, 0.0f);
    return float4(detail, detail, detail, 1.0f);
}

// Lifts dark strands up to the skin around them, where there are many fine dark lines (hair) on skin.
// A smooth groove or a single dark spot has no fine texture around it, so it's left alone.
[[stitchable]] float4 retouchHair(coreimage::sample_t image, coreimage::sample_t closed, coreimage::sample_t texture,
                                  coreimage::sample_t matte, float4 head0, float4 head1, float amount,
                                  coreimage::destination destination) {
    const float body = retouch::onBody(matte.r, head0, head1, destination.coord());
    if (body <= 0.0f) return image;
    const float3 filled = retouch::perceptual(closed);
    const float filledLuma = retouch::luma(filled);
    const float darker = (filledLuma - retouch::luma(retouch::perceptual(image))) / max(filledLuma, 0.06f);
    const float weight = smoothstep(0.04f, 0.14f, darker) * smoothstep(0.012f, 0.04f, texture.r)
        * retouch::skin(filled) * body * amount;
    if (weight <= 0.0f) return image;
    const float4 lifted = float4(max(image.rgb, closed.rgb), image.a);
    return mix(image, lifted, weight);
}

// Evens out blotchy redness without touching shading, and heals small red spots up to the skin around them.
// `small`, `near` and `wide` are the picture blurred a little, more, and a lot.
[[stitchable]] float4 retouchSkin(coreimage::sample_t image, coreimage::sample_t small, coreimage::sample_t near,
                                  coreimage::sample_t wide, coreimage::sample_t matte, float4 head0, float4 head1,
                                  float amount, coreimage::destination destination) {
    const float3 wideColor = retouch::perceptual(wide);
    const float area = retouch::skin(wideColor) * retouch::onBody(matte.r, head0, head1, destination.coord());
    if (area * amount <= 0.0f) return image;
    const float3 pixel = retouch::ycc(retouch::perceptual(image));
    const float3 smooth = retouch::ycc(retouch::perceptual(small));
    const float3 local = retouch::ycc(retouch::perceptual(near));
    const float3 surround = retouch::ycc(wideColor);

    // Slight color unevenness is evened; strong color (nipples, lips, tattoos) is kept.
    const float deviation = abs(pixel.y - surround.y) + abs(pixel.z - surround.z);
    const float even = (1.0f - smoothstep(0.015f, 0.035f, deviation)) * area * 0.7f * amount;
    float2 chroma = mix(pixel.yz, surround.yz, even);

    // A spot is redder than the skin just around it, but not part of a larger red patch, and not very dark.
    const float redder = (smooth.z - local.z) - 2.0f * max(local.z - surround.z, 0.0f);
    const float darker = local.x - smooth.x;
    const float spot = smoothstep(0.003f, 0.010f, redder) * (1.0f - smoothstep(0.06f, 0.10f, darker)) * area * amount;
    chroma = mix(chroma, local.yz, spot);
    const float brightness = pixel.x + clamp(local.x - pixel.x, 0.0f, 0.10f) * spot;

    const float3 healed = clamp(retouch::rgb(float3(brightness, chroma)), 0.0f, 1.0f);
    return float4(healed * healed * image.a, image.a);
}
