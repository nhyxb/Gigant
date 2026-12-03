#ifndef GIGANT_SOUNDSCAPE_H
#define GIGANT_SOUNDSCAPE_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/dictionary.hpp>

#include <cstdint>

namespace godot {

/// Procedural soundscape bank (ADR-20 表现层附录 §5). Every sound is synthesised as
/// 16-bit mono PCM at run time, so the project carries no audio assets. Variants
/// differ only in pitch and decay, which keeps repeated steps from sounding alike.
class GigantSoundscape : public RefCounted {
	GDCLASS(GigantSoundscape, RefCounted)

public:
	static constexpr int64_t DEFAULT_RATE = 22050;

	/// Keys: step (3), seat (2), collapse (3), thunder (2) and a looping wind (1),
	/// each an Array of AudioStreamWAV.
	Dictionary build(int64_t p_sample_rate = DEFAULT_RATE);

	static void _bind_methods();
};

} // namespace godot

#endif
