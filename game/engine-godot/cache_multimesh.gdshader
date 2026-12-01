shader_type canvas_item;

uniform vec2 tex_size = vec2(1.0);

varying vec2 base_uv;
varying vec4 instance_tint;
varying vec4 src_rect;   // 像素单位源矩形（归一化会在非 2 幂图集上丢精度）

void vertex() {
    base_uv = UV;
    src_rect = INSTANCE_CUSTOM;
    instance_tint = COLOR;
}

void fragment() {
    // 缓存绘制命令来自立即模式的 draw_texture_rect_region，QuadMesh 的 UV
    // 上下翻转后才是原语义，再映射进实例自带的源矩形。
    // compatibility 渲染器下 ShaderMaterial 采样是线性过滤（节点
    // texture_filter 与 filter_nearest hint 都不生效），所以手动 floor 到
    // 纹素中心再取样，与立即模式 NEAREST 逐像素一致。
    vec2 q = vec2(base_uv.x, 1.0 - base_uv.y);
    vec2 p = q * src_rect.zw + src_rect.xy;
    COLOR = texture(TEXTURE, (floor(p) + vec2(0.5)) / tex_size) * instance_tint;
}
