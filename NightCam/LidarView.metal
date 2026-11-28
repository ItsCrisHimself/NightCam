#include <CoreImage/CoreImage.h>

using namespace metal;

[[stitchable]] float4 lidarDepthView(coreimage::sample_t video, coreimage::sample_t depth, float overlay) {
    const float3 rgb = video.rgb;
    const float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    if (depth.r < 0.07f) {
        const float3 quiet = float3(0.012f, 0.018f, 0.029f);
        return float4(overlay > 0.5f ? quiet + float3(luma * 0.27f) : quiet, 1.0f);
    }

    const float t = clamp((depth.r - 0.10f) / 0.90f, 0.0f, 1.0f);
    const float3 nearColor = float3(1.0f, 0.62f, 0.18f);
    const float3 middleColor = float3(0.15f, 0.88f, 0.76f);
    const float3 farColor = float3(0.35f, 0.46f, 1.0f);
    const float3 color = t < 0.5f ? mix(nearColor, middleColor, t * 2.0f)
        : mix(middleColor, farColor, (t - 0.5f) * 2.0f);
    const float3 depthColor = color * color;
    const float3 textured = depthColor * (0.48f + 0.43f * sqrt(clamp(luma, 0.0f, 1.0f))) + rgb * 0.24f;
    return float4(overlay > 0.5f ? textured : depthColor, 1.0f);
}
