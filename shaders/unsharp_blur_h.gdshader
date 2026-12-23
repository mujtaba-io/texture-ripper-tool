shader_type canvas_item;
render_mode blend_disabled;

uniform sampler2D src_tex : filter_nearest;
uniform float radius = 2.0;
uniform bool unpremultiply_input = false;

void fragment() {
	ivec2 tex_size = textureSize(src_tex, 0);
	ivec2 px = clamp(ivec2(floor(UV * vec2(tex_size))), ivec2(0), tex_size - ivec2(1));

	if (radius <= 0.05) {
		vec4 c = texelFetch(src_tex, px, 0);
		if (c.a <= 0.0001) {
			COLOR = vec4(0.0);
		} else {
			if (unpremultiply_input) {
				c.rgb = clamp(c.rgb / c.a, 0.0, 1.0);
			}
			COLOR = c;
		}
	} else {
		int k = clamp(int(ceil(radius * 3.0)), 1, 32);
		float inv_2s2 = 1.0 / (2.0 * radius * radius);
		vec3 sr = vec3(0.0);
		float sa = 0.0;
		float w_sum = 0.0;

		for (int i = -k; i <= k; i++) {
			float g = exp(-float(i * i) * inv_2s2);
			w_sum += g;
			vec4 s = texelFetch(src_tex, ivec2(clamp(px.x + i, 0, tex_size.x - 1), px.y), 0);
			if (s.a <= 0.0001) {
				continue;
			}
			if (unpremultiply_input) {
				// s.rgb is already straight_rgb * s.a
				sr += s.rgb * g;
			} else {
				sr += s.rgb * (g * s.a);
			}
			sa += g * s.a;
		}

		if (sa > 1e-6) {
			COLOR = vec4(clamp(sr / sa, 0.0, 1.0), clamp(sa / max(w_sum, 1e-6), 0.0, 1.0));
		} else {
			COLOR = vec4(0.0);
		}
	}
}
