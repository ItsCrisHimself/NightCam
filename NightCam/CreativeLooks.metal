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

// settings: x = fullness, y = flush, z = veins.
[[stitchable]] float4 pumpLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                               coreimage::sample_t broadImage, coreimage::sample_t fineImage,
                               coreimage::sample_t matte, float3 settings) {
    const float person = studioPersonAlpha(matte);
    if (person <= 0.0f) { return image; }

    const float3 base = displayColor(image);
    const float3 close = displayColor(closeImage);
    const float luma = lookedLuma(base);
    const float closeLuma = lookedLuma(close);
    const float closeSkin = stageSkinKey(close);
    const float coverage = person * max(stageSkinKey(base), 0.8f * closeSkin);
    if (coverage <= 0.0f) { return image; }

    const float3 broad = displayColor(broadImage);
    const float broadLuma = lookedLuma(broad);
    const float surface = closeSkin * stageSkinKey(broad) * smoothstep(0.5f, 0.9f, matte.r);
    // Muscle-scale shape: lit muscle bellies stand out from the separations around them.
    const float band = closeLuma - broadLuma;
    const float shape = band / max(broadLuma, 0.16f);
    const float full = settings.x * surface * smoothstep(0.006f, 0.03f, abs(band));
    const float belly = smoothstep(0.0f, 0.3f, shape);
    const float groove = smoothstep(0.0f, 0.3f, -shape);
    float tone = luma * (1.0f + clamp(shape * 1.5f, -0.3f, 0.32f) * full);
    // A fuller muscle catches a broader, softer highlight.
    tone += (1.0f - tone) * belly * full * 0.1f;

    // Veins and striations: thin ridges and grooves finer than the muscle shape.
    if (settings.z > 0.0f) {
        const float vein = lookedLuma(displayColor(fineImage)) - closeLuma;
        const float thin = smoothstep(0.005f, 0.018f, abs(vein)) * (1.0f - smoothstep(0.09f, 0.16f, abs(vein)));
        tone += clamp(vein, -0.08f, 0.08f) * thin * settings.z * surface * 1.6f;
    }
    tone = clamp(tone, 0.0f, 1.0f);

    // Flush: more blood in the skin, strongest in the midtones and warmest in the separations.
    const float flush = settings.y * (1.0f - smoothstep(0.55f, 0.95f, luma));
    const float3 chroma = (base - luma) * (1.0f + 0.4f * flush + 0.3f * groove * full)
        + float3(0.05f, -0.025f, -0.012f) * flush * (0.6f + 0.4f * groove);
    const float3 color = float3(tone) + chroma * clamp(tone / max(luma, 0.05f), 0.6f, 1.5f);
    return mix(image, lookOutput(color, image.a), coverage);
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

static float2 leafPoint(float2 cell) {
    return float2(marbleHash(cell), marbleHash(cell + float2(41.3f, 17.9f)));
}

// Distance to the nearest seam between irregular sheets: 0 on a seam, larger toward a sheet's middle.
static float leafSeam(float2 position) {
    const float2 cell = floor(position);
    const float2 offset = fract(position);
    float first = 8.0f;
    float second = 8.0f;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            const float2 neighbor = float2(float(x), float(y));
            const float2 toPoint = neighbor + 0.15f + 0.7f * leafPoint(cell + neighbor) - offset;
            const float squared = dot(toPoint, toPoint);
            if (squared < first) {
                second = first;
                first = squared;
            } else if (squared < second) {
                second = squared;
            }
        }
    }
    return sqrt(second) - sqrt(first);
}

// settings: x = coverage, y = shine, z = crinkle. inset: the person matte blurred, so it falls off near the outline.
[[stitchable]] float4 goldLeafLook(coreimage::sample_t image, coreimage::sample_t closeImage,
                                   coreimage::sample_t broadImage, coreimage::sample_t matte,
                                   coreimage::sample_t inset, float3 settings, float3 subject,
                                   coreimage::destination destination) {
    const float person = studioPersonAlpha(matte);
    if (person <= 0.0f) { return image; }

    const float3 base = displayColor(image);
    const float3 close = displayColor(closeImage);
    const float skin = smoothstep(0.12f, 0.45f, max(stageSkinKey(base), stageSkinKey(close)));
    if (skin <= 0.0f) { return image; }

    const float luma = lookedLuma(base);
    const float closeLuma = lookedLuma(close);
    const float broadLuma = lookedLuma(displayColor(broadImage));
    const float crease = smoothstep(0.03f, 0.3f, -(closeLuma - broadLuma) / max(broadLuma, 0.16f));

    // Leaf is laid in irregular sheets with ragged edges. It tears at the seams, near the outline
    // and in the deepest creases, where the skin shows through.
    const float2 p = (destination.coord() - subject.xy) / subject.z;
    const float torn = marbleNoise(p * 31.0f) * 0.6f + marbleNoise(p * 83.0f + 7.0f) * 0.4f;
    const float2 warp = float2(marbleNoise(p * 3.1f + 11.0f), marbleNoise(p * 3.1f + 23.0f)) - 0.5f;
    const float seam = leafSeam(p * 7.0f + warp * 0.8f);
    const float seamWidth = mix(0.16f, 0.015f, settings.x) * (0.5f + torn);
    const float seamBare = 1.0f - smoothstep(seamWidth, seamWidth + 0.02f, seam);
    const float edge = inset.r + (torn - 0.5f) * 0.12f;
    const float edgeBare = 1.0f - smoothstep(mix(0.92f, 0.55f, settings.x), mix(0.97f, 0.62f, settings.x), edge);
    const float creaseBare = smoothstep(mix(0.1f, 0.6f, settings.x), mix(0.2f, 0.75f, settings.x),
                                        crease + (torn - 0.5f) * 0.2f);
    const float leaf = 1.0f - max(seamBare, max(edgeBare, creaseBare));
    if (leaf <= 0.0f) { return image; }

    // Thin leaf follows the skin's shape but reflects like metal, with fine crinkles catching the light.
    const float relief = clamp(luma - closeLuma, -0.12f, 0.12f);
    const float crinkle = (marbleNoise(p * 70.0f) - 0.5f) * 0.65f + (marbleNoise(p * 170.0f + 5.0f) - 0.5f) * 0.35f;
    const float tone = clamp(closeLuma + relief * 1.2f + crinkle * settings.z * (0.12f + 0.35f * closeLuma), 0.0f, 1.0f);
    const float reflected = pow(tone, mix(1.1f, 1.7f, settings.y));
    const float3 deep = float3(0.24f, 0.14f, 0.035f);
    const float3 gold = float3(0.86f, 0.63f, 0.24f);
    const float3 bright = float3(1.0f, 0.95f, 0.74f);
    float3 color = reflected < 0.55f ? mix(deep, gold, reflected / 0.55f)
        : mix(gold, bright, (reflected - 0.55f) / 0.45f);
    const float glint = smoothstep(mix(0.9f, 0.7f, settings.y), 1.0f, tone + crinkle * settings.z * 0.25f);
    color += float3(1.0f, 0.95f, 0.8f) * glint * settings.y * 0.35f;
    return mix(image, lookOutput(color, image.a), person * skin * leaf);
}
