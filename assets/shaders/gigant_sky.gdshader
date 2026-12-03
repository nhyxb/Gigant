shader_type sky;
#include "res://assets/shaders/gigant_sky_color.gdshaderinc"

void sky() {
	COLOR = gigant_sky_color(EYEDIR);
}
