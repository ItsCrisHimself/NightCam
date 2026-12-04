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

[[stitchable]] float4 studioHighlights(coreimage::sample_t image, float threshold) {
    const float3 color = displayColor(image);
    const float high = max(color.r, max(color.g, color.b));
    const float mask = smoothstep(threshold, 0.87f, high * 0.65f + lookedLuma(color) * 0.35f);
    return float4(image.rgb * mask, image.a);
}

static float3 nightCityColor(float3 base, float3 halo, float amount, float palette, float detail) {
    const float luma = lookedLuma(base);
    const float tone = pow(luma, 1.04f + detail * 0.58f);
    const float3 cool = mix(float3(0.07f, 0.31f, 0.55f), float3(0.24f, 0.13f, 0.55f), palette);
    const float3 warm = mix(float3(1.0f, 0.63f, 0.25f), float3(1.0f, 0.25f, 0.60f), palette);
    const float route = smoothstep(0.26f, 0.79f, luma + (base.r - base.b) * 0.24f);
    const float3 grade = mix(cool, warm, route) * (0.29f + tone * 0.78f);
    const float3 color = base * (0.38f + luma * 0.13f) + grade + halo * warm * amount * 0.70f;
    return color / (1.0f + 0.19f * color);
}

static float3 blacklightColor(float3 base, float3 halo, float amount, float palette, float detail) {
    const float luma = lookedLuma(base);
    const float hi = max(base.r, max(base.g, base.b));
    const float chroma = hi - min(base.r, min(base.g, base.b));
    const float signal = max(chroma * 1.55f, luma * 0.98f);
    const float charge = smoothstep(0.45f - detail * 0.26f, 0.89f - detail * 0.12f, signal);
    const float3 cold = mix(float3(0.18f, 0.94f, 1.0f), float3(0.62f, 1.0f, 0.17f), palette);
    const float3 hot = mix(float3(0.88f, 0.20f, 1.0f), float3(1.0f, 0.38f, 0.05f), palette);
    const float3 dye = mix(cold, hot, smoothstep(-0.15f, 0.28f, base.r - base.g));
    const float haze = lookedLuma(halo) * amount * 0.43f;
    return float3(0.027f, 0.014f, 0.072f) + base * 0.13f + dye * (charge * 0.91f + haze);
}

static float3 infraredColor(float3 base, float amount, float palette, float detail) {
    const float luma = lookedLuma(base);
    const float foliage = smoothstep(0.015f, 0.16f, base.g - (base.r * 0.65f + base.b * 0.35f)) * amount;
    const float sky = smoothstep(0.035f, 0.20f, base.b - base.r) * detail;
    const float3 film = mix(float3(0.99f, 0.20f, 0.59f), float3(1.0f, 0.56f, 0.24f), palette);
    const float3 ink = mix(float3(0.12f, 0.19f, 0.39f), float3(0.08f, 0.34f, 0.35f), palette);
    const float3 neutral = mix(float3(luma), base, 0.44f) * float3(1.04f, 0.97f, 1.09f);
    const float3 foliageColor = film * (0.34f + 0.65f * luma) + float3(0.13f * luma);
    return mix(mix(neutral, foliageColor, foliage), ink * (0.39f + 0.55f * luma), sky);
}

static float halftoneDot(float2 position, float coverage) {
    const float distance = length(fract(position) - 0.5f);
    const float radius = sqrt(coverage) * 0.64f;
    return smoothstep(0.0f, 0.10f, coverage) * (1.0f - smoothstep(max(0.0f, radius - 0.035f), radius + 0.035f, distance));
}

static float3 risographColor(float3 base, float2 position, float amount, float palette, float detail) {
    const float luma = lookedLuma(base);
    const float cells = mix(172.0f, 48.0f, amount);
    const float density = clamp(1.10f - luma * 1.16f, 0.0f, 1.0f);
    const float accent = clamp(density * 0.70f + (base.r - base.b) * 0.50f, 0.0f, 1.0f);
    const float2 first = float2(position.x * 0.866f - position.y * 0.5f, position.x * 0.5f + position.y * 0.866f);
    const float2 second = float2(position.x * 0.5f + position.y * 0.866f, -position.x * 0.866f + position.y * 0.5f);
    const float darkDot = halftoneDot(first * cells, density);
    const float colorDot = halftoneDot(second * cells + float2(0.22f, 0.34f), accent);
    const float grain = fract(sin(dot(floor(position * 840.0f), float2(29.39f, 74.21f))) * 29473.19f);
    const float3 paper = float3(0.97f, 0.93f, 0.84f) * (1.0f + (grain - 0.5f) * detail * 0.16f);
    const float3 firstInk = mix(float3(0.20f, 0.34f, 0.70f), float3(0.13f, 0.49f, 0.45f), palette);
    const float3 secondInk = mix(float3(0.91f, 0.27f, 0.51f), float3(0.97f, 0.50f, 0.20f), palette);
    return paper * mix(float3(1.0f), firstInk, darkDot) * mix(float3(1.0f), secondInk, colorDot * 0.87f);
}

static float3 hologramColor(float3 base, float3 left, float3 right, float y, float palette, float detail) {
    const float3 shifted = float3(left.r, base.g, right.b);
    const float luma = lookedLuma(shifted);
    const float scan = mix(1.0f, 0.38f + 0.62f * smoothstep(-0.4f, 0.64f, cos(y * 950.0f)), detail);
    const float3 beam = mix(float3(0.18f, 0.92f, 1.0f), float3(0.85f, 0.49f, 1.0f), palette);
    const float3 edge = abs(left - right) * mix(float3(1.0f, 0.68f, 0.24f), float3(0.44f, 0.62f, 1.0f), palette);
    const float3 image = beam * (0.065f + pow(luma, 0.72f) * 0.72f) + shifted * 0.26f + edge * 0.43f;
    return image * scan;
}

static float3 dreamglassColor(float3 base, float3 detailImage, float3 halo, float amount, float palette, float detail) {
    const float3 tint = mix(float3(1.0f, 0.63f, 0.36f), float3(0.68f, 0.46f, 1.0f), palette);
    const float3 diffusion = mix(base, detailImage, detail * 0.52f);
    const float3 bloom = tint * (0.12f + halo * 1.42f) * amount;
    return 1.0f - (1.0f - diffusion) * (1.0f - clamp(bloom, 0.0f, 0.90f));
}

[[stitchable]] float4 studioLook(coreimage::sample_t image, coreimage::sample_t detailImage,
                                 coreimage::sample_t haloImage, float4 control, float4 frame,
                                 coreimage::destination destination) {
    const float3 base = displayColor(image);
    const float2 pixel = destination.coord() - frame.xy;
    const float amount = control.y;
    const float palette = control.z;
    const float detail = control.w;
    float3 color = base;
    switch (int(control.x)) {
        case 0: color = nightCityColor(base, displayColor(haloImage), amount, palette, detail); break;
        case 1: color = blacklightColor(base, displayColor(haloImage), amount, palette, detail); break;
        case 2: color = infraredColor(base, amount, palette, detail); break;
        case 3: color = risographColor(base, pixel / frame.z, amount, palette, detail); break;
        case 4: color = hologramColor(base, displayColor(detailImage), displayColor(haloImage), pixel.y / frame.w, palette, detail); break;
        case 5: color = dreamglassColor(base, displayColor(detailImage), displayColor(haloImage), amount, palette, detail); break;
    }
    return lookOutput(color, image.a);
}

static float studioPersonAlpha(coreimage::sample_t matte) {
    return smoothstep(0.16f, 0.80f, matte.r);
}

[[stitchable]] float4 blackoutStudioLook(coreimage::sample_t image, coreimage::sample_t matte,
                                         float3 settings) {
    const float3 base = displayColor(image);
    const float luma = lookedLuma(base);
    const float shadow = smoothstep(0.035f, 0.58f, luma);
    const float shaped = luma * mix(1.0f, shadow, settings.x * 0.83f);
    const float lit = 1.0f - pow(1.0f - shaped, 0.76f + settings.z * 1.05f);
    const float3 person = float3(lit) + (base - luma) * (0.87f + 0.13f * shadow);
    const float3 room = base * pow(settings.y, 1.25f);
    return lookOutput(mix(room, person, studioPersonAlpha(matte)), image.a);
}

[[stitchable]] float4 liquidChromeLook(coreimage::sample_t image, coreimage::sample_t surface,
                                        coreimage::sample_t matte, float3 metalTint, float shine,
                                        float detail) {
    const float coverage = studioPersonAlpha(matte);
    if (coverage <= 0.0f) { return image; }

    const float luma = lookedLuma(displayColor(image));
    const float smoothLuma = lookedLuma(displayColor(surface));
    const float relief = clamp(luma - smoothLuma, -0.16f, 0.16f);
    const float tone = clamp(smoothLuma + relief * mix(0.35f, 1.46f, detail), 0.0f, 1.0f);

    // A dark band between two bright reflections preserves the contours around folds and muscles.
    const float middleReflection = smoothstep(0.20f, 0.41f, tone) * (1.0f - smoothstep(0.46f, 0.67f, tone));
    const float topReflection = smoothstep(0.62f, 0.88f - shine * 0.14f, tone);
    const float reflected = 0.057f + 0.21f * tone + 0.59f * middleReflection + 0.77f * topReflection;
    const float polished = mix(0.09f + 0.75f * tone, reflected, 0.24f + shine * 0.76f);
    const float3 tint = mix(metalTint, float3(1.0f), smoothstep(0.66f, 1.02f, polished));
    const float texture = clamp(polished + relief * detail * 0.34f, 0.0f, 1.0f);
    return mix(image, lookOutput(tint * texture, image.a), coverage);
}

static float flashGrain(uint2 cell, uint frame) {
    uint hash = cell.x * 0x1f123bb5u ^ cell.y * 0x5f356495u ^ frame * 0x9e3779b9u;
    hash ^= hash >> 16u;
    hash *= 0x7feb352du;
    hash ^= hash >> 15u;
    return float(hash & 0xffffu) / 65535.0f - 0.5f;
}

[[stitchable]] float4 paparazziFlashLook(coreimage::sample_t image, float4 settings, float4 frame,
                                          coreimage::destination destination) {
    const float3 base = displayColor(image);
    const float luma = lookedLuma(base);
    const float2 pixel = destination.coord() - frame.xy;
    const float2 radial = (pixel / frame.zw - float2(0.5f, 0.54f)) * float2(1.18f, 1.0f);
    const float pool = 1.0f - smoothstep(0.05f, 0.61f, length(radial));
    const float flash = settings.x * (0.43f + 0.57f * pool);
    const float shadowDepth = settings.y * (0.67f + 0.33f * (1.0f - pool));
    const float dark = luma * mix(1.0f, smoothstep(0.07f, 0.60f, luma), 0.86f * shadowDepth);
    const float lit = 1.0f - pow(1.0f - dark, 1.0f + 2.25f * flash);
    const float whites = smoothstep(0.54f, 0.95f, lit) * flash;
    const float colorRetention = 1.0f - 0.42f * whites - 0.10f * shadowDepth * (1.0f - smoothstep(0.1f, 0.6f, lit));
    float3 color = float3(lit * (1.0f - 0.25f * shadowDepth * (1.0f - pool)))
        + (base - luma) * colorRetention + float3(0.042f, 0.021f, -0.024f) * whites;

    if (settings.z > 0.0f) {
        const float spacing = max(1.0f, min(frame.z, frame.w) / 1100.0f);
        const uint2 cell = uint2(max(pixel, 0.0f) / spacing);
        const uint seed = uint(settings.w + 8192.0f);
        const float grain = flashGrain(cell, seed) * 0.73f + flashGrain(cell / 3u, seed + 29u) * 0.27f;
        color += grain * settings.z * (0.074f + 0.21f * (1.0f - abs(2.0f * lit - 1.0f)));
    }
    return lookOutput(color, image.a);
}

static float stageSkinKey(float3 color) {
    const float strength = max(color.r, 0.12f);
    const float warmth = color.r - color.b;
    const float hue = (color.g - color.b) / max(warmth, 0.03f);
    const float chroma = (color.r - min(color.g, color.b)) / strength;
    const float warm = smoothstep(0.035f, 0.13f, warmth / strength);
    const float skinHue = smoothstep(-0.29f, -0.05f, hue) * (1.0f - smoothstep(0.75f, 0.97f, hue));
    const float saturation = 1.0f - smoothstep(0.59f, 0.87f, chroma);
    return warm * skinHue * saturation * smoothstep(0.035f, 0.11f, lookedLuma(color));
}

[[stitchable]] float4 bodyOilLook(coreimage::sample_t image, coreimage::sample_t surfaceImage,
                                   coreimage::sample_t surroundingImage, coreimage::sample_t matte,
                                   float3 settings) {
    const float person = studioPersonAlpha(matte);
    if (person <= 0.0f || settings.x <= 0.0f) { return image; }

    const float3 base = displayColor(image);
    const float3 surface = displayColor(surfaceImage);
    const float luma = lookedLuma(base);
    const float surfaceLuma = lookedLuma(surface);
    const float surfaceSkin = stageSkinKey(surface);
    const float chroma = max(base.r, max(base.g, base.b)) - min(base.r, min(base.g, base.b));
    const float existingGlint = (1.0f - smoothstep(0.028f, 0.13f, chroma))
        * smoothstep(0.035f, 0.16f, luma - surfaceLuma);
    const float coverage = person * max(stageSkinKey(base), existingGlint * surfaceSkin);
    if (coverage <= 0.0f) { return image; }

    // Find lit contours at skin scale, then add a soft reflection over the existing shading.
    const float3 surrounding = displayColor(surroundingImage);
    const float surroundingLuma = lookedLuma(surrounding);
    const float relativeLight = (surfaceLuma - surroundingLuma) / max(surroundingLuma, 0.16f);
    const float ridge = smoothstep(mix(0.077f, 0.026f, settings.y), mix(0.29f, 0.14f, settings.y), relativeLight);
    const float softLight = smoothstep(mix(0.53f, 0.30f, settings.y), 0.88f, surfaceLuma);
    const float fineLight = smoothstep(0.022f, 0.12f, luma - surfaceLuma);
    const float support = mix(0.36f, 1.0f, surfaceSkin * stageSkinKey(surrounding))
        * smoothstep(0.37f, 0.86f, matte.r) * smoothstep(0.12f, 0.29f, surfaceLuma);
    const float reflection = clamp(0.72f * ridge + 0.43f * softLight + 0.21f * fineLight * ridge, 0.0f, 1.0f);
    const float shoulder = 1.0f - 0.77f * smoothstep(0.76f, 0.99f, luma);
    const float glow = 0.80f * reflection * settings.x * support * shoulder;
    const float3 light = mix(float3(0.98f, 0.99f, 1.0f), float3(1.0f, 0.91f, 0.76f), settings.z);
    const float shadow = settings.x * support * (1.0f - reflection) * 0.061f;
    const float3 coated = base * (1.0f - shadow);
    return mix(image, lookOutput(coated + (1.0f - coated) * glow * light, image.a), coverage);
}

[[stitchable]] float4 stageTanLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                                   coreimage::sample_t broadImage, coreimage::sample_t matte,
                                   coreimage::sample_t fineImage, float4 settings, float4 pigment) {
    const float person = studioPersonAlpha(matte);
    if (person <= 0.0f) { return image; }

    const float3 base = displayColor(image);
    const float3 close = displayColor(closeImage);
    const float luma = lookedLuma(base);
    const float closeLuma = lookedLuma(close);
    const float closeSkin = stageSkinKey(close);
    const float channelSpread = max(base.r, max(base.g, base.b)) - min(base.r, min(base.g, base.b));
    const float specular = (1.0f - smoothstep(0.018f, 0.12f, channelSpread))
        * smoothstep(0.03f, 0.14f, luma - closeLuma);
    const float coverage = person * max(stageSkinKey(base), 0.63f * specular * closeSkin);
    if (coverage <= 0.0f) { return image; }

    const float3 broad = displayColor(broadImage);
    const float broadLuma = lookedLuma(broad);
    const float band = closeLuma - broadLuma;
    const float surface = closeSkin * stageSkinKey(broad) * smoothstep(0.53f, 0.91f, matte.r);
    // Use the difference between two blurred images to emphasize broad contours without sharpening pores.
    const float relief = band / max(broadLuma, 0.16f);
    const float definition = clamp(relief * 1.85f, -0.34f, 0.36f)
        * smoothstep(0.008f, 0.036f, abs(band)) * settings.y * surface;
    float fineContrast = 0.0f;
    if (settings.w > 0.0f) {
        const float groove = closeLuma - lookedLuma(displayColor(fineImage));
        const float isolated = smoothstep(0.004f, 0.025f, groove) * (1.0f - smoothstep(0.07f, 0.15f, groove));
        fineContrast = clamp(groove / max(closeLuma, 0.13f), 0.0f, 0.14f)
            * isolated * settings.w * surface * 1.16f;
    }

    const float highlightProtection = smoothstep(0.67f, 0.97f, luma);
    const float tan = settings.x * (0.43f + 0.57f * smoothstep(0.075f, 0.43f, closeLuma))
        * (1.0f - 0.46f * highlightProtection);
    const float dim = 1.0f - tan * pigment.w;
    const float tannedLuma = luma * dim;
    const float3 tanChroma = (pigment.rgb - lookedLuma(pigment.rgb)) * (0.34f + 0.45f * tannedLuma);
    const float3 chroma = mix((base - luma) * dim, tanChroma, tan * 0.61f);
    const float3 shaded = float3(tannedLuma * (1.0f + definition - fineContrast)) + chroma;

    const float localPeak = (luma - broadLuma) / max(broadLuma, 0.16f);
    const float sheen = (0.78f * smoothstep(0.06f, 0.43f, localPeak) + 0.22f * smoothstep(0.54f, 0.90f, luma))
        * smoothstep(0.14f, 0.48f, luma) * settings.z * surface;
    const float3 finished = mix(shaded, float3(1.0f, 0.95f, 0.87f), sheen * 0.42f);
    return mix(image, lookOutput(finished, image.a), coverage);
}

static float marbleHash(float2 cell) {
    return fract(sin(dot(cell, float2(127.1f, 311.7f))) * 43758.547f);
}

static float marbleNoise(float2 position) {
    const float2 cell = floor(position);
    const float2 offset = fract(position);
    const float2 weight = offset * offset * (3.0f - 2.0f * offset);
    const float bottom = mix(marbleHash(cell), marbleHash(cell + float2(1, 0)), weight.x);
    const float top = mix(marbleHash(cell + float2(0, 1)), marbleHash(cell + float2(1, 1)), weight.x);
    return mix(bottom, top, weight.y);
}

[[stitchable]] float4 marbleStatueLook(coreimage::sample_t image, coreimage::sample_t softImage,
                                        coreimage::sample_t matte, float3 settings, float3 subject,
                                        coreimage::destination destination) {
    const float coverage = studioPersonAlpha(matte);
    if (coverage <= 0.0f) { return image; }
    const float luma = lookedLuma(displayColor(image));
    const float soft = lookedLuma(displayColor(softImage));
    const float shape = pow(clamp(mix(soft, luma, 0.68f), 0.0f, 1.0f), mix(0.78f, 1.35f, settings.x));
    const float relief = clamp(luma - soft, -0.09f, 0.09f) * (0.36f + settings.x * 0.77f);
    const float3 ivory = float3(0.98f, 0.96f, 0.92f) * (0.26f + 0.74f * shape);
    const float3 graphite = float3(0.75f, 0.80f, 0.86f) * (0.026f + 0.65f * shape);
    float3 stone = mix(ivory, graphite, settings.y) + relief;

    if (settings.z > 0.0f) {
        const float2 p = (destination.coord() - subject.xy) / subject.z;
        const float fold = marbleNoise(p * 4.7f + float2(7.1f, 2.4f));
        const float grain = marbleNoise(p * 22.0f + float2(0.0f, 4.0f));
        const float route = p.x * 0.72f + p.y * 1.07f + fold * 0.39f + grain * 0.039f;
        const float seam = abs(sin(25.0f * route));
        const float core = 1.0f - smoothstep(0.025f, 0.15f, seam);
        const float rim = 1.0f - smoothstep(0.13f, 0.49f, seam);
        const float veins = (0.73f * core + 0.27f * rim) * (0.22f + 0.78f * grain);
        const float3 mineral = mix(float3(-0.34f, -0.30f, -0.26f), float3(0.38f, 0.37f, 0.32f), settings.y);
        stone += mineral * veins * settings.z * (0.48f + 0.52f * shape);
    }
    return mix(image, lookOutput(stone, image.a), coverage);
}

// settings: x = polish, y = patina, z = surface detail. subject: xy = anchor on the body, z = texture scale.
[[stitchable]] float4 bronzeStatueLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                                       coreimage::sample_t broadImage, coreimage::sample_t matte,
                                       float3 settings, float3 subject, coreimage::destination destination) {
    const float coverage = studioPersonAlpha(matte);
    if (coverage <= 0.0f) { return image; }

    const float luma = lookedLuma(displayColor(image));
    const float closeLuma = lookedLuma(displayColor(closeImage));
    const float broadLuma = lookedLuma(displayColor(broadImage));
    const float relief = clamp(luma - closeLuma, -0.12f, 0.12f);
    const float tone = clamp(closeLuma + relief * mix(0.3f, 1.5f, settings.z), 0.0f, 1.0f);
    const float shape = (closeLuma - broadLuma) / max(broadLuma, 0.16f);
    const float crease = smoothstep(0.02f, 0.25f, -shape);
    const float peak = smoothstep(0.02f, 0.25f, shape);

    // Cast bronze: near-black brown in shadow, warm bronze midtones, pale gold where the light hits.
    const float metalTone = pow(tone, mix(1.0f, 1.45f, settings.x));
    const float3 shadow = float3(0.10f, 0.062f, 0.034f);
    const float3 middle = float3(0.62f, 0.41f, 0.21f);
    const float3 lit = float3(0.93f, 0.76f, 0.50f);
    float3 color = metalTone < 0.5f ? mix(shadow, middle, metalTone * 2.0f)
        : mix(middle, lit, (metalTone - 0.5f) * 2.0f);

    // Patina collects in the creases between muscles, in uneven patches.
    const float2 p = (destination.coord() - subject.xy) / subject.z;
    const float patches = marbleNoise(p * 5.3f + float2(3.7f, 1.9f)) * 0.65f + marbleNoise(p * 17.0f) * 0.35f;
    const float patina = settings.y * clamp(crease * smoothstep(0.25f, 0.6f, patches + crease * 0.25f)
        + 0.5f * (1.0f - smoothstep(0.12f, 0.42f, tone)) * smoothstep(0.55f, 0.8f, patches), 0.0f, 1.0f);
    const float3 verdigris = mix(float3(0.17f, 0.28f, 0.23f), float3(0.42f, 0.64f, 0.55f), tone);
    color = mix(color, verdigris, patina * 0.85f);

    // Polished highlights on the muscle peaks. Patina stays matte.
    const float shine = smoothstep(mix(0.82f, 0.6f, settings.x), 0.98f, tone) * (0.45f + 0.55f * peak) * (1.0f - patina);
    color = mix(color, float3(1.0f, 0.93f, 0.78f), shine * (0.3f + 0.6f * settings.x));
    color += relief * settings.z * 0.2f;
    return mix(image, lookOutput(color, image.a), coverage);
}

// Chroma that gives a color the hue and relative saturation of `pigment` at brightness `luma`.
static float3 pigmentChroma(float3 pigment, float luma) {
    const float level = lookedLuma(pigment);
    return (pigment - level) / max(level, 0.01f) * luma;
}

static float filmCurve(float x, float amount) {
    const float clamped = clamp(x, 0.0f, 1.0f);
    return mix(clamped, clamped * clamped * (3.0f - 2.0f * clamped), amount);
}

static float filmGrain(float2 pixel, float phase, float spacing) {
    const uint2 cell = uint2(max(pixel, 0.0f) / spacing);
    const uint seed = uint(phase + 8192.0f);
    return flashGrain(cell, seed) * 0.73f + flashGrain(cell / 2u, seed + 29u) * 0.27f;
}

static float filmVignette(float2 pixel, float4 frame, float strength) {
    const float2 centered = (pixel / max(frame.zw, float2(1.0f)) - 0.5f) * float2(1.15f, 1.0f);
    return 1.0f - strength * smoothstep(0.3f, 0.8f, length(centered));
}

// settings: x = polish, y = edge light, z = surface detail, w = gold lines (Black Gold only).
[[stitchable]] float4 onyxLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                               coreimage::sample_t lineImage, coreimage::sample_t midImage,
                               coreimage::sample_t edges, coreimage::sample_t matte, float4 settings) {
    const float coverage = studioPersonAlpha(matte);
    if (coverage <= 0.0f) { return image; }

    const float luma = lookedLuma(displayColor(image));
    const float closeLuma = lookedLuma(displayColor(closeImage));
    const float relief = clamp(luma - closeLuma, -0.1f, 0.1f);
    const float tone = clamp(closeLuma + relief * mix(0.2f, 1.2f, settings.z), 0.0f, 1.0f);

    // Polished black stone: the body's shading survives as a dim sheen.
    float3 color = mix(float3(0.018f, 0.018f, 0.022f), float3(0.25f, 0.245f, 0.26f), pow(tone, 1.35f));
    // Sharp reflections where the light hits, as on polished stone.
    const float reflection = smoothstep(mix(0.86f, 0.6f, settings.x), 0.98f, tone);
    color += float3(0.80f, 0.84f, 0.90f) * reflection * (0.35f + 0.6f * settings.x);
    // Light catching the edge of each muscle.
    const float rim = smoothstep(0.04f, 0.25f, edges.r) * smoothstep(0.12f, 0.45f, closeLuma);
    color += float3(0.70f, 0.74f, 0.82f) * rim * settings.y * 0.75f;

    if (settings.w > 0.0f) {
        // Thin gold in the separations: places darker than their surroundings at line scale.
        const float lineLuma = lookedLuma(displayColor(lineImage));
        const float midLuma = lookedLuma(displayColor(midImage));
        const float valley = (midLuma - lineLuma) / max(midLuma, 0.12f);
        const float gold = smoothstep(mix(0.14f, 0.05f, settings.w), mix(0.24f, 0.12f, settings.w), valley)
            * smoothstep(0.05f, 0.18f, midLuma);
        const float3 goldColor = mix(float3(0.50f, 0.32f, 0.07f), float3(1.0f, 0.84f, 0.42f),
                                     smoothstep(0.08f, 0.6f, midLuma));
        color = mix(color, goldColor, gold);
    }
    return mix(image, lookOutput(color, image.a), coverage);
}

// settings: x = grade strength, y = teal, z = contrast.
[[stitchable]] float4 blockbusterLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                                      coreimage::sample_t broadImage, coreimage::sample_t matte, float3 settings) {
    const float3 base = displayColor(image);
    const float3 close = displayColor(closeImage);
    const float luma = lookedLuma(base);
    const float person = studioPersonAlpha(matte);
    const float skin = max(stageSkinKey(base), 0.85f * stageSkinKey(close));
    const float closeLuma = lookedLuma(close);
    const float broadLuma = lookedLuma(displayColor(broadImage));
    const float shape = clamp((closeLuma - broadLuma) / max(broadLuma, 0.16f) * 1.4f, -0.25f, 0.28f);
    float tone = filmCurve(luma, 0.25f + 0.55f * settings.z);
    tone = clamp(tone * (1.0f + shape * settings.z * person * 0.7f), 0.0f, 1.0f);

    const float3 chroma = base - luma;
    // The world: muted, teal in the shadows, warm-neutral in the highlights.
    const float3 tint = mix(float3(-0.05f, 0.022f, 0.055f), float3(0.03f, 0.01f, -0.035f), smoothstep(0.12f, 0.85f, tone))
        * (0.4f + 1.2f * settings.y);
    const float3 world = float3(tone) + chroma * 0.5f + tint;
    // You: warm bronze skin, while clothes and hair keep their color.
    const float3 bronze = pigmentChroma(float3(1.0f, 0.64f, 0.38f), tone) * 0.55f + chroma * 0.35f;
    const float3 body = float3(tone) + mix(chroma * 1.1f, bronze, skin * 0.8f) + float3(0.012f, 0.004f, -0.012f);
    return lookOutput(mix(base, mix(world, body, person), settings.x), image.a);
}

// settings: x = body color, y = background darkness, z = contrast.
[[stitchable]] float4 colorPopLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                                   coreimage::sample_t matte, float3 settings) {
    const float3 base = displayColor(image);
    const float luma = lookedLuma(base);
    const float person = smoothstep(0.3f, 0.85f, matte.r);
    const float skin = max(stageSkinKey(base), 0.85f * stageSkinKey(displayColor(closeImage)));
    const float mono = filmCurve(luma, 0.3f + 0.5f * settings.z) * (1.0f - 0.6f * settings.y);
    const float tone = filmCurve(luma, 0.15f + 0.35f * settings.z);
    const float3 tan = pigmentChroma(float3(1.0f, 0.66f, 0.42f), tone) * 0.35f * settings.x * skin;
    const float3 body = float3(tone) + (base - luma) * (1.0f + 0.4f * settings.x) + tan;
    return lookOutput(mix(float3(mono), body, person), image.a);
}

// settings: x = grit, y = bronze, z = grain, w = grain phase. frame: origin and size.
[[stitchable]] float4 spartanLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                                  coreimage::sample_t broadImage, coreimage::sample_t matte,
                                  float4 settings, float4 frame, coreimage::destination destination) {
    const float3 base = displayColor(image);
    const float3 close = displayColor(closeImage);
    const float luma = lookedLuma(base);
    const float person = studioPersonAlpha(matte);
    const float skin = person * max(stageSkinKey(base), 0.85f * stageSkinKey(close));
    const float closeLuma = lookedLuma(close);
    const float broadLuma = lookedLuma(displayColor(broadImage));
    // Hard definition at muscle scale (not skin texture), strongest on the body.
    const float shape = clamp((closeLuma - broadLuma) / max(broadLuma, 0.16f) * 1.8f, -0.35f, 0.38f);
    float tone = luma * (1.0f + shape * settings.x * (0.45f + 0.55f * person));
    // Crushed shadows and a hard film curve.
    tone = filmCurve(pow(clamp(tone, 0.0f, 1.0f), 1.0f + 0.45f * settings.x), 0.35f + 0.45f * settings.x);

    // Muted color that leans to a dusty sepia-bronze.
    const float3 dark = float3(0.07f, 0.055f, 0.045f);
    const float3 middle = float3(0.58f, 0.45f, 0.32f);
    const float3 light = float3(0.96f, 0.90f, 0.78f);
    const float3 ramp = tone < 0.5f ? mix(dark, middle, tone * 2.0f) : mix(middle, light, (tone - 0.5f) * 2.0f);
    float3 color = mix(float3(tone) + (base - luma) * 0.35f, ramp, 0.55f);
    // Skin goes a deeper bronze.
    color = mix(color, float3(tone) + pigmentChroma(float3(0.95f, 0.6f, 0.36f), tone) * 0.5f, skin * settings.y);

    const float2 pixel = destination.coord() - frame.xy;
    color *= filmVignette(pixel, frame, 0.35f * settings.x);
    if (settings.z > 0.0f) {
        const float spacing = max(1.0f, min(frame.z, frame.w) / 900.0f);
        color += filmGrain(pixel, settings.w, spacing) * settings.z * (0.05f + 0.12f * (1.0f - abs(2.0f * tone - 1.0f)));
    }
    return lookOutput(color, image.a);
}

// settings: x = fade, y = warmth, z = grain, w = grain phase. frame: origin and size.
[[stitchable]] float4 goldenEraLook(coreimage::sample_t image, coreimage::sample_t haloImage,
                                    coreimage::sample_t closeImage, coreimage::sample_t matte,
                                    float4 settings, float4 frame, coreimage::destination destination) {
    const float3 base = displayColor(image);
    const float person = studioPersonAlpha(matte);
    const float skin = person * max(stageSkinKey(base), 0.85f * stageSkinKey(displayColor(closeImage)));
    // Film color: rich reds and oranges, olive greens, blues pulled toward a soft cyan.
    float3 color = float3(base.r * 1.03f + 0.02f, base.g * 0.98f + 0.012f, base.b * 0.86f + 0.035f);
    const float luma = lookedLuma(color);
    color = luma + (color - luma) * 1.08f;
    // A warm cast, strongest in the midtones, and a golden tan on the skin.
    color += float3(0.045f, 0.015f, -0.045f) * settings.y * (0.5f + 0.5f * (1.0f - abs(2.0f * luma - 1.0f)));
    color += pigmentChroma(float3(1.0f, 0.68f, 0.40f), luma) * 0.18f * skin * settings.y;
    // Faded, warm blacks and soft highlights.
    const float3 lift = float3(0.085f, 0.065f, 0.045f) * settings.x;
    color = lift + color * (1.0f - lift - 0.05f * settings.x);
    // Halation: bright areas bleed a warm red glow, as on old film.
    color += displayColor(haloImage) * float3(1.0f, 0.42f, 0.2f) * 0.3f;

    const float2 pixel = destination.coord() - frame.xy;
    color *= filmVignette(pixel, frame, 0.22f);
    if (settings.z > 0.0f) {
        const float spacing = max(1.0f, min(frame.z, frame.w) / 800.0f);
        color += filmGrain(pixel, settings.w, spacing) * settings.z * (0.045f + 0.1f * (1.0f - abs(2.0f * luma - 1.0f)));
    }
    return lookOutput(color, image.a);
}

// settings: x = background darkness, y = heat (red to orange), z = contrast.
[[stitchable]] float4 crimsonLook(coreimage::sample_t image, coreimage::sample_t matte, float3 settings) {
    const float luma = lookedLuma(displayColor(image));
    const float person = studioPersonAlpha(matte);
    const float tone = filmCurve(luma, 0.3f + 0.5f * settings.z);
    // You, lit hot: black, deep red, red-orange, then pale gold in the brightest light.
    const float3 deepRed = float3(0.42f, 0.03f, 0.04f);
    const float3 hot = mix(float3(0.82f, 0.10f, 0.07f), float3(1.0f, 0.42f, 0.12f), settings.y);
    float3 body;
    if (tone < 0.35f) {
        body = mix(float3(0.03f, 0.0f, 0.005f), deepRed, tone / 0.35f);
    } else if (tone < 0.75f) {
        body = mix(deepRed, hot, (tone - 0.35f) / 0.4f);
    } else {
        body = mix(hot, float3(1.0f, 0.9f, 0.68f), (tone - 0.75f) / 0.25f);
    }
    // The room sinks into deep red darkness.
    const float3 room = float3(0.40f, 0.025f, 0.035f) * pow(tone, 1.2f) * (1.0f - 0.75f * settings.x)
        + float3(0.02f, 0.0f, 0.004f);
    return lookOutput(mix(room, body, person), image.a);
}

// settings: x = depth, y = undertone (warm to cool), z = sheen.
[[stitchable]] float4 skinToneLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                                   coreimage::sample_t broadImage, coreimage::sample_t matte, float3 settings) {
    const float person = studioPersonAlpha(matte);
    if (person <= 0.0f || settings.x <= 0.0f) { return image; }

    const float3 base = displayColor(image);
    const float3 close = displayColor(closeImage);
    const float3 broad = displayColor(broadImage);
    const float luma = lookedLuma(base);
    const float closeLuma = lookedLuma(close);
    const float broadLuma = lookedLuma(broad);
    const float closeSkin = stageSkinKey(close);
    const float spread = max(base.r, max(base.g, base.b)) - min(base.r, min(base.g, base.b));
    // Highlights with little color are shine on the skin.
    const float specular = (1.0f - smoothstep(0.02f, 0.12f, spread)) * smoothstep(0.03f, 0.14f, luma - closeLuma);
    // The blurred skin key fills small gaps (bright spots, shadowed creases) so the tone stays even.
    const float coverage = person * max(max(stageSkinKey(base), 0.9f * closeSkin),
                                        max(0.8f * stageSkinKey(broad) * smoothstep(0.5f, 0.9f, matte.r),
                                            0.6f * specular * closeSkin));
    if (coverage <= 0.0f) { return image; }

    // Darken by a constant ratio so every shadow, highlight and pore keeps its relative contrast.
    const float darken = mix(1.0f, 0.42f, settings.x);
    const float lift = smoothstep(0.05f, 0.3f, (luma - broadLuma) / max(broadLuma, 0.16f)) * smoothstep(0.35f, 0.8f, luma);
    // Shine keeps more of its brightness, as on real darker skin.
    const float shine = clamp(specular + lift * 0.6f, 0.0f, 1.0f) * settings.z;
    const float newLuma = luma * mix(darken, mix(darken, 1.0f, 0.7f), shine);

    // Replace the broad skin color with the new complexion, but keep the fine color variation
    // (blush, veins, shadows) on top so it doesn't look painted.
    const float3 pigment = mix(float3(0.62f, 0.42f, 0.28f), float3(0.46f, 0.33f, 0.28f), settings.y);
    const float3 ownChroma = base - luma;
    const float3 fineChroma = ownChroma - (close - closeLuma);
    const float3 newChroma = mix(ownChroma * darken, pigmentChroma(pigment, newLuma) + fineChroma * darken,
                                 smoothstep(0.0f, 0.6f, settings.x)) * (1.0f - 0.6f * shine);
    return mix(image, lookOutput(float3(newLuma) + newChroma, image.a), coverage);
}

// settings: x = line weight, y = shading, z = muscle lines.
[[stitchable]] float4 animeBodyLook(coreimage::sample_t paint, coreimage::sample_t flatImage,
                                    coreimage::sample_t midImage, coreimage::sample_t regionImage,
                                    coreimage::sample_t edges, coreimage::sample_t matte,
                                    coreimage::sample_t matteSoft, float3 settings) {
    const float3 flat = displayColor(flatImage);
    const float3 region = displayColor(regionImage);
    const float flatLuma = lookedLuma(flat);
    const float regionLuma = lookedLuma(region);
    const float person = studioPersonAlpha(matte);
    const float skin = person * smoothstep(0.08f, 0.35f, max(stageSkinKey(flat), stageSkinKey(region)));

    // Cel shading, judged against the surrounding area so the shadow shapes follow each muscle's form.
    const float ratio = flatLuma / max(regionLuma, 0.06f);
    const float cut = mix(0.80f, 0.93f, settings.y);
    const float lit = smoothstep(cut - 0.025f, cut + 0.025f, ratio) * smoothstep(0.07f, 0.12f, flatLuma);
    const float deep = max(1.0f - smoothstep(cut - 0.245f, cut - 0.195f, ratio), 1.0f - smoothstep(0.04f, 0.07f, flatLuma));
    const float shineSpot = smoothstep(1.16f, 1.2f, ratio) * smoothstep(0.5f, 0.56f, flatLuma);

    // Skin: flat colors in the person's own skin tone, with a light, a shadow and a deep shadow.
    const float skinLevel = clamp(regionLuma * 1.12f + 0.05f, 0.25f, 0.92f);
    const float3 skinLit = float3(skinLevel)
        + (flat - flatLuma) * clamp(skinLevel / max(flatLuma, 0.05f), 0.5f, 1.6f) * 1.15f;
    const float3 skinShadow = skinLit * mix(float3(0.80f, 0.66f, 0.70f), float3(0.70f, 0.55f, 0.62f), settings.y);
    float3 skinColor = mix(skinShadow, skinLit, lit);
    skinColor = mix(skinColor, skinLit * float3(0.52f, 0.38f, 0.45f), deep);
    skinColor = mix(skinColor, skinLit + (1.0f - skinLit) * 0.45f, shineSpot);

    // Everything else: posterized, a little more saturated, cool shadows and warm lights.
    const float bands = flatLuma * 4.0f;
    const float tone = mix(flatLuma, (floor(bands) + smoothstep(0.42f, 0.58f, fract(bands))) / 4.0f, 0.75f);
    float3 color = float3(tone) + (flat - flatLuma) * 1.25f
        + mix(float3(0.01f, 0.02f, 0.05f), float3(0.05f, 0.03f, -0.01f), tone) * 0.6f;
    color = mix(color, skinColor, skin);

    // Lines: a bold outline around the body, finer lines for features and folds, muscle lines on skin.
    const float outline = smoothstep(0.15f, 0.4f, matteSoft.r) * (1.0f - smoothstep(0.6f, 0.85f, matteSoft.r));
    const float cutoff = mix(0.1f, 0.04f, settings.x) * mix(1.8f, 1.0f, person);
    const float feature = smoothstep(cutoff, cutoff * 2.2f, edges.r) * (1.0f - 0.5f * skin);
    if (settings.z > 0.0f) {
        const float midLuma = lookedLuma(displayColor(midImage));
        const float valley = (midLuma - flatLuma) / max(midLuma, 0.1f);
        const float muscle = smoothstep(mix(0.2f, 0.08f, settings.z), mix(0.3f, 0.15f, settings.z), valley) * skin;
        color = mix(color, skinLit * float3(0.32f, 0.2f, 0.24f), muscle * 0.85f);
    }
    color = mix(color, float3(0.07f, 0.05f, 0.09f), max(outline * step(0.01f, settings.x), feature) * 0.92f);
    return lookOutput(color, paint.a);
}

static float absEdge(float distance, float width) {
    return smoothstep(0.0f, width, distance);
}

// Height of an idealized abdominal wall: 1 on the muscle, dipping toward 0 in the grooves.
// u runs across the target (-1 to 1), down runs from its top (0) to its bottom (1).
// aspect turns distances across into the same units as distances down.
static float absHeight(float u, float down, float rows, float aspect, float soft) {
    const float side = u < 0.0f ? -1.0f : 1.0f;
    const float across = abs(u);
    // Outer edge of the six-pack: wide under the ribs, narrower toward the hips, bowing out in the middle.
    const float edge = mix(0.80f, 0.56f, down) + 0.05f * sin(3.14159f * down);
    const float inside = (edge - across) * aspect;

    // Lines between the blocks, slightly uneven like real ones, only across the six-pack itself.
    const float top = 0.04f;
    const float span = 0.62f / rows;
    float lines = 1.0f;
    for (int k = 1; k <= 4; k++) {
        const float index = float(k);
        if (index > rows) { break; }
        const float y = top + index * span - 0.03f * across
            + 0.012f * sin(index * 2.3f + side * 1.7f) + 0.005f * sin(across * 9.0f + index);
        lines = min(lines, absEdge(abs(down - y), soft));
    }
    float height = mix(1.0f, lines, smoothstep(-0.5f * soft, soft, inside));
    // The center line, fading below the navel.
    height = min(height, mix(absEdge(across * aspect, soft * 0.8f), 1.0f, smoothstep(0.7f, 1.0f, down) * 0.6f));
    // The outer edge, where the six-pack meets the obliques, fading toward the hips.
    height = min(height, mix(absEdge(abs(inside), soft * 1.3f), 1.0f, smoothstep(0.7f, 0.9f, down)));
    // V lines running from the hips down toward the center.
    const float2 point = float2(across * aspect, down);
    const float2 start = float2(0.78f * aspect, 0.62f);
    const float2 direction = float2(0.30f * aspect, 1.02f) - start;
    const float along = clamp(dot(point - start, direction) / dot(direction, direction), 0.0f, 1.0f);
    const float vLine = absEdge(length(point - (start + direction * along)), soft * 1.2f);
    return min(height, mix(1.0f, vLine, smoothstep(0.5f, 0.62f, down)));
}

// target: center and half size in pixels. settings: x = strength, y = cut depth, z = rows of blocks.
[[stitchable]] float4 absLook(coreimage::sample_t image, coreimage::sample_t closeImage, float4 target,
                              float4 settings, coreimage::destination destination) {
    const float2 local = (destination.coord() - target.xy) / max(target.zw, float2(1.0f));
    const float down = (1.0f - local.y) * 0.5f;
    const float fade = smoothstep(0.0f, 0.1f, down) * smoothstep(0.0f, 0.12f, 1.0f - down)
        * (1.0f - smoothstep(0.85f, 1.0f, abs(local.x)));
    if (fade <= 0.0f) { return image; }
    const float3 base = displayColor(image);
    const float skin = smoothstep(0.08f, 0.35f, max(stageSkinKey(base), stageSkinKey(displayColor(closeImage))));
    const float weight = settings.x * fade * skin;
    if (weight <= 0.0f) { return image; }

    const float aspect = target.z / max(2.0f * target.w, 1.0f);
    const float rows = clamp(settings.z, 2.0f, 4.0f);
    const float soft = mix(0.075f, 0.042f, settings.y);
    const float u = local.x;
    const float height = absHeight(u, down, rows, aspect, soft);
    const float delta = 0.006f;
    const float slopeDown = (absHeight(u, down + delta, rows, aspect, soft)
        - absHeight(u, down - delta, rows, aspect, soft)) / (2.0f * delta);
    const float acrossDelta = delta / max(aspect, 0.05f);
    const float slopeAcross = (absHeight(u + acrossDelta, down, rows, aspect, soft)
        - absHeight(u - acrossDelta, down, rows, aspect, soft)) / (2.0f * delta);

    // Light from above and in front, like a ceiling light: the top of each block catches it,
    // the bottom falls into shadow, and the grooves stay dark.
    const float relief = mix(0.012f, 0.03f, settings.y);
    const float gx = slopeAcross * relief;
    const float gy = slopeDown * relief;
    const float lit = (0.8f + 0.6f * gy) / (0.8f * sqrt(1.0f + gx * gx + gy * gy)) - 1.0f;
    const float occlusion = (height - 1.0f) * mix(0.12f, 0.3f, settings.y);
    const float shade = clamp(clamp(lit, -0.5f, 0.3f) * 0.7f + occlusion, -0.65f, 0.25f) * weight;
    const float luma = lookedLuma(base);
    // Skin turns slightly warmer and richer in shadow, as light scatters under it.
    const float3 chroma = (base - luma) * (1.0f + shade) * (1.0f + max(-shade, 0.0f) * 0.5f);
    return lookOutput(float3(luma * (1.0f + shade)) + chroma, image.a);
}
