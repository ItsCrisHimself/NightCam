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

[[stitchable]] float4 lidarBodyEffect(coreimage::sample_t video, coreimage::sample_t depth,
                                      coreimage::sample_t person, float4 controls, float sensorLimit) {
    const float coverage = smoothstep(0.30f, 0.80f, person.r) * smoothstep(0.54f, 0.93f, depth.g);
    if (coverage <= 0.0f) { return video; }
    const float meters = depth.r / depth.g * sensorLimit;
    const bool sweeping = controls.x > 0.5f;
    const float distance = sweeping ? abs(meters - controls.y)
        : abs(fract(meters / controls.y + 0.5f) - 0.5f) * controls.y;
    const float halfWidth = controls.z;
    const float core = 1.0f - smoothstep(halfWidth * 0.32f, halfWidth, distance);
    const float halo = 1.0f - smoothstep(halfWidth * 0.48f, halfWidth * 1.6f, distance);
    const float3 tint = sweeping ? float3(0.28f, 0.84f, 0.98f) : float3(0.22f, 0.91f, 0.73f);
    const float3 light = mix(tint * tint, float3(0.82f, 0.98f, 1.0f), core * 0.55f) * video.a;
    return float4(mix(video.rgb, light, coverage * controls.w * (core * 0.68f + halo * 0.32f)), video.a);
}
