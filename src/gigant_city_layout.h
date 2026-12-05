#ifndef GIGANT_CITY_LAYOUT_H
#define GIGANT_CITY_LAYOUT_H

#include <godot_cpp/variant/string.hpp>

#include <cstdint>
#include <vector>

namespace gigant {

// Immutable after Main's setup. Coordinates in the published file use centimetres.
class CityLayout {
public:
	static constexpr int WIDTH = 4572;
	static constexpr int DEPTH = 2442;
	static constexpr int MODEL_BASE = 1000;
	static constexpr int BRIDGE_MODEL = 51;
	static constexpr int RECORDS_BUILDINGS = 111203;
	static constexpr double MAX_BUILDING_REACH = 41.0;

	struct Lot {
		double x, z;
		float width, depth, height, heading, lift;
		uint32_t color;
		uint8_t model, flags;

		bool decoration() const { return (flags & 4) != 0; }
		int category() const { return flags & 3; }
	};
	struct Surface {
		double road = 0.0;
		double urban = 0.0;
		double water = 0.0;
	};

	bool load(const godot::String &p_records, const godot::String &p_mask);
	const Lot &lot(uint32_t p_index) const { return records[p_index]; }
	Surface sample(double p_x, double p_z) const;
	double water(double p_x, double p_z) const;
	double arterial_distance(double p_x, double p_z) const;
	int building_count() const { return RECORDS_BUILDINGS; }

	template <typename Visitor>
	void query(double p_left, double p_top, double p_right, double p_bottom, Visitor &&p_visit) const;

	static bool in_core(double p_x, double p_z);
	static bool covers(double p_x, double p_z, double p_radius);
	static double edge_distance(double p_x, double p_z, double p_radius);

private:
	static constexpr int BUCKET = 32;
	static constexpr int COLS = (WIDTH + BUCKET - 1) / BUCKET;
	static constexpr int ROWS = (DEPTH + BUCKET - 1) / BUCKET;
	std::vector<Lot> records;
	std::vector<std::vector<uint32_t>> buckets;
	std::vector<uint16_t> surface;
	std::vector<uint8_t> arterials;
	void _bake_arterial_distances(const uint8_t *p_rgb);
};

} // namespace gigant

#include <algorithm>
#include <cmath>

namespace gigant {

template <typename Visitor>
void CityLayout::query(double p_left, double p_top, double p_right, double p_bottom, Visitor &&p_visit) const {
	const int64_t first_x = std::floor((p_left + WIDTH * 0.5) / WIDTH);
	const int64_t last_x = std::floor((p_right + WIDTH * 0.5) / WIDTH);
	const int64_t first_z = std::floor((p_top + DEPTH * 0.5) / DEPTH);
	const int64_t last_z = std::floor((p_bottom + DEPTH * 0.5) / DEPTH);
	for (int64_t tz = first_z; tz <= last_z; ++tz) {
		const double z_offset = tz * double(DEPTH);
		const int z0 = std::max(0, int(std::floor((p_top - z_offset + DEPTH * 0.5) / BUCKET)));
		const int z1 = std::min(ROWS - 1, int(std::floor((p_bottom - z_offset + DEPTH * 0.5) / BUCKET)));
		for (int64_t tx = first_x; tx <= last_x; ++tx) {
			const double x_offset = tx * double(WIDTH);
			const int x0 = std::max(0, int(std::floor((p_left - x_offset + WIDTH * 0.5) / BUCKET)));
			const int x1 = std::min(COLS - 1, int(std::floor((p_right - x_offset + WIDTH * 0.5) / BUCKET)));
			for (int z = z0; z <= z1; ++z) {
				for (int x = x0; x <= x1; ++x) {
					for (uint32_t index : buckets[z * COLS + x]) {
						const Lot &sample = records[index];
						const double wx = sample.x + x_offset;
						const double wz = sample.z + z_offset;
						if (wx >= p_left && wx < p_right && wz >= p_top && wz < p_bottom) {
							p_visit(sample, index, tx, tz, wx, wz);
						}
					}
				}
			}
		}
	}
}

} // namespace gigant
#endif
