extends Node3D
## Plays the procedural soundscape by listener scale (ADR-20 表现层附录 §5).
##
## Human listeners hear triggers released by the C++ 340 m/s delay queue. The giant
## observer hears its own contacts at once: a crisp step below 200 m that gives way
## to a very low thunder by 1,600 m, with high-altitude wind underneath.

const FOOTSTEP := 0
const SEAT := 1
const COLLAPSE_DIRECT := 2
const COLLAPSE_INDIRECT := 3
const VOICES := 6
const THUNDER_START_M := 200.0
const THUNDER_FULL_M := 1600.0
const WIND_FULL_M := 3200.0

var streams: Dictionary = {}
var played := 0
var giant_contacts := 0
var _origin: GigantFloatingOrigin
var _voices: Array[AudioStreamPlayer3D] = []
var _voice_sources: Array[Dictionary] = []
var _wind: AudioStreamPlayer
var _next_voice := 0
var _random := RandomNumberGenerator.new()
var _playback_enabled := true


func _ready() -> void:
	# Headless and visual capture runs still exercise bank construction and event
	# dispatch without starting audio streams on the engine's silent driver.
	_playback_enabled = AudioServer.get_driver_name() != "Dummy"
	_random.seed = 20261204
	streams = GigantSoundscape.new().build()
	for index in VOICES:
		var voice := AudioStreamPlayer3D.new()
		voice.name = "Voice%d" % index
		voice.attenuation_model = AudioStreamPlayer3D.ATTENUATION_INVERSE_DISTANCE
		add_child(voice)
		_voices.append(voice)
		_voice_sources.append({})
	_wind = AudioStreamPlayer.new()
	_wind.name = "Wind"
	_wind.stream = (streams["wind"] as Array)[0]
	add_child(_wind)


func setup(origin: GigantFloatingOrigin) -> void:
	_origin = origin


func _exit_tree() -> void:
	reset()
	if _wind != null:
		_wind.stop()


## A trigger released after its speed-of-sound delay.
func play_trigger(trigger: Dictionary, giant_height_m: float) -> void:
	var kind := int(trigger["kind"])
	if kind == FOOTSTEP or kind == SEAT:
		_play(_pick("step" if kind == FOOTSTEP else "seat"), trigger, 0.0, _random.randf_range(0.94, 1.06),
				maxf(60.0, giant_height_m * 1.5))
	else:
		_play_collapse(trigger, int(trigger["buildings"]), 1.0)


## The giant observer's own contact, heard without a delay.
func play_contact(impact: Dictionary) -> void:
	giant_contacts += 1
	var height_m := float(impact["height_m"])
	var thunder := clampf(log(maxf(height_m, THUNDER_START_M) / THUNDER_START_M) /
			log(THUNDER_FULL_M / THUNDER_START_M), 0.0, 1.0)
	var ruins: Array = impact["ruins"]
	if not ruins.is_empty():
		_play_collapse(impact, ruins.size(), 0.8)
	if thunder < 1.0:
		var key := "step" if int(impact["kind"]) != SEAT else "seat"
		_play(_pick(key), impact, linear_to_db(1.0 - thunder), _random.randf_range(0.94, 1.06), height_m * 2.0)
	if thunder > 0.0:
		_play(_pick("thunder"), impact, linear_to_db(thunder), _random.randf_range(0.96, 1.04), height_m * 3.0)


## Wind only exists for the airborne giant observer and grows with its altitude.
func set_observer_height(height_m: float, airborne: bool) -> void:
	if not airborne or height_m < THUNDER_START_M:
		if _wind.playing:
			_wind.stop()
		return
	var share := clampf(log(maxf(height_m, 50.0) / 50.0) / log(WIND_FULL_M / 50.0), 0.0, 1.0)
	_wind.volume_db = lerpf(-34.0, -12.0, share)
	if _playback_enabled and not _wind.playing:
		_wind.play()


## Respawn: every pending and sounding voice ends with the old listener.
func reset() -> void:
	for voice in _voices:
		voice.stop()
	for index in _voice_sources.size():
		_voice_sources[index] = {}


## A floating origin shift keeps sounding voices at their world positions.
func shift() -> void:
	for index in _voices.size():
		var source: Dictionary = _voice_sources[index]
		if not source.is_empty() and _origin != null:
			_voices[index].global_position = _origin.local_from_global(source["chunk_x"], source["chunk_z"], source["offset"])


func get_stats() -> Dictionary:
	return {"played": played, "giant_contacts": giant_contacts, "wind_db": _wind.volume_db,
			"wind_playing": _wind.playing}


func _pick(key: String) -> AudioStreamWAV:
	var variants: Array = streams[key]
	return variants[_random.randi_range(0, variants.size() - 1)]


func _play_collapse(trigger: Dictionary, count: int, gain: float) -> void:
	# Many buildings falling in one step merge into a lower, longer rumble.
	var pitch := clampf(1.0 - 0.05 * log(float(count) + 1.0), 0.7, 1.0)
	_play(_pick("collapse"), trigger, linear_to_db(clampf(0.55 * log(float(count) + 1.0), 0.3, 2.0) * gain),
			pitch, 260.0)


func _play(stream: AudioStreamWAV, source: Dictionary, volume_db: float, pitch: float, unit_size: float) -> void:
	var index := _next_voice
	_next_voice = (_next_voice + 1) % _voices.size()
	var voice := _voices[index]
	if voice.playing:
		voice.stop()
	if _origin != null:
		voice.global_position = _origin.local_from_global(source["chunk_x"], source["chunk_z"], source["offset"])
	_voice_sources[index] = {"chunk_x": source["chunk_x"], "chunk_z": source["chunk_z"], "offset": source["offset"]}
	voice.stream = stream
	voice.unit_size = unit_size
	voice.volume_db = clampf(volume_db, -24.0, 6.0)
	voice.pitch_scale = pitch
	if _playback_enabled:
		voice.play()
	played += 1
