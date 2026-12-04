#include <CoreImage/CoreImage.h>

using namespace metal;

// depth: r = position between near and far (0...1), g = has depth, b = surface lighting, all scaled by g.
// options: x = 1 for Overlay, y = camera detail amount.
[[stitchable]] float4 lidarDepthView(coreimage::sample_t video, coreimage::sample_t depth,
                                     coreimage::sample_t blurred, float4 options) {
    const float3 weights = float3(0.2126f, 0.7152f, 0.0722f);
    const float3 rgb = video.rgb;
    const float luma = clamp(dot(rgb, weights), 0.0f, 1.0f);
    const bool overlay = options.x > 0.5f;
    const float3 quiet = float3(0.012f, 0.018f, 0.029f);
    const float3 empty = overlay ? quiet + float3(luma * 0.27f) : quiet;
    const float coverage = smoothstep(0.35f, 0.75f, depth.g);
    if (coverage <= 0.0f) { return float4(empty, 1.0f); }

    const float valid = max(depth.g, 0.0001f);
    const float t = clamp(depth.r / valid, 0.0f, 1.0f);
    const float lit = clamp(depth.b / valid, 0.0f, 1.0f);
    const float3 nearColor = float3(1.0f, 0.62f, 0.18f);
    const float3 middleColor = float3(0.15f, 0.88f, 0.76f);
    const float3 farColor = float3(0.35f, 0.46f, 1.0f);
    const float3 color = t < 0.5f ? mix(nearColor, middleColor, t * 2.0f)
        : mix(middleColor, farColor, (t - 0.5f) * 2.0f);
    const float3 depthColor = color * color;
    // Fine texture from the camera (skin, hair, fabric) laid over the depth shape.
    const float texture = clamp((luma - dot(blurred.rgb, weights)) * options.y * 4.0f, -0.6f, 0.6f);
    // Shade the depth surface like a lit 3D scan, with a soft highlight on surfaces facing the light.
    const float highlight = pow(lit, 10.0f) * 0.22f;
    const float3 scan = depthColor * (0.14f + 0.95f * lit) * (1.0f + texture) + float3(highlight);
    const float3 blended = mix(rgb, depthColor * (0.45f + 0.7f * sqrt(luma)), 0.45f) * (0.35f + 0.85f * lit)
        + float3(highlight * 0.6f);
    return float4(mix(empty, overlay ? blended : max(scan, float3(0.0f)), coverage), 1.0f);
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
