#include <metal_stdlib>
using namespace metal;

kernel void accumulateFrame(texture2d<half, access::read> source [[texture(0)]],
                            device float4 *stack [[buffer(0)]],
                            constant uint &frameIndex [[buffer(1)]],
                            constant uint &mode [[buffer(2)]],
                            uint2 pixel [[thread_position_in_grid]]) {
    const uint width = source.get_width();
    if (pixel.x >= width || pixel.y >= source.get_height()) { return; }

    const uint offset = pixel.y * width + pixel.x;
    const float4 incoming = float4(float3(source.read(pixel).rgb), 1.0f);
    if (frameIndex == 0) {
        stack[offset] = incoming;
    } else {
        const float4 previous = stack[offset];
        // Light keeps the running mean in linear RGB. Trails keeps the brightest channel values.
        stack[offset] = mode == 0
            ? previous + (incoming - previous) / float(frameIndex + 1)
            : max(previous, incoming);
    }
}

kernel void resolveStack(texture2d<half, access::write> destination [[texture(0)]],
                         device const float4 *stack [[buffer(0)]],
                         constant uint2 &sourceSize [[buffer(1)]],
                         uint2 pixel [[thread_position_in_grid]]) {
    const uint2 outputSize = uint2(destination.get_width(), destination.get_height());
    if (any(pixel >= outputSize)) { return; }
    if (all(sourceSize == outputSize)) {
        destination.write(half4(stack[pixel.y * sourceSize.x + pixel.x]), pixel);
        return;
    }

    const float2 position = (float2(pixel) + 0.5f) * float2(sourceSize) / float2(outputSize) - 0.5f;
    const uint2 p0 = uint2(max(floor(position), float2(0.0f)));
    const uint2 p1 = min(p0 + uint2(1), sourceSize - uint2(1));
    const float2 fraction = fract(position);
    const float4 top = mix(stack[p0.y * sourceSize.x + p0.x], stack[p0.y * sourceSize.x + p1.x], fraction.x);
    const float4 bottom = mix(stack[p1.y * sourceSize.x + p0.x], stack[p1.y * sourceSize.x + p1.x], fraction.x);
    destination.write(half4(mix(top, bottom, fraction.y)), pixel);
}
