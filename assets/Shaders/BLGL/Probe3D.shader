// Probe3D.shader — [临时诊断] 自定义 SurfaceShader 探针
//   probe_mode = 0 → 纯色（品红）：验证「自定义 shader 到底能不能画」
//   probe_mode = 1 → 采样文件纹理：验证「shader 里能不能采样纹理」
shader_type spatial;
render_mode shading_model_unlit, cull_disabled, depth_draw_never;

uniform sampler2D pak_tex;
uniform float probe_mode = 0.0;

void fragment() {
    if (probe_mode > 0.5) {
        ALBEDO = texture(pak_tex, UV).rgb;
    } else {
        ALBEDO = vec3(1.0, 0.0, 1.0);
    }
    ALPHA = 1.0;
}
