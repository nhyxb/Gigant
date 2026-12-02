#ifndef GIGANT_SOUND_DELAY_H
#define GIGANT_SOUND_DELAY_H

#include <cstdint>
#include <vector>

namespace gigant {

struct WorldPoint {
	double x = 0;
	double y = 0;
	double z = 0;
};

class SoundDelay {
public:
	static constexpr double SPEED = 340.0;
	static constexpr double RANGE = 8000.0;
	static constexpr unsigned CAPACITY = 256;

	enum Kind { FOOTSTEP, SEAT, COLLAPSE_DIRECT, COLLAPSE_INDIRECT };
	struct Trigger {
		Kind kind;
		WorldPoint source;
		double weight;
		int buildings;
		uint64_t contact_id;
		double delay = 0;
		double due = 0;
		uint64_t sequence = 0;
	};

	void set_listener(WorldPoint point);
	void reset_listener();
	void enqueue(Trigger trigger);
	std::vector<Trigger> advance(double seconds);
	size_t pending() const { return queue.size(); }
	uint64_t dropped_range() const { return range_drops; }
	uint64_t dropped_capacity() const { return capacity_drops; }

private:
	WorldPoint listener;
	bool listening = false;
	double clock = 0;
	uint64_t next_sequence = 0;
	uint64_t range_drops = 0;
	uint64_t capacity_drops = 0;
	std::vector<Trigger> queue; // sorted by due time, then insertion order
	static double distance(WorldPoint a, WorldPoint b);
};

} // namespace gigant

#endif
