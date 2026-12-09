shader_type canvas_item;

const int MAX_FILTERS = 16;
// Filter types: 0 = BCS, 1 = RGBA, 2 = Color Reduce, 3 = Dither

uniform sampler2D piece_tex : filter_linear;
uniform vec2 bbox_min;
uniform vec2 bbox_size;
uniform vec3 inv_h0;
uniform vec3 inv_h1;
uniform vec3 inv_h2;
uniform bool flip_h;
uniform bool flip_v;
uniform bool use_nearest;

uniform int filter_count = 0;
uniform int filter_types[16];
uniform vec4 filter_params[16];

float bayer4x4(ivec2 p) {
	int x = p.x & 3;
	int y = p.y & 3;
	int idx = y * 4 + x;
	const float m[16] = float[16](
		 0.0,  8.0,  2.0, 10.0,
		12.0,  4.0, 14.0,  6.0,
		 3.0, 11.0,  1.0,  9.0,
		15.0,  7.0, 13.0,  5.0
	);
	return (m[idx] + 0.5) / 16.0 - 0.5;
}

vec4 apply_filters(vec4 col, ivec2 px) {
	for (int i = 0; i < MAX_FILTERS; i++) {
		if (i >= filter_count) break;
		int ftype = filter_types[i];
		vec4 p = filter_params[i];

		if (ftype == 0) {
			// BCS: x = brightness (-1..1), y = contrast (0..3), z = saturation (0..3)
			vec3 c = col.rgb + vec3(p.x);
			c = (c - 0.5) * p.y + 0.5;
			float luma = dot(c, vec3(0.299, 0.587, 0.114));
			c = mix(vec3(luma), c, p.z);
			col.rgb = clamp(c, 0.0, 1.0);
		} else if (ftype == 1) {
			// RGBA Factors: xyzw = r, g, b, a multipliers
			col = clamp(col * p, 0.0, 1.0);
		} else if (ftype == 2) {
			// Color Reduction: x = levels per channel (2..64)
			float steps = max(1.0, p.x - 1.0);
			col.rgb = floor(col.rgb * steps + 0.5) / steps;
		} else if (ftype == 3) {
			// Ordered Bayer 4x4 Dither: x = strength (0..1), y = levels (2..64), z = pixel scale (1..4)
			int scale = max(1, int(round(p.z)));
			float b = bayer4x4(px / scale);
			float steps = max(1.0, p.y - 1.0);
			vec3 d = clamp(col.rgb + vec3(b * p.x / steps), 0.0, 1.0);
			col.rgb = floor(d * steps + 0.5) / steps;
		}
	}
	return col;
}

void fragment() {
	vec2 raw_wpos = bbox_min + UV * bbox_size;
	vec2 wpos = floor(raw_wpos) + vec2(0.5);
	float w = inv_h2.x * wpos.x + inv_h2.y * wpos.y + inv_h2.z;
	if (abs(w) < 1e-7) discard;
	float u = (inv_h0.x * wpos.x + inv_h0.y * wpos.y + inv_h0.z) / w;
	float v = (inv_h1.x * wpos.x + inv_h1.y * wpos.y + inv_h1.z) / w;
	if (u < 0.0 || u > 1.0 || v < 0.0 || v > 1.0) discard;
	if (flip_h) u = 1.0 - u;
	if (flip_v) v = 1.0 - v;

	vec2 ts = vec2(textureSize(piece_tex, 0));
	vec4 col;
	if (use_nearest) {
		col = texelFetch(piece_tex, clamp(ivec2(floor(vec2(u, v) * ts)), ivec2(0), ivec2(ts) - ivec2(1)), 0);
	} else {
		col = textureLod(piece_tex, vec2(u, v), 0.0);
	}
	if (col.a <= 0.001) discard;

	COLOR = apply_filters(col, ivec2(floor(raw_wpos)));
}