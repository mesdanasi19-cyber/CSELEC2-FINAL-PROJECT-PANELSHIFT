#version 460 core

// Subtle contrast-adaptive sharpening (CAS-style unsharp mask) for comic pages.
//
// Used through ImageFilter.shader: Flutter binds the filtered content to the
// first sampler (uTexture); uSize is the size of that content in the pixels the
// filter runs in, set from Dart (float uniforms 0 and 1).
//
// Why it is safe for line art and screentones:
//  - The sharpening weight is derived from the headroom of the local luma range
//    (min(mn, 1 - mx) / mx, as in AMD CAS). Pure black ink on white paper has no
//    headroom, so hard line art gets a weight of ~0 and is left alone; only
//    soft, mid-tone edges (blurry scaling) are sharpened.
//  - The weight fades out again in very high local contrast (kContrastFadeLo..Hi),
//    which is where screentone dots and hatching would otherwise be amplified.
//  - The weight is capped at a small value (kMaxWeight), and the result is
//    clamped to the min/max of the sampled neighbourhood per channel, so it can
//    never overshoot and create halos around edges.

#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform sampler2D uTexture;

out vec4 fragColor;

// 0 = weakest, 1 = strongest. Kept low on purpose: this is a "crisper", not a
// "processed", look.
const float kSharpness = 0.45;
// Upper bound for the (negative-lobe) neighbour weight. CAS peak is
// -1/mix(8, 5, kSharpness) ~ -0.15; this keeps it in a gentle range.
const float kMaxWeight = 0.16;
// Local luma contrast range over which sharpening fades out completely.
const float kContrastFadeLo = 0.55;
const float kContrastFadeHi = 0.90;

float luma(vec3 c) {
  return dot(c, vec3(0.299, 0.587, 0.114));
}

void main() {
  vec2 px = 1.0 / uSize;
  vec2 halfPx = 0.5 * px;
  vec2 uv = clamp(FlutterFragCoord().xy * px, halfPx, 1.0 - halfPx);

  // Cross-shaped neighbourhood, UVs clamped so edge pixels never read outside
  // the layer.
  vec4 c = texture(uTexture, uv);
  vec3 a = texture(uTexture, clamp(uv + vec2(0.0, -px.y), halfPx, 1.0 - halfPx)).rgb;
  vec3 b = texture(uTexture, clamp(uv + vec2(-px.x, 0.0), halfPx, 1.0 - halfPx)).rgb;
  vec3 d = texture(uTexture, clamp(uv + vec2(px.x, 0.0), halfPx, 1.0 - halfPx)).rgb;
  vec3 e = texture(uTexture, clamp(uv + vec2(0.0, px.y), halfPx, 1.0 - halfPx)).rgb;

  // Per-channel range of the neighbourhood (used to clamp the result).
  vec3 mnRgb = min(min(min(a, b), min(d, e)), c.rgb);
  vec3 mxRgb = max(max(max(a, b), max(d, e)), c.rgb);

  // One weight for all channels, driven by luma, so hue does not shift.
  float lc = luma(c.rgb);
  float la = luma(a);
  float lb = luma(b);
  float ld = luma(d);
  float le = luma(e);
  float mn = min(min(min(la, lb), min(ld, le)), lc);
  float mx = max(max(max(la, lb), max(ld, le)), lc);

  // Contrast-adaptive amount: little headroom (near black / near white
  // extremes) -> little sharpening.
  float amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, 1.0e-4), 0.0, 1.0));
  // Fade out in very high local contrast (screentones, dense hatching).
  amp *= 1.0 - smoothstep(kContrastFadeLo, kContrastFadeHi, mx - mn);

  float peak = -1.0 / mix(8.0, 5.0, kSharpness);
  // peak is negative; w is the (negative) neighbour weight, limited in size.
  float w = max(amp * peak, -kMaxWeight);

  // Unsharp-style resolve: (w * neighbours + centre) / (1 + 4w).
  vec3 sharpened = (w * (a + b + d + e) + c.rgb) / (1.0 + 4.0 * w);
  sharpened = clamp(sharpened, mnRgb, mxRgb);

  // Alpha and premultiplication are untouched: the page layer is opaque.
  fragColor = vec4(sharpened, c.a);
}
