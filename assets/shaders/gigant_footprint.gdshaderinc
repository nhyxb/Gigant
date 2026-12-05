// Surface-only contact marks. An 8×8 grid per Clipmap level indexes the visible
// outlines, with eight 1-based stamp indices packed into two texels per bin.
uniform bool u_footprint_enabled = false;
uniform int u_footprint_level = 0;
uniform sampler2D u_footprint_bins : filter_nearest, repeat_disable;
uniform sampler2D u_footprint_shapes : filter_nearest, repeat_disable;
uniform vec2 u_sole[14];
uniform vec2 u_seat[14];

float contact_distance(vec2 p, vec2 aspect, bool seated) {
	vec2 a = (seated ? u_seat[13] : u_sole[13]) * aspect;
	float distance_sq = dot(p - a, p - a);
	float inside = 1.0;
	for (int i = 0; i < 14; i++) {
		vec2 b = (seated ? u_seat[i] : u_sole[i]) * aspect;
		vec2 edge = b - a;
		vec2 delta = p - a;
		vec2 near_edge = delta - edge * clamp(dot(delta, edge) / dot(edge, edge), 0.0, 1.0);
		distance_sq = min(distance_sq, dot(near_edge, near_edge));
		inside = min(inside, step(0.0, edge.x * delta.y - edge.y * delta.x));
		a = b;
	}
	return (1.0 - 2.0 * inside) * sqrt(distance_sq);
}

float soil_hash(vec2 cell) {
	vec3 h = fract(vec3(cell.xyx) * vec3(0.1031, 0.1030, 0.0973));
	h += dot(h, h.yzx + 33.33);
	return fract((h.x + h.y) * h.z);
}

float soil_noise(vec2 p) {
	vec2 cell = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(soil_hash(cell), soil_hash(cell + vec2(1, 0)), f.x),
			mix(soil_hash(cell + vec2(0, 1)), soil_hash(cell + vec2(1, 1)), f.x), f.y);
}

float pressure_pad(vec2 p, vec2 center, vec2 radius) {
	vec2 q = (p - center) / radius;
	return 1.0 - smoothstep(0.03, 1.0, dot(q, q));
}

// A leather sole presses a mostly smooth forefoot and a separate heel block.
vec2 sole_detail(vec2 p, float sole_distance) {
	float forefoot = pressure_pad(p, vec2(-0.025, -0.24), vec2(0.56, 0.29));
	vec2 q = abs(p - vec2(0.015, 0.337)) - vec2(0.275, 0.119);
	float heel_edge = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - 0.041;
	float heel = 1.0 - smoothstep(-0.023, 0.036, heel_edge);
	float welt = (1.0 - smoothstep(0.008, 0.032, abs(sole_distance + 0.047))) *
			(1.0 - smoothstep(-0.08, 0.06, p.y));
	float heel_lip = (1.0 - smoothstep(0.008, 0.034, abs(heel_edge))) * 0.48;
	return vec2(max(forefoot * 0.84, heel), max(welt * 0.35, heel_lip));
}

vec2 seat_detail(vec2 p, float grain) {
	vec2 side = vec2(abs(p.x), p.y);
	float hips = pressure_pad(side, vec2(0.24, -0.19), vec2(0.225, 0.30));
	float thigh = pressure_pad(vec2(side.x + 0.19 * p.y, p.y), vec2(0.22, 0.17), vec2(0.16, 0.32));
	float drag = sin((side.x + 0.19 * p.y + 0.17 * p.y * p.y + 0.042 * grain) * 55.0);
	return vec2(max(hips, thigh * 0.50), smoothstep(0.10, 0.82, drag) * thigh * 0.54);
}

vec4 sample_contact_mark(int index, vec2 world_xz, float metres_per_pixel, out float inside) {
	vec4 shape = texelFetch(u_footprint_shapes, ivec2(index, 0), 0);
	vec4 pose = texelFetch(u_footprint_shapes, ivec2(index, 1), 0);
	bool seated = pose.y > 1.5;
	float c = cos(pose.x), s = sin(pose.x);
	vec2 offset = world_xz - shape.xy;
	vec2 p = vec2(c * offset.x - s * offset.y, s * offset.x + c * offset.y) / shape.zw;
	inside = 0.0;
	if (max(abs(p.x), abs(p.y)) > 0.70) {
		return vec4(0.0);
	}
	// Mirror the right shoe in the same frame for both silhouette and tread.
	p.x *= (pose.y > 0.5 && !seated) ? -1.0 : 1.0;
	float width = min(shape.z, shape.w);
	vec2 aspect = shape.zw / width;
	float d = contact_distance(p * aspect, aspect, seated);
	float footprint_pixel = metres_per_pixel / width;
	float pixel = clamp(footprint_pixel, 0.001, 0.10);
	if (d > 0.09 + pixel) {
		return vec4(0.0);
	}
	vec2 seed = vec2(pose.w * 1.37, pose.w * 0.73);
	float clumps = (soil_noise(p * vec2(15.0, 20.0) + seed) - 0.5) *
			(1.0 - smoothstep(0.021, 0.064, footprint_pixel));
	float grit = (soil_noise(p * vec2(74.0, 96.0) + seed) - 0.5) *
			(1.0 - smoothstep(0.004, 0.014, footprint_pixel));
	// Crumbled soil softens the edge; the signed distance remains stable at scale.
	d += clumps * 0.033;
	float fill = 1.0 - smoothstep(-pixel, pixel, d);
	float rim = (1.0 - smoothstep(0.012, 0.071 + pixel, abs(d))) * (0.69 + 0.44 * clumps);
	vec2 relief = seated ? seat_detail(p, clumps) : sole_detail(p, d);
	float edges = relief.y * (1.0 - smoothstep(0.016, 0.043, footprint_pixel));
	float packed_soil = clamp(0.22 + 0.74 * relief.x - 0.43 * edges - 0.20 * clumps, 0.0, 1.0);
	vec3 earth = mix(vec3(0.218, 0.148, 0.089), vec3(0.075, 0.042, 0.022), packed_soil) *
			(1.0 + clumps * 0.42 + grit * 0.31);
	vec3 color = mix(earth, vec3(0.264, 0.176, 0.105) * (1.0 + grit * 0.35), rim * 0.66);
	inside = fill * pose.z;
	float opacity = max(fill * (0.69 + 0.25 * relief.x), rim * 0.36) * pose.z;
	return vec4(color, opacity);
}

vec4 footprint_surface(vec2 world_xz, vec2 grid, float metres_per_pixel, out float coverage) {
	ivec2 bin = ivec2(clamp(floor(grid / 16.0), vec2(0.0), vec2(7.0)));
	ivec2 texel = ivec2(2 * bin.x, bin.y + 8 * u_footprint_level);
	vec4 strongest = vec4(0.0);
	coverage = 0.0;
	for (int group = 0; group < 2; group++) {
		vec4 indices = texelFetch(u_footprint_bins, texel + ivec2(group, 0), 0);
		for (int i = 0; i < 4; i++) {
			int stamp = int(indices[i] * 255.0 + 0.5);
			if (stamp == 0) {
				return strongest;
			}
			float inside = 0.0;
			vec4 mark = sample_contact_mark(stamp - 1, world_xz, metres_per_pixel, inside);
			coverage = max(coverage, inside);
			if (mark.a > strongest.a) {
				strongest = mark;
			}
		}
	}
	return strongest;
}
