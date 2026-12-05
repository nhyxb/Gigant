float gigant_city_surface_distance(float camera_distance) {
	// Finish the handoff near the profile's detailed city radius.
#if CURRENT_RENDERER == RENDERER_MOBILE
	return smoothstep(260.0, 480.0, camera_distance);
#else
	return smoothstep(430.0, 800.0, camera_distance);
#endif
}

float gigant_city_dither(vec2 pixel) {
	return fract(52.9829189 * fract(dot(floor(pixel), vec2(0.06711056, 0.00583715))));
}
