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

// controls: x = sweep (1) or lines (0), y = sweep depth or line spacing in meters,
//           z = sweep half width in meters, w = overlay strength.
// shape:    x = depth scale in meters, y = output pixels per depth sample, z = line half width in pixels.
[[stitchable]] float4 lidarBodyEffect(coreimage::sample_t video, coreimage::sample_t depth,
                                      coreimage::sample_t person, float4 controls, float4 shape) {
    const float coverage = smoothstep(0.30f, 0.80f, person.r) * smoothstep(0.54f, 0.93f, depth.g);
    if (coverage <= 0.0f) { return video; }
    const float valid = max(depth.g, 0.0001f);
    const float meters = depth.r / valid * shape.x;
    // Depth change per screen pixel. Measuring line width in pixels keeps contours thin and steady
    // on flat areas facing the camera, where a width in meters would bloat into flickering patches.
    const float slope = max(depth.b / valid / shape.y, 0.00001f);
    const bool sweeping = controls.x > 0.5f;
    const float metersAway = sweeping ? abs(meters - controls.y)
        : abs(fract(meters / controls.y + 0.5f) - 0.5f) * controls.y;
    const float pixelsAway = metersAway / slope;
    const float halfWidth = sweeping ? max(controls.z / slope, shape.z) : shape.z;
    const float core = 1.0f - smoothstep(halfWidth * 0.35f, halfWidth, pixelsAway);
    const float halo = 1.0f - smoothstep(halfWidth * 0.6f, halfWidth * 2.4f, pixelsAway);
    // Fade lines where they would pack closer than a few pixels, such as along the body's outline.
    const float room = sweeping ? 1.0f : smoothstep(halfWidth * 2.5f, halfWidth * 5.0f, controls.y / slope);
    const float strength = coverage * controls.w * room;
    const float3 tint = sweeping ? float3(0.28f, 0.84f, 0.98f) : float3(0.22f, 0.91f, 0.73f);
    const float3 light = mix(tint, float3(0.86f, 1.0f, 0.97f), core * 0.5f) * video.a;
    const float3 lined = mix(video.rgb, light, strength * core * 0.85f);
    return float4(lined + tint * tint * (strength * halo * 0.22f) * video.a, video.a);
}
