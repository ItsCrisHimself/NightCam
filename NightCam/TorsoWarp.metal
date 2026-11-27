#include <CoreImage/CoreImage.h>

using namespace metal;

static float sampleShift(float distance, float radius, float anchor, float shift) {
    const float edge = radius - shift;
    const float weight = distance < edge ? smoothstep(0.0f, edge, distance)
        : 1.0f - smoothstep(edge, anchor, distance);
    return shift * weight;
}

[[stitchable]] float2 reshapeFixedTorso(float4 target, float2 strengthAndSide,
                                        coreimage::destination destination) {
    const float2 point = destination.coord();
    const float2 offset = point - target.xy;
    const float height = abs(offset.y) / target.w;
    const float distance = abs(offset.x);
    if (height >= 1.0f || distance >= target.z) { return point; }

    const float radius = target.z / 1.30f;
    const float direction = offset.x < 0.0f ? -1.0f : 1.0f;
    const float sideWeight = 1.0f - max(0.0f, -direction * strengthAndSide.y) * 0.96f;
    const float taper = 1.0f - smoothstep(0.16f, 1.0f, height);
    const float shift = radius * strengthAndSide.x * sideWeight * taper;
    return point + float2(direction * sampleShift(distance, radius, target.z, shift), 0.0f);
}

static float armClearance(float4 arm, float height, float center, float direction,
                          float radius, float anchor) {
    const float bottom = min(arm.y, arm.w);
    const float top = max(arm.y, arm.w);
    const float verticalGap = max(bottom - height, height - top);
    const float protection = 1.0f - smoothstep(radius, radius + 0.065f, verticalGap);
    if (protection == 0.0f) { return anchor; }

    // Find the part of the arm that can intersect this torso row, including a margin.
    const float dy = arm.w - arm.y;
    float t0 = 0.0f;
    float t1 = 1.0f;
    if (abs(dy) > 0.001f) {
        const float a = (height - radius - arm.y) / dy;
        const float b = (height + radius - arm.y) / dy;
        t0 = clamp(min(a, b), 0.0f, 1.0f);
        t1 = clamp(max(a, b), 0.0f, 1.0f);
    }
    const float x0 = (mix(arm.x, arm.z, t0) - center) * direction;
    const float x1 = (mix(arm.x, arm.z, t1) - center) * direction;
    if (max(x0, x1) + radius <= 0.0f) { return anchor; }
    const float nearest = clamp(min(x0, x1) - radius, 0.0f, anchor);
    return mix(anchor, nearest, protection);
}

static float radiusAt(float4 widths, float height) {
    const float hip = smoothstep(-0.12f, 0.10f, height);
    const float waist = smoothstep(0.10f, 0.31f, height);
    const float ribs = smoothstep(0.31f, 0.52f, height);
    return mix(mix(mix(widths.x, widths.y, hip), widths.z, waist), widths.w, ribs);
}

[[stitchable]] float2 reshapeTorso(float4 hipsAndAxis, float4 shape,
                                   float4 leftWidths, float4 rightWidths,
                                   float4 upperLeft, float4 lowerLeft, float4 upperRight, float4 lowerRight,
                                   coreimage::destination destination) {
    const float2 point = destination.coord();
    const float2 up = hipsAndAxis.zw;
    const float2 across = float2(up.y, -up.x);
    const float2 offset = (point - hipsAndAxis.xy) / shape.x;
    const float height = dot(offset, up);
    const float target = height - shape.z;
    if (target <= -0.24f || target >= 0.52f) { return point; }

    const float left = radiusAt(leftWidths, height);
    const float right = radiusAt(rightWidths, height);
    const float center = (right - left) * 0.20f;
    const float relativeX = dot(offset, across) - center;
    const float direction = relativeX < 0.0f ? -1.0f : 1.0f;
    const float halfWidth = direction < 0.0f ? left + center : right - center;
    const float distance = abs(relativeX);
    float anchor = halfWidth * 1.26f;
    if (distance >= anchor) { return point; }

    anchor = armClearance(upperLeft, height, center, direction, 0.105f, anchor);
    anchor = armClearance(lowerLeft, height, center, direction, 0.118f, anchor);
    anchor = armClearance(upperRight, height, center, direction, 0.105f, anchor);
    anchor = armClearance(lowerRight, height, center, direction, 0.118f, anchor);
    const float freeSpace = anchor - halfWidth;
    if (distance >= anchor || freeSpace <= 0.0f) { return point; }

    const float taper = smoothstep(-0.24f, 0.06f, target) * (1.0f - smoothstep(0.23f, 0.52f, target));
    const float sideWeight = 1.0f - max(0.0f, -direction * shape.w) * 0.93f;
    const float shift = min(halfWidth * shape.y * taper * sideWeight, freeSpace * 0.78f);
    return point + across * (direction * sampleShift(distance, halfWidth, anchor, shift) * shape.x);
}
