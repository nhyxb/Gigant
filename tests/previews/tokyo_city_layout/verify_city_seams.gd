extends SceneTree
## godot --headless --path . --script res://tests/previews/tokyo_city_layout/verify_city_seams.gd

const Region = preload("res://tests/previews/tokyo_city_layout/city_region.gd")
const Layout = preload("res://tests/previews/tokyo_city_layout/city_layout.gd")
const Preview = preload("res://tests/previews/tokyo_city_layout/tokyo_city_layout.tscn")

var _failures := 0
var _corridors_checked := 0
var _streets_checked := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	for y in range(-1, 2):
		for x in range(-1, 2):
			var tile := Vector2i(x, y)
			_check_edge(tile, Vector2i.RIGHT)
			_check_edge(tile, Vector2i.DOWN)
	var preview := Preview.instantiate()
	root.add_child(preview)
	var districts: Dictionary = preview.get("_districts")
	_check(districts.size() == 9, "The source scene must build nine districts")
	for y in range(-1, 2):
		for x in range(-1, 2):
			var key := Vector2i(x, y)
			_check(districts.has(key), "Missing district %s" % key)
			if not districts.has(key):
				continue
			var district: Node3D = districts[key]
			var expected := Vector3(x * Region.TILE_SIZE.x, 0, y * Region.TILE_SIZE.y)
			_check(district.position == expected, "Incorrect placement for %s" % key)
			_check(district.get_meta("building_count", 0) > 9000, "District %s has lost its building coverage" % key)
	if districts.size() == 9:
		_check_repeated_preview(preview, districts)
	print("[city-seams] 12 interior and 6 periodic borders, %d corridor ends and %d local street crossings, failures=%d" % [_corridors_checked, _streets_checked, _failures])
	quit(1 if _failures else 0)


func _check_edge(tile: Vector2i, direction: Vector2i) -> void:
	var next := Region.canonical_tile(tile + direction)
	var vertical := direction == Vector2i.RIGHT
	var size := Region.REFERENCE_SIZE.x if vertical else Region.REFERENCE_SIZE.y
	var ends := _corridor_ends(tile, size, vertical)
	var starts := _corridor_ends(next, 0.0, vertical)
	var route := "%s → %s" % [tile, next]
	_check(ends.size() == (4 if vertical else 8), "Missing corridor at %s" % route)
	_check(ends == starts, "Corridor type, crossing position or tangent differs at %s" % route)
	_corridors_checked += ends.size()

	var before := Layout.new()
	var after := Layout.new()
	before.set("_tile", tile)
	after.set("_tile", next)
	var first := Vector2i(Region.DISTRICTS.x, 0) if vertical else Vector2i(0, Region.DISTRICTS.y)
	var step := Vector2i.DOWN if vertical else Vector2i.RIGHT
	var segments := Region.DISTRICTS.y if vertical else Region.DISTRICTS.x
	var shift := Vector2(direction) * Region.TILE_SIZE
	for i in segments:
		var previous_grid := first + step * i
		var next_grid := step * i
		var a: Vector2 = before._district_corner(previous_grid)
		var b: Vector2 = before._district_corner(previous_grid + step)
		var c: Vector2 = after._district_corner(next_grid) + shift
		var d: Vector2 = after._district_corner(next_grid + step) + shift
		_check(a.is_equal_approx(c) and b.is_equal_approx(d), "District corners differ at %s block %d" % [route, i])
		var before_key := tile * Region.DISTRICTS + previous_grid
		var after_key := next * Region.DISTRICTS + next_grid
		var axis := 1 if vertical else 0
		var count := Region.block_count(axis, before_key.y if vertical else before_key.x)
		_check(count == Region.block_count(axis, after_key.y if vertical else after_key.x), "Street count differs at %s" % route)
		for j in range(1, count):
			var u := Region.edge_fraction(before_key, j, count, axis)
			var v := Region.edge_fraction(after_key, j, count, axis)
			_check(a.lerp(b, u).is_equal_approx(c.lerp(d, v)), "Local street misses its crossing at %s" % route)
			_streets_checked += 1


func _corridor_ends(tile: Vector2i, border: float, vertical: bool) -> PackedStringArray:
	var ends := PackedStringArray()
	for path in Layout.paths(tile):
		var points: Array = path[1]
		for i in [0, points.size() - 1]:
			var point: Vector2 = points[i]
			if not is_equal_approx(point.x if vertical else point.y, border):
				continue
			var approach: Vector2 = points[1] if i == 0 else points[-2]
			var delta := (approach - point).normalized().abs()
			ends.append("%d:%0.2f:%0.3f:%0.3f" % [path[0], point.y if vertical else point.x, delta.x, delta.y])
	ends.sort()
	return ends


func _check_repeated_preview(preview: Node3D, districts: Dictionary) -> void:
	var buttons: Array = preview.get("_buttons")
	_check(buttons.size() == 7, "Expected 7 preview views")
	for index in range(4, buttons.size()):
		buttons[index].pressed.emit()
		_check(preview.get("_view") == index, "Seam preview button %d did not activate" % index)
	var copies: Dictionary = preview.get("_visible_repeats")
	for key in [Vector2i(2, 1), Vector2i(1, 2), Vector2i(2, 2)]:
		_check(copies.has(key), "Missing repeated geometry at corner %s" % key)
		if not copies.has(key):
			continue
		var copy: Node3D = copies[key]
		var source: Node3D = districts[Region.canonical_tile(key)]
		var shift := copy.position - source.position
		var expected := Vector3(Region.PERIOD.x if key.x == 2 else 0.0, 0.0, Region.PERIOD.y if key.y == 2 else 0.0)
		_check(shift == expected, "Copy %s has incorrect repeat translation" % key)
		_check(copy.get_child(0).mesh == source.get_child(0).mesh, "Copy %s uses different ground geometry" % key)


func _check(condition: bool, reason: String) -> void:
	if not condition:
		printerr("[city-seams] ", reason)
		_failures += 1
