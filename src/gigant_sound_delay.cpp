#include "gigant_sound_delay.h"

#include <algorithm>
#include <cmath>

namespace gigant {

double SoundDelay::distance(WorldPoint a, WorldPoint b) {
	return std::hypot(a.x - b.x, a.y - b.y, a.z - b.z);
}

void SoundDelay::set_listener(WorldPoint point) {
	listener = point;
	listening = true;
}

void SoundDelay::reset_listener() {
	listening = false;
	queue.clear();
}

void SoundDelay::enqueue(Trigger trigger) {
	if (!listening) {
		return;
	}
	const double meters = distance(trigger.source, listener);
	if (meters > RANGE) {
		++range_drops;
		return;
	}
	trigger.delay = meters / SPEED;
	trigger.due = clock + trigger.delay;
	trigger.sequence = next_sequence++;
	const auto order = [](const Trigger &a, const Trigger &b) {
		return a.due < b.due || (a.due == b.due && a.sequence < b.sequence);
	};
	if (queue.size() == CAPACITY) {
		++capacity_drops;
		if (!order(trigger, queue.back())) {
			return;
		}
		queue.pop_back();
	}
	queue.insert(std::upper_bound(queue.begin(), queue.end(), trigger, order), trigger);
}

std::vector<SoundDelay::Trigger> SoundDelay::advance(double seconds) {
	std::vector<Trigger> ready;
	clock += seconds;
	auto it = queue.begin();
	for (; it != queue.end() && it->due <= clock + 1e-9; ++it) {
		if (distance(it->source, listener) > RANGE) {
			++range_drops;
		} else {
			ready.push_back(*it);
		}
	}
	queue.erase(queue.begin(), it);
	return ready;
}

} // namespace gigant
