const vec3 GIGANT_CITY_GLAZING = vec3(0.10, 0.155, 0.19);

vec3 gigant_city_plaster(vec3 roof_color) {
	return mix(vec3(0.64, 0.62, 0.56), roof_color * 1.10 + vec3(0.31), 0.29);
}
