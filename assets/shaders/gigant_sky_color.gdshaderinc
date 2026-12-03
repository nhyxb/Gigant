vec3 gigant_sky_color(vec3 ray) {
	float sky = sqrt(clamp(ray.y * 2.1, 0.0, 1.0));
	float lower = smoothstep(0.0, 0.65, -ray.y);
	vec3 air = mix(vec3(0.53, 0.68, 0.82), vec3(0.105, 0.285, 0.56), sky);
	return mix(air, vec3(0.124, 0.180, 0.154), lower);
}
