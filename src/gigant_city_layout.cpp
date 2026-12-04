#include "gigant_city_layout.h"

#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/classes/image.hpp>

using namespace godot;

namespace {

uint32_t le32(const uint8_t *p) {
	return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
}
uint16_t le16(const uint8_t *p) {
	return uint16_t(p[0]) | uint16_t(p[1]) << 8;
}
double wrap(double value, int period) {
	const double offset = value + period * 0.5;
	return offset - std::floor(offset / period) * period;
}

} // namespace

namespace gigant {

bool CityLayout::load(const String &p_records, const String &p_mask) {
	const PackedByteArray data = FileAccess::get_file_as_bytes(p_records);
	if (data.size() < 24) {
		return false;
	}
	const uint8_t *bytes = data.ptr();
	const uint32_t count = le32(bytes + 16);
	if (le32(bytes) != 0x59544347 || le32(bytes + 4) != 1 || le32(bytes + 8) != WIDTH ||
			le32(bytes + 12) != DEPTH || count > 150000 || le32(bytes + 20) != RECORDS_BUILDINGS ||
			data.size() != 24 + int64_t(count) * 24) {
		return false;
	}

	Ref<Image> image;
	image.instantiate();
	if (image->load_png_from_buffer(FileAccess::get_file_as_bytes(p_mask)) != OK ||
			image->get_width() != WIDTH || image->get_height() != DEPTH) {
		return false;
	}
	image->convert(Image::FORMAT_RGB8);
	const PackedByteArray pixels = image->get_data();
	const uint8_t *rgb = pixels.ptr();
	surface.resize(WIDTH * DEPTH);
	for (size_t i = 0; i < surface.size(); ++i) {
		surface[i] = uint16_t(rgb[i * 3] >> 3) | uint16_t(rgb[i * 3 + 1] >> 2) << 5 |
				uint16_t(rgb[i * 3 + 2] >> 3) << 11;
	}

	_bake_arterial_distances(rgb);
	records.reserve(count);
	buckets.resize(COLS * ROWS);
	int building_total = 0;
	for (uint32_t i = 0; i < count; ++i) {
		const uint8_t *p = bytes + 24 + i * 24;
		const double x = wrap(double(int32_t(le32(p))) / 100.0, WIDTH);
		const double z = wrap(double(int32_t(le32(p + 4))) / 100.0, DEPTH);
		Lot lot{x - WIDTH * 0.5, z - DEPTH * 0.5,
				le16(p + 8) * 0.01f, le16(p + 10) * 0.01f, le16(p + 12) * 0.01f,
				int16_t(le16(p + 14)) * 0.01f, le16(p + 18) * 0.01f, le32(p + 20), p[16], p[17]};
		if (lot.model > BRIDGE_MODEL || lot.width <= 0 || lot.depth <= 0 || lot.height <= 0 || (lot.flags & ~7) != 0) {
			return false;
		}
		if (!lot.decoration() && (double(lot.width) * lot.width + double(lot.depth) * lot.depth) >
				4.0 * MAX_BUILDING_REACH * MAX_BUILDING_REACH) {
			return false;
		}
		building_total += int(!lot.decoration());
		records.push_back(lot);
		buckets[int(z / BUCKET) * COLS + int(x / BUCKET)].push_back(i);
	}
	return building_total == RECORDS_BUILDINGS;
}

void CityLayout::_bake_arterial_distances(const uint8_t *p_rgb) {
	constexpr int w = WIDTH / 2;
	constexpr int h = DEPTH / 2;
	arterials.resize(w * h, 255);
	for (int z = 0; z < h; ++z) {
		for (int x = 0; x < w; ++x) {
			const size_t source = (z * WIDTH + x) * 6;
			if (std::max({p_rgb[source], p_rgb[source + 3], p_rgb[source + WIDTH * 3],
						p_rgb[source + WIDTH * 3 + 3]}) == 255) {
				arterials[z * w + x] = 0;
			}
		}
	}
	// Two bidirectional sweeps carry the chamfer distances across both periodic borders.
	const auto sweep = [&](int step) {
		for (int z = step > 0 ? 0 : h - 1; z >= 0 && z < h; z += step) {
			const int other_row = ((z - step + h) % h) * w;
			for (int x = step > 0 ? 0 : w - 1; x >= 0 && x < w; x += step) {
				const int left = (x - step + w) % w;
				const int right = (x + step + w) % w;
				uint8_t &value = arterials[z * w + x];
				const int best = std::min({int(value), arterials[z * w + left] + 2,
						arterials[other_row + x] + 2, arterials[other_row + left] + 3,
						arterials[other_row + right] + 3});
				value = uint8_t(best);
			}
		}
	};
	for (int pass = 0; pass < 2; ++pass) {
		sweep(1);
		sweep(-1);
	}
}

double CityLayout::arterial_distance(double p_x, double p_z) const {
	const int x = int(wrap(p_x, WIDTH) * 0.5);
	const int z = int(wrap(p_z, DEPTH) * 0.5);
	return arterials[z * (WIDTH / 2) + x];
}

CityLayout::Surface CityLayout::sample(double p_x, double p_z) const {
	const double x = wrap(p_x - 0.5, WIDTH);
	const double z = wrap(p_z - 0.5, DEPTH);
	const int ix = int(x);
	const int iz = int(z);
	const double tx = x - ix;
	const double tz = z - iz;
	Surface out;
	for (int dz = 0; dz <= 1; ++dz) {
		for (int dx = 0; dx <= 1; ++dx) {
			const double w = (dx ? tx : 1.0 - tx) * (dz ? tz : 1.0 - tz);
			const uint16_t pixel = surface[((iz + dz) % DEPTH) * WIDTH + (ix + dx) % WIDTH];
			out.road += w * (pixel & 31) / 31.0;
			out.urban += w * ((pixel >> 5) & 63) / 63.0;
			out.water += w * (pixel >> 11) / 31.0;
		}
	}
	return out;
}

double CityLayout::water(double p_x, double p_z) const {
	return sample(p_x, p_z).water;
}

bool CityLayout::in_core(double p_x, double p_z) {
	return p_x >= -WIDTH * 0.5 && p_x < WIDTH * 0.5 && p_z >= -DEPTH * 0.5 && p_z < DEPTH * 0.5;
}

double CityLayout::edge_distance(double p_x, double p_z, double p_radius) {
	const double rect = std::max(std::abs(p_x) - WIDTH * 0.5, std::abs(p_z) - DEPTH * 0.5);
	const double circle = std::sqrt(p_x * p_x + p_z * p_z) - p_radius;
	return std::min(rect, circle);
}

bool CityLayout::covers(double p_x, double p_z, double p_radius) {
	return p_radius > 0 && edge_distance(p_x, p_z, p_radius) <= 0.0;
}

} // namespace gigant
