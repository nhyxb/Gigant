extends SceneTree
## Run with -- --output=/absolute/staging/folder before pack_city_layout.py.

const Region = preload("res://tests/previews/tokyo_city_layout/city_region.gd")

class BuildingRecorder extends "res://tests/previews/tokyo_city_layout/kenney_models.gd":
	var file: FileAccess
	var district := Vector2i.ZERO
	var building_count := 0
	var prop_count := 0

	func place(key: String, center: Vector2, heading: float, dimensions: Vector3, roof: Color, y: float = 0.0) -> bool:
		if not meshes.has(key):
			return false
		var point := center + Vector2(district) * Region.TILE_SIZE
		var kind := key.get_slice("/", 0)
		var suffix := key.right(1).unicode_at(0) - "a".unicode_at(0)
		var model := suffix
		var category := 0
		var decoration := kind == "suburban" and key.contains("/tree-")
		if decoration:
			model = 47 if key.ends_with("large") else 46
		elif kind == "commercial":
			model += 21
			category = 3 if dimensions.y >= 18.0 else 1
		elif kind == "industrial":
			model = 49 if key.ends_with("-r") else 48
			category = 2
			decoration = dimensions.y < 3.0
		_write(point, heading, dimensions, roof, y, model, category, decoration)
		return true

	func _write(point: Vector2, heading: float, dimensions: Vector3, roof: Color, y: float,
			model: int, category: int, decoration: bool) -> void:
		file.store_32(roundi(point.x * 100.0))
		file.store_32(roundi(point.y * 100.0))
		file.store_16(roundi(dimensions.x * 100.0))
		file.store_16(roundi(dimensions.z * 100.0))
		file.store_16(roundi(dimensions.y * 100.0))
		file.store_16(roundi(rad_to_deg(wrapf(heading, -PI, PI)) * 100.0))
		file.store_8(model)
		file.store_8(category | (4 if decoration else 0))
		file.store_16(roundi(y * 100.0))
		file.store_32(roof.to_rgba32())
		if decoration:
			prop_count += 1
		else:
			building_count += 1

	func emit_batches(_parent: Node3D) -> void:
		pass


class SurfaceRecorder extends "res://tests/previews/tokyo_city_layout/city_layout.gd":
	var file: FileAccess
	var district := Vector2i.ZERO
	var canopies: Array = []

	func _rect(center: Vector2, size: Vector2, heading: float, y: float, color: Color) -> void:
		if is_equal_approx(y, 2.9):
			canopies.append([center + Vector2(district) * Region.TILE_SIZE,
					heading, Vector3(size.x, 0.24, size.y), color, y])
		super._rect(center, size, heading, y, color)

	func _triangle(a: Vector2, b: Vector2, c: Vector2, y: float, color: Color) -> void:
		var shift := Vector2(district) * Region.TILE_SIZE
		file.store_32(roundi(y * 10000.0))
		file.store_32(color.to_rgba32())
		for point in [a, b, c]:
			file.store_float(point.x + shift.x)
			file.store_float(point.y + shift.y)

	func _emit_surfaces(_parent: Node3D) -> void:
		pass


func _initialize() -> void:
	_bake.call_deferred()


func _bake() -> void:
	var output := ""
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--output="):
			output = arg.trim_prefix("--output=")
	if output.is_empty() or DirAccess.make_dir_recursive_absolute(output) != OK:
		printerr("Specify --output=/absolute/staging/folder")
		quit(1)
		return
	var buildings := FileAccess.open(output.path_join("records.raw"), FileAccess.WRITE)
	var surfaces := FileAccess.open(output.path_join("surfaces.raw"), FileAccess.WRITE)
	if buildings == null or surfaces == null:
		printerr("Could not create bake files")
		quit(1)
		return
	var models := BuildingRecorder.new()
	models.file = buildings
	models.load_kits()
	var count := 0
	var decorations: Array = []
	var scratch := Node3D.new()
	for z in range(-1, 2):
		for x in range(-1, 2):
			var tile := Vector2i(x, z)
			var layout := SurfaceRecorder.new()
			layout.file = surfaces
			layout.district = tile
			models.district = tile
			count += layout.build(scratch, tile, models)
			for canopy in layout.canopies:
				decorations.append(canopy + [50])
			decorations.append_array(_bridge_decks(layout, tile))
	for item in decorations:
		models._write(item[0], item[1], item[2], item[3], item[4], item[5], 2, true)
	scratch.free()
	buildings.close()
	surfaces.close()
	print("[city-bake] buildings=%d props=%d period=%s" % [models.building_count, models.prop_count, Region.PERIOD])
	quit(0 if count == models.building_count and count == 111203 else 1)


func _bridge_decks(layout: SurfaceRecorder, tile: Vector2i) -> Array:
	var corridors: Array = layout.paths(tile)
	var canal: PackedVector2Array
	for corridor in corridors:
		if corridor[0] == Region.Corridor.CANAL:
			canal = layout._world_line(corridor[1])
			break
	var result: Array = []
	for corridor in corridors:
		if corridor[0] == Region.Corridor.CANAL:
			continue
		var route := layout._world_line(corridor[1])
		for i in route.size() - 1:
			for j in canal.size() - 1:
				var intersection = Geometry2D.segment_intersects_segment(route[i], route[i + 1], canal[j], canal[j + 1])
				if intersection == null:
					continue
				var along := (route[i + 1] - route[i]).normalized()
				var stream := (canal[j + 1] - canal[j]).normalized()
				var span := 8.2 / maxf(0.27, absf(along.cross(stream)))
				var width: float = [9.0, 4.3, 7.6, 9.4][corridor[0]]
				var steel := Color("#76716b") if corridor[0] >= Region.Corridor.RAIL else Color("#59646a")
				result.append([intersection + Vector2(tile) * Region.TILE_SIZE, atan2(along.x, along.y),
						Vector3(width, 0.34, span), steel, 0.04, 51])
	return result
