shader_type canvas_item;
render_mode blend_disabled;

const int MAX_FILTERS = 16;

uniform sampler2D orig_tex : filter_nearest;
uniform sampler2D blur_h_tex : filter_nearest;
uniform float radius = 2.0;
uniform float amount = 0.8;
uniform float threshold = 0.0;
uniform bool unpremultiply_orig = false;
uniform ivec2 origin_offset = ivec2(0, 0);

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

vec4 apply_point_filters(vec4 col, ivec2 px) {
	for (int i = 0; i < MAX_FILTERS; i++) {
		if (i >= filter_count) break;
		int ftype = filter_types[i];
		vec4 p = filter_params[i];

		if (ftype == 0) {
			vec3 c = col.rgb + vec3(p.x);
			c = (c - 0.5) * p.y + 0.5;
			float luma = dot(c, vec3(0.299, 0.587, 0.114));
			c = mix(vec3(luma), c, p.z);
			col.rgb = clamp(c, 0.0, 1.0);
		} else if (ftype == 1) {
			col = clamp(col * p, 0.0, 1.0);
		} else if (ftype == 2) {
			float steps = max(1.0, p.x - 1.0);
			col.rgb = floor(col.rgb * steps + 0.5) / steps;
		} else if (ftype == 3) {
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
	ivec2 tex_size = textureSize(orig_tex, 0);
	ivec2 px = clamp(ivec2(floor(UV * vec2(tex_size))), ivec2(0), tex_size - ivec2(1));

	vec4 orig = texelFetch(orig_tex, px, 0);
	if (orig.a <= 0.001) {
		COLOR = vec4(0.0);
	} else {
		if (unpremultiply_orig) {
			orig.rgb = clamp(orig.rgb / orig.a, 0.0, 1.0);
		}

		if (amount > 0.0001 && radius > 0.05) {
			int k = clamp(int(ceil(radius * 3.0)), 1, 32);
			float inv_2s2 = 1.0 / (2.0 * radius * radius);
			vec3 sr = vec3(0.0);
			float sa = 0.0;

			for (int j = -k; j <= k; j++) {
				vec4 h = texelFetch(blur_h_tex, ivec2(px.x, clamp(px.y + j, 0, tex_size.y - 1)), 0);
				if (h.a <= 0.0001) {
					continue;
				}
				float wt = exp(-float(j * j) * inv_2s2) * h.a;
				sr += h.rgb * wt;
				sa += wt;
			}

			if (sa > 1e-6) {
				vec3 blurred = sr / sa;
				vec3 diff = orig.rgb - blurred;
				if (abs(diff.r) < threshold) diff.r = 0.0;
				if (abs(diff.g) < threshold) diff.g = 0.0;
				if (abs(diff.b) < threshold) diff.b = 0.0;
				orig.rgb = clamp(orig.rgb + amount * diff, 0.0, 1.0);
			}
		}

		COLOR = apply_point_filters(orig, px + origin_offset);
	}
}
