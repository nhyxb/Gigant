#include "gigant_soundscape.h"

#include <godot_cpp/classes/audio_stream_wav.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

using namespace godot;

namespace {

/// Deterministic white noise and a shared one-pole low-pass state.
struct Synth {
	uint64_t state = 0x9E3779B97F4A7C15ULL;
	double filtered = 0.0;

	double next() {
		uint64_t bits = (state += 0x9e3779b97f4a7c15ULL);
		bits = (bits ^ (bits >> 30)) * 0xbf58476d1ce4e5b9ULL;
		bits = (bits ^ (bits >> 27)) * 0x94d049bb133111ebULL;
		return double((bits ^ (bits >> 31)) >> 11) * (2.0 / 9007199254740992.0) - 1.0;
	}

	double low_pass(double p_input, double p_cutoff, double p_rate) {
		const double k = 1.0 - std::exp(-6.283185307179586 * p_cutoff / p_rate);
		filtered += k * (p_input - filtered);
		return filtered;
	}
};

Ref<AudioStreamWAV> to_stream(const std::vector<float> &p_samples, int64_t p_rate, double p_peak_db,
		int64_t p_loop_begin = -1) {
	float peak = 1e-6f;
	for (float sample : p_samples) {
		peak = std::max(peak, std::abs(sample));
	}
	const double gain = std::pow(10.0, p_peak_db / 20.0) / (double)peak;
	PackedByteArray bytes;
	bytes.resize((int64_t)p_samples.size() * 2);
	uint8_t *out = bytes.ptrw();
	for (size_t i = 0; i < p_samples.size(); ++i) {
		const double value = std::clamp((double)p_samples[i] * gain, -1.0, 1.0);
		const int16_t pcm = (int16_t)std::lround(value * 32767.0);
		out[i * 2 + 0] = (uint8_t)(pcm & 0xFF);
		out[i * 2 + 1] = (uint8_t)((uint16_t)pcm >> 8);
	}
	Ref<AudioStreamWAV> stream;
	stream.instantiate();
	stream->set_format(AudioStreamWAV::FORMAT_16_BITS);
	stream->set_mix_rate((int32_t)p_rate);
	stream->set_stereo(false);
	stream->set_data(bytes);
	if (p_loop_begin >= 0) {
		// The first cross-fade samples lead into the loop and are played once.
		stream->set_loop_mode(AudioStreamWAV::LOOP_FORWARD);
		stream->set_loop_begin((int32_t)p_loop_begin);
		stream->set_loop_end((int32_t)p_samples.size());
	}
	return stream;
}

/// A low thump with a falling pitch plus a short gritty noise burst.
std::vector<float> thump(int64_t p_rate, double p_seconds, double p_base_hz, double p_sweep_hz, double p_sweep,
		double p_decay, double p_grit_hz, double p_grit_decay, uint64_t p_seed) {
	Synth synth;
	synth.state ^= p_seed;
	const size_t count = (size_t)(p_seconds * (double)p_rate);
	std::vector<float> out(count);
	double phase = 0.0;
	for (size_t i = 0; i < count; ++i) {
		const double t = (double)i / (double)p_rate;
		phase += 6.283185307179586 * (p_base_hz + p_sweep_hz * std::exp(-t / p_sweep)) / (double)p_rate;
		const double attack = std::min(1.0, t / 0.012);
		const double body = std::sin(phase) * std::exp(-t / p_decay);
		const double grit = synth.low_pass(synth.next(), p_grit_hz, (double)p_rate) * std::exp(-t / p_grit_decay);
		out[i] = (float)((body + grit * 0.8) * attack);
	}
	return out;
}

/// A low rumble with a long tail and crackling debris.
std::vector<float> rumble(int64_t p_rate, double p_seconds, double p_cutoff_hz, double p_decay, double p_crackles,
		uint64_t p_seed) {
	Synth synth;
	synth.state ^= p_seed;
	const size_t count = (size_t)(p_seconds * (double)p_rate);
	std::vector<float> out(count);
	double slow = 0.0;
	double pop = 0.0;
	for (size_t i = 0; i < count; ++i) {
		const double t = (double)i / (double)p_rate;
		const double white = synth.next();
		// Brown-ish noise: low-pass twice, then remove its own slow drift.
		const double body = synth.low_pass(white, p_cutoff_hz, (double)p_rate);
		slow += (body - slow) * 0.0008;
		const double attack = std::min(1.0, t / 0.045);
		double sample = (body - slow) * 3.0 * std::exp(-t / p_decay) * attack;
		if (t < p_seconds * 0.55 && synth.next() < p_crackles / (double)p_rate) {
			pop = 0.5 + 0.5 * (synth.next() * 0.5 + 0.5);
		}
		if (pop > 0.001) {
			sample += synth.low_pass(synth.next(), 1600.0, (double)p_rate) * pop;
			pop *= std::exp(-6.283185307179586 * 40.0 / (double)p_rate);
		}
		out[i] = (float)sample;
	}
	return out;
}

/// A slow, very low swell for the steps of a giant seen from high above.
std::vector<float> swell(int64_t p_rate, double p_seconds, double p_base_hz, double p_decay, uint64_t p_seed) {
	Synth synth;
	synth.state ^= p_seed;
	const size_t count = (size_t)(p_seconds * (double)p_rate);
	std::vector<float> out(count);
	double phase = 0.0;
	for (size_t i = 0; i < count; ++i) {
		const double t = (double)i / (double)p_rate;
		phase += 6.283185307179586 * (p_base_hz + 8.0 * std::exp(-t / 0.6)) / (double)p_rate;
		const double envelope = (1.0 - std::exp(-t / 0.22)) * std::exp(-t / p_decay);
		const double air = synth.low_pass(synth.next(), 110.0, (double)p_rate);
		out[i] = (float)((std::sin(phase) + air * 0.6) * envelope);
	}
	return out;
}

/// Looping high-altitude wind. The modulations complete whole cycles and the tail is
/// cross-faded into the samples that follow the loop start, so the loop point is inaudible.
/// Returns the number of samples to skip when the loop restarts.
std::vector<float> wind(int64_t p_rate, double p_seconds, uint64_t p_seed, size_t &r_loop_begin) {
	Synth synth;
	synth.state ^= p_seed;
	const size_t count = (size_t)(p_seconds * (double)p_rate);
	const size_t fade = (size_t)(0.5 * (double)p_rate);
	std::vector<float> out(count);
	r_loop_begin = fade;
	for (size_t i = 0; i < count; ++i) {
		const double t = (double)i / (double)p_rate;
		const double flutter = 0.62 + 0.24 * std::sin(6.283185307179586 * 3.0 * t / p_seconds + 0.4) +
				0.14 * std::sin(6.283185307179586 * 11.0 * t / p_seconds + 1.9);
		out[i] = (float)(synth.low_pass(synth.next(), 620.0, (double)p_rate) * flutter);
	}
	for (size_t k = 0; k < fade; ++k) {
		const double w = (double)k / (double)fade;
		// The tail blends into the samples that follow the loop start.
		const float head = out[k];
		out[count - fade + k] = (float)(out[count - fade + k] * (1.0 - w) + head * w);
	}
	return out;
}

} // namespace

Dictionary GigantSoundscape::build(int64_t p_sample_rate) {
	ERR_FAIL_COND_V_MSG(p_sample_rate < 8000 || p_sample_rate > 48000, Dictionary(),
			"GigantSoundscape.build: sample rate must be within [8000, 48000]");
	Dictionary bank;
	const auto store = [&](const char *p_key, std::initializer_list<Ref<AudioStreamWAV>> p_streams) {
		Array list;
		for (const Ref<AudioStreamWAV> &stream : p_streams) {
			list.append(stream);
		}
		bank[p_key] = list;
	};
	store("step", {
		to_stream(thump(p_sample_rate, 0.8, 46.0, 34.0, 0.05, 0.17, 1100.0, 0.045, 0x11), p_sample_rate, -1.0),
		to_stream(thump(p_sample_rate, 0.8, 52.0, 30.0, 0.05, 0.15, 1300.0, 0.04, 0x22), p_sample_rate, -1.0),
		to_stream(thump(p_sample_rate, 0.8, 41.0, 38.0, 0.06, 0.19, 900.0, 0.05, 0x33), p_sample_rate, -1.0),
	});
	store("seat", {
		to_stream(thump(p_sample_rate, 1.3, 34.0, 22.0, 0.09, 0.42, 500.0, 0.22, 0x44), p_sample_rate, -1.0),
		to_stream(thump(p_sample_rate, 1.3, 38.0, 26.0, 0.08, 0.36, 560.0, 0.2, 0x55), p_sample_rate, -1.0),
	});
	store("collapse", {
		to_stream(rumble(p_sample_rate, 2.2, 240.0, 0.7, 26.0, 0x66), p_sample_rate, -3.0),
		to_stream(rumble(p_sample_rate, 2.6, 190.0, 0.9, 20.0, 0x77), p_sample_rate, -3.0),
		to_stream(rumble(p_sample_rate, 1.9, 300.0, 0.55, 34.0, 0x88), p_sample_rate, -3.0),
	});
	store("thunder", {
		to_stream(swell(p_sample_rate, 3.4, 30.0, 1.15, 0x99), p_sample_rate, -2.0),
		to_stream(swell(p_sample_rate, 3.8, 27.0, 1.3, 0xAA), p_sample_rate, -2.0),
	});
	// Fill the loop point before building the call that reads it.
	size_t wind_loop_begin = 0;
	const std::vector<float> wind_samples = wind(p_sample_rate, 6.0, 0xBB, wind_loop_begin);
	store("wind", { to_stream(wind_samples, p_sample_rate, -14.0, (int64_t)wind_loop_begin) });
	return bank;
}

void GigantSoundscape::_bind_methods() {
	ClassDB::bind_method(D_METHOD("build", "sample_rate"), &GigantSoundscape::build, DEFVAL(DEFAULT_RATE));
}
