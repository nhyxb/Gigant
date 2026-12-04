extends RefCounted

const REFERENCE_SIZE := Vector2(3048, 1628)
const TILE_SIZE := REFERENCE_SIZE * 0.5
const PERIOD := TILE_SIZE * 3.0
const DISTRICTS := Vector2i(6, 4)

enum Corridor { TRUNK, STREET, RAIL, RAIL_WIDE, CANAL }

const CENTER_WEST := [1142.0, 172.0, 605.0, 921.0]
const CENTER_EAST := [869.0, 289.0, 437.0, 1485.0]
const CENTER_NORTH := [513.0, 330.0, 1467.0, 1568.0, 2310.0, 1813.0, 2629.0, 2749.0]
const CENTER_SOUTH := [1206.0, 746.0, 1628.0, 1871.0, 2552.0, 2063.0, 3030.0, 2865.0]


static func canonical_tile(tile: Vector2i) -> Vector2i:
	return Vector2i(posmod(tile.x + 1, 3) - 1, posmod(tile.y + 1, 3) - 1)


static func noise(index: Vector2i, salt: int) -> float:
	return float(posmod(hash(Vector3i(index.x, index.y, salt)), 65521)) / 65520.0


# The key for a border belongs to both incident tiles, including the two
# opposite borders of the finished nine-tile region.
static func ports(border: Vector2i, vertical: bool) -> Array:
	var key := canonical_tile(border)
	if vertical:
		if key == Vector2i.ZERO:
			return CENTER_WEST
		if key == Vector2i.RIGHT:
			return CENTER_EAST
		return [
			lerpf(640, 1080, noise(key, 31)),
			lerpf(130, 390, noise(key, 32)),
			lerpf(465, 618, noise(key, 33)),
			lerpf(1190, 1480, noise(key, 34)),
		]
	if key == Vector2i.ZERO:
		return CENTER_NORTH
	if key == Vector2i.DOWN:
		return CENTER_SOUTH
	return [
		lerpf(550, 1170, noise(key, 41)),
		lerpf(145, 390, noise(key, 42)),
		lerpf(1370, 1535, noise(key, 43)),
		lerpf(1560, 1730, noise(key, 44)),
		lerpf(2250, 2425, noise(key, 45)),
		lerpf(1765, 2130, noise(key, 46)),
		lerpf(2570, 2720, noise(key, 47)),
		lerpf(2770, 2980, noise(key, 48)),
	]


static func outer_paths(tile: Vector2i) -> Array:
	var west := ports(tile, true)
	var east := ports(tile + Vector2i.RIGHT, true)
	var north := ports(tile, false)
	var south := ports(tile + Vector2i.DOWN, false)
	var paths: Array = []
	for i in west.size():
		var width := 180.0 if i == 0 else 94.0
		var trace := _connecting_trace(west[i], east[i], REFERENCE_SIZE.x, noise(tile, 61 + i) * 2.0 - 1.0, width)
		paths.append([Corridor.TRUNK if i == 0 else Corridor.STREET, trace])
	for i in north.size():
		var width := 185.0 if i == 7 else 140.0
		var trace := _connecting_trace(north[i], south[i], REFERENCE_SIZE.y, noise(tile, 71 + i) * 2.0 - 1.0, width)
		for j in trace.size():
			trace[j] = Vector2(trace[j].y, trace[j].x)
		var kind: int = [Corridor.TRUNK, Corridor.STREET, Corridor.STREET, Corridor.STREET, Corridor.STREET, Corridor.RAIL, Corridor.RAIL_WIDE, Corridor.CANAL][i]
		paths.append([kind, trace])
	return paths


# Every cross-border corridor is perpendicular at its cut, so the two ribbon
# cross-sections share position, tangent and width when brought together.
static func dock(trace: Array, at_start: bool, edge: Vector2, inward: Vector2) -> void:
	if at_start:
		trace[0] = edge
		trace.insert(1, edge + inward * 42.0)
	else:
		trace[-1] = edge
		trace.insert(trace.size() - 1, edge + inward * 42.0)


static func _connecting_trace(start: float, finish: float, length: float, bend: float, width: float) -> Array:
	var trace: Array = [
		Vector2(0, start),
		Vector2(42, start),
		Vector2(length * 0.19, lerpf(start, finish, 0.15) + bend * width * 0.65),
		Vector2(length * 0.38, lerpf(start, finish, 0.37) + bend * width),
		Vector2(length * 0.55, lerpf(start, finish, 0.56) + bend * width * 0.46),
		Vector2(length * 0.74, lerpf(start, finish, 0.77) - bend * width * 0.57),
		Vector2(length * 0.89, lerpf(start, finish, 0.94) - bend * width * 0.31),
		Vector2(length - 42, finish),
		Vector2(length, finish),
	]
	return trace


static func lattice_node(tile: Vector2i, grid: Vector2i) -> Vector2:
	var key := _lattice_key(tile * DISTRICTS + grid)
	var pos := Vector2(grid) / Vector2(DISTRICTS) * REFERENCE_SIZE
	# Displaced shared corners let whole blocks cross the nominal tile line.
	# They also stop district edges reading as a rectangular grid at map scale.
	pos.x += lerpf(-83, 83, noise(key, 1))
	pos.y += lerpf(-68, 68, noise(key, 2))
	if grid.x > 0 and grid.x < DISTRICTS.x and grid.y > 0 and grid.y < DISTRICTS.y:
		pos.x += lerpf(-61, 61, noise(key, 3))
		pos.y += lerpf(-44, 44, noise(key, 4))
	return pos


static func block_count(axis: int, index: int) -> int:
	var period := (DISTRICTS.x if axis == 0 else DISTRICTS.y) * 3
	return (8 if axis == 0 else 6) + roundi(noise(Vector2i(posmod(index, period), axis), 14) * 2.0 - 1.0)


static func edge_fraction(grid: Vector2i, index: int, count: int, axis: int) -> float:
	var key := _lattice_key(grid)
	var shift := lerpf(-0.23, 0.23, noise(key, 101 + index + axis * 50))
	return (float(index) + shift) / count


static func _lattice_key(grid: Vector2i) -> Vector2i:
	return Vector2i(posmod(grid.x, DISTRICTS.x * 3), posmod(grid.y, DISTRICTS.y * 3))
