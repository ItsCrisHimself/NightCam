#include <CoreImage/CoreImage.h>

using namespace metal;

[[stitchable]] float2 reshapeTorso(float4 hipsAndAxis, float2 lengthAndAmount,
                                   float3 leftWidths, float3 rightWidths,
                                   coreimage::destination destination) {
    const float2 point = destination.coord();
    const float2 up = hipsAndAxis.zw;
    const float2 across = float2(up.y, -up.x);
    const float2 offset = point - hipsAndAxis.xy;
    const float height = dot(offset, up) / lengthAndAmount.x;
    if (height <= 0.04f || height >= 0.69f) { return point; }

    // The outline is measured at the lower belly, waist and lower ribs.
    const float lower = smoothstep(0.19f, 0.37f, height);
    const float upper = smoothstep(0.37f, 0.55f, height);
    const float left = mix(mix(leftWidths.x, leftWidths.y, lower), leftWidths.z, upper);
    const float right = mix(mix(rightWidths.x, rightWidths.y, lower), rightWidths.z, upper);
    const float center = (right - left) * 0.27f;
    const float acrossTorso = dot(offset, across) - center;
    const float sign = acrossTorso < 0.0f ? -1.0f : 1.0f;
    const float halfWidth = sign < 0.0f ? left + center : right - center;
    const float distance = abs(acrossTorso);
    const float anchor = halfWidth * 1.28f;
    if (distance >= anchor) { return point; }

    // Inverse mapping keeps the center fixed and meets the nearby background smoothly.
    const float taper = smoothstep(0.04f, 0.29f, height) * (1.0f - smoothstep(0.44f, 0.69f, height));
    const float shift = halfWidth * lengthAndAmount.y * taper;
    const float edge = halfWidth - shift;
    const float weight = distance < edge ? smoothstep(0.0f, edge, distance)
        : 1.0f - smoothstep(edge, anchor, distance);
    return point + across * (sign * shift * weight);
}
