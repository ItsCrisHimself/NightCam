#include <CoreImage/CoreImage.h>

using namespace metal;

// The person with the matte as transparency (premultiplied). The edge is kept generous: the camera
// doesn't move, so any room around the edge matches the live room it's placed over.
[[stitchable]] float4 cloneCutout(coreimage::sample_t image, coreimage::sample_t matte) {
    const float alpha = smoothstep(0.04f, 0.55f, matte.r);
    return image * alpha;
}

// The clone stands behind the live person: it's hidden wherever the live matte finds you.
[[stitchable]] float4 cloneComposite(coreimage::sample_t live, coreimage::sample_t clone,
                                     coreimage::sample_t liveMatte) {
    const float front = smoothstep(0.05f, 0.50f, liveMatte.r);
    const float4 visible = clone * (1.0f - front);
    return visible + live * (1.0f - visible.a);
}

// Both people as one matte, for filters that treat the body differently from the room.
[[stitchable]] float4 cloneMatte(coreimage::sample_t liveMatte, coreimage::sample_t clone) {
    const float value = max(liveMatte.r, clone.a);
    return float4(value, value, value, 1.0f);
}
