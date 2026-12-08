// SeaColor.shader — 海色底（depth_draw_never 与地图 quad 同渲染队列）
// ⚠️ 必须与地图 quad 同队列（depth_draw_never），否则不透明底会盖住地图
// ⚠️ sea_color 填「显示色」(sRGB 0-1)；末尾逆变换抵消引擎的 ACES + sRGB 输出
//    （与 ParadoxMapV4.shader 同一套色彩补偿，2026-09-12 实测）
shader_type spatial;
render_mode shading_model_unlit, cull_disabled, depth_draw_never;

uniform vec4 sea_color = vec4(0.61, 0.72, 0.83, 1.0);

vec3 srgb_to_linear(vec3 c) {
    vec3 lo = c / 12.92;
    vec3 hi = pow((c + 0.055) / 1.055, vec3(2.4));
    return mix(lo, hi, step(vec3(0.04045), c));
}

vec3 aces_inverse(vec3 y) {
    vec3 A = vec3(2.51) - y * 2.43;
    vec3 B = vec3(0.03) - y * 0.59;
    vec3 C = -y * 0.14;
    vec3 disc = sqrt(max(B * B - 4.0 * A * C, vec3(0.0)));
    return clamp((-B + disc) / (2.0 * A), vec3(0.0), vec3(1.0));
}

void fragment() {
    ALBEDO = aces_inverse(srgb_to_linear(clamp(sea_color.rgb, vec3(0.0), vec3(1.0))));
    ALPHA = 1.0;
}
