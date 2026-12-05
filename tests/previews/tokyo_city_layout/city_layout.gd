extends RefCounted

const Models = preload("res://tests/previews/tokyo_city_layout/kenney_models.gd")
const Region = preload("res://tests/previews/tokyo_city_layout/city_region.gd")
const IMAGE_CENTER := Region.REFERENCE_SIZE * 0.5
const SCALE := 0.5

# Each line is traced in image coordinates, with north at the top of the view.
const TRUNK_ROADS := [
	[Vector2(-55, 1190), Vector2(180, 987), Vector2(358, 881), Vector2(650, 677), Vector2(760, 613), Vector2(964, 571), Vector2(1100, 572), Vector2(1400, 620), Vector2(1810, 681), Vector2(2190, 761), Vector2(2500, 860), Vector2(2725, 929), Vector2(2855, 910), Vector2(3100, 858)],
	[Vector2(509, -55), Vector2(528, 219), Vector2(532, 360), Vector2(576, 516), Vector2(653, 671), Vector2(759, 810), Vector2(932, 981), Vector2(1039, 1101), Vector2(1070, 1233), Vector2(1138, 1425), Vector2(1223, 1680)],
]
const CROSS_STREETS := [
	[Vector2(-50, 616), Vector2(261, 547), Vector2(566, 502), Vector2(860, 467), Vector2(1096, 431), Vector2(1336, 376), Vector2(1515, 311), Vector2(1730, 296), Vector2(1963, 335)],
	[Vector2(663, 1680), Vector2(829, 1563), Vector2(1087, 1505), Vector2(1315, 1468), Vector2(1634, 1487), Vector2(1805, 1542), Vector2(2027, 1535), Vector2(2295, 1496), Vector2(2555, 1456), Vector2(2885, 1476), Vector2(3100, 1510)],
	[Vector2(1847, 1668), Vector2(1992, 1417), Vector2(2103, 1140), Vector2(2244, 892), Vector2(2273, 652), Vector2(2388, 491), Vector2(2608, 441), Vector2(2812, 407), Vector2(2958, 320), Vector2(3095, 260)],
	[Vector2(2547, 1668), Vector2(2578, 1414), Vector2(2605, 1192), Vector2(2626, 968), Vector2(2630, 794), Vector2(2689, 633), Vector2(2818, 532), Vector2(2977, 450), Vector2(3090, 411)],
	[Vector2(-44, 924), Vector2(196, 908), Vector2(412, 955), Vector2(578, 1088), Vector2(769, 1326), Vector2(906, 1468)],
	[Vector2(946, 571), Vector2(927, 477), Vector2(1004, 348), Vector2(1156, 288), Vector2(1279, 269), Vector2(1406, 174), Vector2(1501, -42)],
	[Vector2(1585, -41), Vector2(1525, 107), Vector2(1504, 235), Vector2(1432, 425), Vector2(1422, 560), Vector2(1495, 712), Vector2(1510, 886), Vector2(1468, 1116), Vector2(1499, 1329), Vector2(1591, 1501), Vector2(1643, 1667)],
]
const RAILWAYS := [
	[Vector2(1801, -48), Vector2(1847, 132), Vector2(1896, 222), Vector2(1926, 352), Vector2(1944, 457), Vector2(1980, 632), Vector2(2019, 777), Vector2(2001, 924), Vector2(1956, 1062), Vector2(1957, 1252), Vector2(1994, 1451), Vector2(2080, 1670)],
	[Vector2(2623, -48), Vector2(2648, 167), Vector2(2641, 220), Vector2(2681, 294), Vector2(2735, 395), Vector2(2785, 597), Vector2(2790, 726), Vector2(2840, 947), Vector2(2892, 1148), Vector2(2956, 1358), Vector2(3020, 1570), Vector2(3083, 1671)],
]
const CANAL := [
	Vector2(2744, -40), Vector2(2768, 158), Vector2(2802, 219), Vector2(2881, 239), Vector2(2911, 299), Vector2(2867, 374),
	Vector2(2895, 458), Vector2(2997, 511), Vector2(3044, 605), Vector2(2978, 709), Vector2(2976, 778), Vector2(3023, 861),
	Vector2(2975, 971), Vector2(2891, 1011), Vector2(2813, 1117), Vector2(2761, 1270), Vector2(2715, 1375),
	Vector2(2670, 1445), Vector2(2718, 1508), Vector2(2847, 1572), Vector2(2880, 1674),
]

# Shared district corners give local streets different orientations and continuous joins.
const DISTRICT_CORNERS := [
	[Vector2(-36,-39), Vector2(453,-39), Vector2(936,-39), Vector2(1415,-39), Vector2(1958,-39), Vector2(2528,-39), Vector2(3085,-39)],
	[Vector2(-36,340), Vector2(563,257), Vector2(1009,402), Vector2(1465,318), Vector2(1968,411), Vector2(2407,326), Vector2(3085,363)],
	[Vector2(-36,768), Vector2(532,711), Vector2(978,809), Vector2(1540,708), Vector2(1942,854), Vector2(2523,720), Vector2(3085,786)],
	[Vector2(-36,1215), Vector2(484,1110), Vector2(1043,1268), Vector2(1445,1147), Vector2(2046,1174), Vector2(2435,1271), Vector2(3085,1186)],
	[Vector2(-36,1666), Vector2(563,1666), Vector2(935,1666), Vector2(1545,1666), Vector2(1941,1666), Vector2(2533,1666), Vector2(3085,1666)],
]
const WEST_PARK := [
	Vector2(-32,360), Vector2(84,337), Vector2(171,313), Vector2(182,243), Vector2(240,201), Vector2(299,218),
	Vector2(344,254), Vector2(386,244), Vector2(403,292), Vector2(355,356), Vector2(320,401), Vector2(366,445),
	Vector2(319,499), Vector2(260,492), Vector2(213,562), Vector2(77,602), Vector2(-33,595),
]
const EAST_PARK := [
	Vector2(1937,407), Vector2(2036,423), Vector2(2070,461), Vector2(2136,474), Vector2(2171,510),
	Vector2(2143,552), Vector2(2098,568), Vector2(2012,561), Vector2(1963,522),
]
const PARKS := [
	[Vector2(519,156), Vector2(94,59), 0.44], [Vector2(802,83), Vector2(133,66), -0.36],
	[Vector2(1556,88), Vector2(219,99), 0.33], [Vector2(1421,385), Vector2(146,75), 0.61],
	[Vector2(901,354), Vector2(58,67), -0.32], [Vector2(640,510), Vector2(61,37), -0.35],
	[Vector2(1717,1262), Vector2(83,65), -0.33], [Vector2(904,1600), Vector2(265,128), -0.17],
	[Vector2(477,1427), Vector2(82,49), -0.51], [Vector2(2194,1035), Vector2(73,47), -0.38],
	[Vector2(2313,1330), Vector2(104,56), 0.45], [Vector2(2499,601), Vector2(46,52), 0.19],
]
const CAMPUSES := [
	[Vector2(128,678), Vector2(217,121), -0.44],
	[Vector2(403,337), Vector2(163,96), 0.40],
	[Vector2(428,1267), Vector2(222,163), 0.75],
	[Vector2(981,1373), Vector2(216,118), -0.29],
	[Vector2(1335,307), Vector2(142,92), 0.53],
	[Vector2(1574,420), Vector2(156,97), 0.34],
	[Vector2(2049,307), Vector2(145,101), 0.32],
	[Vector2(2410,311), Vector2(128,74), 0.10],
	[Vector2(2717,233), Vector2(161,105), 0.44],
	[Vector2(2687,733), Vector2(141,111), -0.22],
	[Vector2(1268,922), Vector2(89,102), 0.20],
	[Vector2(1827,1089), Vector2(141,66), -0.19],
	[Vector2(2752,1532), Vector2(140,74), 0.26],
]
const ROOFS := [
	Color("#b76446"), Color("#c47855"), Color("#a65e46"), Color("#b7674c"), Color("#bd7b56"),
	Color("#63869c"), Color("#547b96"), Color("#7a95a1"), Color("#627786"), Color("#a4a39b"),
	Color("#c7ad83"), Color("#c4a173"), Color("#b3a18a"), Color("#cfc3a6"), Color("#719285"),
]
const SOIL := Color("#ada58d")
const LAWN := Color("#89a46c")

var _rng := RandomNumberGenerator.new()
var _models: Models
var _tile := Vector2i.ZERO
var _station_points := PackedVector2Array()
var _landmarks: Array[PackedVector2Array] = []
var _corridor_cells: Dictionary[Vector2i, Array] = {}
const CLEARANCE_CELL := 48.0
var _surfaces: Dictionary[float, SurfaceTool] = {}
var _count := 0


static func world_point(reference: Vector2) -> Vector2:
	return (reference - IMAGE_CENTER) * SCALE


func build(parent: Node3D, tile: Vector2i, models: Models) -> int:
	_tile = tile
	_models = models
	_rng.seed = 541327 if tile == Vector2i.ZERO else hash(Vector3i(tile.x, tile.y, 541327))
	_rect(Vector2.ZERO, Region.TILE_SIZE, 0.0, 0.0, SOIL)
	_draw_corridors()
	_reserve_neighbor_land()
	if tile == Vector2i.ZERO:
		_draw_sites()
	else:
		_draw_outer_sites()
	for row in Region.DISTRICTS.y:
		for col in Region.DISTRICTS.x:
			_district(row, col)
	_emit_surfaces(parent)
	_models.emit_batches(parent)
	return _count


static func paths(tile: Vector2i) -> Array:
	if tile != Vector2i.ZERO:
		return Region.outer_paths(tile)
	# The traced streets, park approaches and railway curves retain their
	# existing interior coordinates. Only the approaches at the edges move.
	var west := Region.CENTER_WEST
	var east := Region.CENTER_EAST
	var north := Region.CENTER_NORTH
	var south := Region.CENTER_SOUTH
	var w := Region.REFERENCE_SIZE.x
	var h := Region.REFERENCE_SIZE.y
	var trunks := TRUNK_ROADS.duplicate(true)
	var streets := CROSS_STREETS.duplicate(true)
	var rails := RAILWAYS.duplicate(true)
	var canal := CANAL.duplicate()
	Region.dock(trunks[0], true, Vector2(0, west[0]), Vector2.RIGHT)
	Region.dock(trunks[0], false, Vector2(w, east[0]), Vector2.LEFT)
	Region.dock(trunks[1], true, Vector2(north[0], 0), Vector2.DOWN)
	Region.dock(trunks[1], false, Vector2(south[0], h), Vector2.UP)
	Region.dock(streets[0], true, Vector2(0, west[2]), Vector2.RIGHT)
	Region.dock(streets[1], true, Vector2(south[1], h), Vector2.UP)
	Region.dock(streets[1], false, Vector2(w, east[3]), Vector2.LEFT)
	Region.dock(streets[2], true, Vector2(south[3], h), Vector2.UP)
	Region.dock(streets[2], false, Vector2(w, east[1]), Vector2.LEFT)
	Region.dock(streets[3], true, Vector2(south[4], h), Vector2.UP)
	Region.dock(streets[3], false, Vector2(w, east[2]), Vector2.LEFT)
	Region.dock(streets[4], true, Vector2(0, west[3]), Vector2.RIGHT)
	Region.dock(streets[5], false, Vector2(north[2], 0), Vector2.DOWN)
	Region.dock(streets[6], true, Vector2(north[3], 0), Vector2.DOWN)
	Region.dock(streets[6], false, Vector2(south[2], h), Vector2.UP)
	streets.append([Vector2(0, west[1]), Vector2(42, west[1]), Vector2(172, 160), Vector2(340, 134), Vector2(526, 206)])
	streets.append([Vector2(north[1], 0), Vector2(north[1], 42), Vector2(341, 122), Vector2(402, 177), Vector2(526, 203)])
	streets.append([Vector2(north[4], 0), Vector2(north[4], 42), Vector2(2321, 158), Vector2(2394, 301), Vector2(2388, 491)])
	Region.dock(rails[0], true, Vector2(north[5], 0), Vector2.DOWN)
	Region.dock(rails[0], false, Vector2(south[5], h), Vector2.UP)
	# Keep the southeast station on its original approach, which now exits
	# through the south edge with the other north-south corridors.
	rails[1].remove_at(rails[1].size() - 2)
	Region.dock(rails[1], true, Vector2(north[6], 0), Vector2.DOWN)
	Region.dock(rails[1], false, Vector2(south[6], h), Vector2.UP)
	canal.remove_at(canal.size() - 2)
	Region.dock(canal, true, Vector2(north[7], 0), Vector2.DOWN)
	Region.dock(canal, false, Vector2(south[7], h), Vector2.UP)
	var result: Array = []
	for line in trunks:
		result.append([Region.Corridor.TRUNK, line])
	for line in streets:
		result.append([Region.Corridor.STREET, line])
	result.append([Region.Corridor.RAIL, rails[0]])
	result.append([Region.Corridor.RAIL_WIDE, rails[1]])
	result.append([Region.Corridor.CANAL, canal])
	return result


func _draw_corridors() -> void:
	for path in paths(_tile):
		var kind: int = path[0]
		var line := _world_line(path[1])
		_reserve(line, _clearance(kind))
		match kind:
			Region.Corridor.TRUNK:
				_ribbon(line, 11.4, 0.102, Color("#adab98"))
				_ribbon(line, 9.0, 0.113, Color("#555f62"))
				_dashes(line, 10.0, 4.4, 0.19, 0.118, Color("#d9d2b7"))
			Region.Corridor.STREET:
				_ribbon(line, 4.3, 0.097, Color("#677170"))
			Region.Corridor.CANAL:
				_ribbon(line, 7.5, 0.075, Color("#91a786"))
				_ribbon(line, 4.5, 0.080, Color("#6c9d9c"))
			Region.Corridor.RAIL, Region.Corridor.RAIL_WIDE:
				_ribbon(line, 9.4 if kind == Region.Corridor.RAIL_WIDE else 7.6, 0.126, Color("#82766a"))
				for offset: float in [-1.9, 1.9]:
					_ribbon(line, 1.85, 0.129, Color("#a39883"), offset)
					_ribbon(line, 0.22, 0.134, Color("#585454"), offset - 0.63)
					_ribbon(line, 0.22, 0.134, Color("#585454"), offset + 0.63)
				if _tile != Vector2i.ZERO and kind == Region.Corridor.RAIL_WIDE:
					var j := 3 + posmod(_tile.x + _tile.y, 3)
					var direction := (line[j + 1] - line[j]).normalized()
					var point := line[j].lerp(line[j + 1], 0.46)
					_station(point / SCALE + IMAGE_CENTER, atan2(direction.x, direction.y), 58.0)
	if _tile == Vector2i.ZERO:
		_crosswalk(Vector2(637, 686), Vector2(1.0, -0.67))
		_crosswalk(Vector2(683, 658), Vector2(1.0, -0.57))
		_crosswalk(Vector2(672, 697), Vector2(0.70, 1.0))
		_station(Vector2(1963, 534), 0.20, 67.0)
		_station(Vector2(2963, 1388), 0.28, 93.0)


static func _clearance(kind: int) -> float:
	return [5.6, 3.1, 5.2, 6.0, 4.2][kind]


func _reserve_neighbor_land() -> void:
	for y in range(-1, 2):
		for x in range(-1, 2):
			var offset := Vector2i(x, y)
			if offset == Vector2i.ZERO:
				continue
			var neighbor := Region.canonical_tile(_tile + offset)
			var shift := Vector2(offset) * Region.TILE_SIZE
			for path in paths(neighbor):
				var line := _world_line(path[1])
				for i in line.size():
					line[i] += shift
				_reserve(line, _clearance(path[0]))
			if neighbor == Vector2i.ZERO:
				var park := _world_line(WEST_PARK)
				for i in park.size():
					park[i] += shift
				_landmarks.append(park)
				for site in PARKS:
					_landmarks.append(_corners(world_point(site[0]) + shift, site[1] * SCALE, site[2]))


func _crosswalk(reference: Vector2, direction: Vector2) -> void:
	var center := world_point(reference)
	var across := direction.normalized().orthogonal()
	for i in range(-5, 6):
		_rect(center + across * float(i) * 0.65, Vector2(2.35, 0.28), -direction.angle(), 0.122, Color("#d8d5bd"))


func _station(reference: Vector2, angle: float, length: float) -> void:
	var center := world_point(reference)
	_station_points.append(center)
	var side := Vector2(cos(angle), -sin(angle))
	for sign_value: float in [-1.0, 1.0]:
		var platform := center + side * 6.7 * sign_value
		_rect(platform, Vector2(5.4, length), angle, 0.151, Color("#b6b09c"))
		_rect(platform, Vector2(4.4, length * 0.83), angle, 2.9, Color("#63858f") if sign_value < 0.0 else Color("#aa6e52"))
		_rect(platform, Vector2(1.4, length * 0.83), angle, 2.94, Color("#c0b5a0"))
		var along := Vector2(sin(angle), cos(angle))
		for t: float in [-0.35, -0.17, 0.0, 0.17, 0.35]:
			_models.place("industrial/building-l", platform + along * (length * t), angle, Vector3(1.8, 2.9, 1.8), Color("#a59c83"))
	# Keep the platform buildings and residential lots separate.
	var axis := Vector2(sin(angle), cos(angle)) * length * 0.50
	_reserve(PackedVector2Array([center - axis, center + axis]), 9.3)


func _draw_sites() -> void:
	var west := _world_line(WEST_PARK)
	var east := _world_line(EAST_PARK)
	for park: PackedVector2Array in [west, east]:
		_landmarks.append(park)
		_polygon(park, 0.16, LAWN)
		var perimeter := park.duplicate()
		perimeter.append(park[0])
		_ribbon(perimeter, 2.4, 0.161, Color("#bfbca0"))
	var running_track := world_point(Vector2(128, 518))
	_ellipse(running_track, Vector2(32, 24), -0.22, 0.166, Color("#ac644d"))
	_ellipse(running_track, Vector2(24, 17), -0.22, 0.168, Color("#86a066"))
	for lane in [0.22, 0.46, 0.70]:
		var oval := _oval_points(running_track, Vector2(24, 17).lerp(Vector2(32, 24), lane), -0.22)
		oval.append(oval[0])
		_ribbon(oval, 0.16, 0.171, Color("#d3a791"))
	_ellipse(world_point(Vector2(129, 385)), Vector2(14, 13), 0.0, 0.166, Color("#7299a3"))
	_ellipse(world_point(Vector2(239, 263)), Vector2(26, 22), 0.14, 0.166, Color("#dcc18e"))
	_field(Vector2(241, 371), Vector2(35, 23), -0.09, Color("#71a797"))
	_field(Vector2(237, 434), Vector2(34, 22), -0.09, Color("#71a797"))
	_field(Vector2(2110, 519), Vector2(33, 25), -0.20, Color("#d5bc87"))
	for path in [
		[Vector2(-33,423), Vector2(83,424), Vector2(176,458), Vector2(261,470), Vector2(321,438)],
		[Vector2(68,579), Vector2(65,503), Vector2(71,403), Vector2(129,335), Vector2(232,307), Vector2(332,329)],
		[Vector2(163,562), Vector2(194,489), Vector2(194,388), Vector2(266,333), Vector2(317,279)],
		[Vector2(1981,423), Vector2(1993,489), Vector2(2045,523), Vector2(2064,558)],
	]:
		_ribbon(_world_line(path), 1.3, 0.165, Color("#c5c5a8"))
	_grove(west, 235, [Vector3(running_track.x, running_track.y, 35), _clear_area(129,385,18), _clear_area(239,263,29), _clear_area(241,371,23), _clear_area(237,434,24)])
	_grove(east, 67, [_clear_area(2110,519,24)])
	for site in PARKS:
		var shape := _reserve_site(site, LAWN)
		_grove(shape, maxi(5, int((site[1] as Vector2).length() / 7.0)), [])
	for index in CAMPUSES.size():
		_campus(CAMPUSES[index], index)


func _draw_outer_sites() -> void:
	# Place each landmark in its own part of the tile and leave the through
	# routes open. Different sectors get parks, campuses and sports grounds.
	for index in 24:
		var large := posmod(index + _tile.x * 5 + _tile.y * 3, 7) < 2
		var cell := Vector2(index % 6, floori(float(index) / 6.0))
		var row_size := Region.REFERENCE_SIZE / Vector2(6, 4)
		var center := (cell + Vector2(0.5, 0.5)) * row_size
		var size := Vector2(_rng.randf_range(170, 300), _rng.randf_range(100, 183)) if large else Vector2(_rng.randf_range(55, 148), _rng.randf_range(45, 99))
		for attempt in 20 if large else 12:
			var spot := center + Vector2(_rng.randf_range(-170, 170), _rng.randf_range(-135, 135))
			var p := world_point(spot)
			var radius := size.length() * SCALE * 0.5 + 4.0
			if absf(p.x) + radius > Region.TILE_SIZE.x * 0.5 - 35.0 or absf(p.y) + radius > Region.TILE_SIZE.y * 0.5 - 35.0:
				continue
			if _crosses_corridor(p, radius) or _crosses_landmark(p, radius):
				continue
			var angle := _rng.randf_range(-0.63, 0.63)
			if (index + _tile.x * 3 + _tile.y) % 5 in [0, 1]:
				_campus([spot, size, angle], index)
			else:
				var lawn := _reserve_site([spot, size, angle], LAWN)
				var clearings: Array = []
				if large:
					var pitch := size * SCALE * Vector2(0.62, 0.52)
					_field(spot, pitch, -angle, Color("#80a393"))
					clearings.append(Vector3(p.x, p.y, pitch.length() * 0.55))
					_ribbon(PackedVector2Array([lawn[0].lerp(lawn[3], 0.82), lawn[1].lerp(lawn[2], 0.82)]), 1.1, 0.165, Color("#c5c5a8"))
				_grove(lawn, maxi(6, int(size.length() / 5.0)), clearings)
			break


func _campus(site: Array, index: int) -> void:
	_reserve_site(site, Color("#c7bea4"))
	var center := world_point(site[0])
	var size: Vector2 = site[1] * SCALE
	var orientation := float(site[2])
	var lawn_at := center + Vector2(-0.30 * size.x, 0.0).rotated(orientation)
	_rect(lawn_at, size * Vector2(0.30, 0.72), -orientation, 0.168, Color("#95a17b"))
	var key := "industrial/building-r" if index % 3 == 0 else "commercial/building-e"
	if _models.place(key, center + Vector2(6.0, 8.0).rotated(orientation), -orientation, Vector3(size.x * 0.50, 8.0 + float(index % 4), size.y * 0.39), ROOFS[5 + index % 4], 0.165):
		_count += 1
	if index % 2 == 0 and _models.place("industrial/building-l", center + Vector2(size.x * 0.16, -size.y * 0.29).rotated(orientation), -orientation, Vector3(size.x * 0.49, 6.0, size.y * 0.20), ROOFS[10 + index % 4], 0.165):
		_count += 1

func _reserve_site(site: Array, color: Color) -> PackedVector2Array:
	var center := world_point(site[0])
	var size: Vector2 = site[1] * SCALE
	var shape := _corners(center, size, float(site[2]))
	_landmarks.append(shape)
	_polygon(shape, 0.16, color)
	return shape


func _field(reference: Vector2, size: Vector2, heading: float, color: Color) -> void:
	var center := world_point(reference)
	_rect(center, size + Vector2(1.4, 1.4), heading, 0.166, Color("#bfc1a1"))
	_rect(center, size, heading, 0.168, color)
	_rect(center, Vector2(0.24, size.y * 0.89), heading, 0.170, Color("#ded8b9"))


func _clear_area(x: float, y: float, radius: float) -> Vector3:
	var center := world_point(Vector2(x, y))
	return Vector3(center.x, center.y, radius)


func _grove(shape: PackedVector2Array, samples: int, clearings: Array) -> void:
	if _models.trees.is_empty():
		return
	var bounds := Rect2(shape[0], Vector2.ZERO)
	for point in shape:
		bounds = bounds.expand(point)
	for sample in samples:
		var spot := bounds.position + bounds.size * Vector2(_rng.randf(), _rng.randf())
		if not Geometry2D.is_point_in_polygon(spot, shape):
			continue
		var blocked := false
		for clearing: Vector3 in clearings:
			if spot.distance_squared_to(Vector2(clearing.x, clearing.y)) < clearing.z * clearing.z:
				blocked = true
				break
		if blocked:
			continue
		var crown := _rng.randf_range(2.7, 6.6)
		_models.place(_models.trees[sample % _models.trees.size()], spot, _rng.randf() * TAU, Vector3(crown, crown * 1.28, crown), Color.WHITE, 0.162)


func _district(row: int, col: int) -> void:
	var grid := Vector2i(col, row)
	var nw := _district_corner(grid)
	var ne := _district_corner(grid + Vector2i.RIGHT)
	var sw := _district_corner(grid + Vector2i.DOWN)
	var se := _district_corner(grid + Vector2i.ONE)
	var global_grid := _tile * Region.DISTRICTS + grid
	var columns := Region.block_count(0, global_grid.x)
	var rows := Region.block_count(1, global_grid.y)
	var nodes: Array[PackedVector2Array] = []
	for j in rows + 1:
		var strip := PackedVector2Array()
		for i in columns + 1:
			var u := float(i) / columns
			var v := float(j) / rows
			if i > 0 and i < columns:
				if j == 0 or j == rows:
					u = Region.edge_fraction(global_grid + (Vector2i.DOWN if j == rows else Vector2i.ZERO), i, columns, 0)
				else:
					u += _rng.randf_range(-0.23, 0.23) / columns
			if j > 0 and j < rows:
				if i == 0 or i == columns:
					v = Region.edge_fraction(global_grid + (Vector2i.RIGHT if i == columns else Vector2i.ZERO), j, rows, 1)
				else:
					v += _rng.randf_range(-0.25, 0.25) / rows
			strip.append(nw.lerp(ne, u).lerp(sw.lerp(se, u), v))
		nodes.append(strip)

	# Each shared edge is drawn once. Crossing streets enter from both sides
	# at the same points, with the edge road itself following the local blocks.
	for j in rows:
		_ribbon(nodes[j], 3.6 if j == 0 else 2.86, 0.048, Color("#727875"))
	for i in columns:
		var path := PackedVector2Array()
		for j in rows + 1:
			path.append(nodes[j][i])
		_ribbon(path, 3.6 if i == 0 else 2.86, 0.049, Color("#727875"))
	for j in rows:
		for i in columns:
			_block(nodes[j][i], nodes[j][i + 1], nodes[j + 1][i], nodes[j + 1][i + 1])


func _district_corner(grid: Vector2i) -> Vector2:
	if _tile == Vector2i.ZERO and grid.x > 0 and grid.x < Region.DISTRICTS.x and grid.y > 0 and grid.y < Region.DISTRICTS.y:
		return world_point(DISTRICT_CORNERS[grid.y][grid.x])
	return world_point(Region.lattice_node(_tile, grid))


func _block(nw: Vector2, ne: Vector2, sw: Vector2, se: Vector2) -> void:
	var paved := SOIL.lerp(Color("#c8bda1"), _rng.randf_range(0.22, 0.65))
	_polygon(PackedVector2Array([nw, ne, se, sw]), 0.013, paved)
	var orientation := (ne - nw + se - sw).angle()
	var frontage := (nw.distance_to(ne) + sw.distance_to(se)) * 0.5
	var depth := (nw.distance_to(sw) + ne.distance_to(se)) * 0.5
	var lots_x := maxi(1, roundi((frontage - 4.5) / 7.4))
	var lots_y := maxi(1, roundi((depth - 4.5) / 8.0))
	var setback_x := minf(0.25, 2.7 / frontage)
	var setback_y := minf(0.25, 2.8 / depth)
	var lot_w := (frontage - 2.0 * setback_x * frontage) / lots_x
	var lot_d := (depth - 2.0 * setback_y * depth) / lots_y
	for j in lots_y:
		var i := 0
		while i < lots_x:
			var joined := i + 1 < lots_x and j == 0 and _rng.randf() < 0.19
			var u := lerpf(setback_x, 1.0 - setback_x, (float(i) + (1.0 if joined else 0.5)) / lots_x)
			var v := lerpf(setback_y, 1.0 - setback_y, (float(j) + 0.5) / lots_y)
			var center := nw.lerp(ne, u).lerp(sw.lerp(se, u), v)
			var w := lot_w * (_rng.randf_range(1.62, 1.85) if joined else _rng.randf_range(0.77, 0.96))
			var d := lot_d * _rng.randf_range(0.74, 0.97)
			_build_lot(center, orientation, w, d, joined)
			i += 2 if joined else 1


func _build_lot(center: Vector2, orientation: float, width: float, depth: float, joined: bool) -> void:
	var radius := Vector2(width, depth).length() * 0.5 + 0.45
	if _crosses_corridor(center, radius) or _crosses_landmark(center, radius):
		return

	var station_distance := INF
	for point in _station_points:
		station_distance = minf(station_distance, center.distance_to(point))

	var shop_chance := 0.39 if station_distance > 70.0 else 0.67
	var height := _rng.randf_range(4.3, 7.1)
	var pool := _models.houses
	if joined or _rng.randf() < shop_chance:
		pool = _models.shops
		height = _rng.randf_range(6.3, 10.8)
	if joined and station_distance < 62.0 and _rng.randf() < 0.55:
		pool = _models.offices
		height = _rng.randf_range(12.0, 30.0)
	if pool.is_empty():
		return
	var key := pool[_rng.randi_range(0, pool.size() - 1)]
	var heading := -orientation + (PI if _rng.randf() < 0.5 else 0.0)
	var roof: Color = ROOFS[_rng.randi_range(0, ROOFS.size() - 1)]
	if _models.place(key, center, heading, Vector3(width, height, depth), roof, 0.014):
		_count += 1


func _crosses_landmark(center: Vector2, radius: float) -> bool:
	for shape in _landmarks:
		if Geometry2D.is_point_in_polygon(center, shape):
			return true
		for k in shape.size():
			var nearest := Geometry2D.get_closest_point_to_segment(center, shape[k], shape[(k + 1) % shape.size()])
			if nearest.distance_squared_to(center) < radius * radius:
				return true
	return false


func _crosses_corridor(center: Vector2, radius: float) -> bool:
	var first := Vector2i(((center - Vector2.ONE * radius) / CLEARANCE_CELL).floor())
	var last := Vector2i(((center + Vector2.ONE * radius) / CLEARANCE_CELL).floor())
	for y in range(first.y, last.y + 1):
		for x in range(first.x, last.x + 1):
			var segments: Array = _corridor_cells.get(Vector2i(x, y), [])
			for segment in segments:
				var nearest := Geometry2D.get_closest_point_to_segment(center, segment[0], segment[1])
				var limit: float = radius + segment[2]
				if nearest.distance_squared_to(center) < limit * limit:
					return true
	return false


func _reserve(line: PackedVector2Array, distance: float) -> void:
	var area := Rect2(-Region.TILE_SIZE * 0.5, Region.TILE_SIZE).grow(110.0)
	for i in line.size() - 1:
		var a := line[i]
		var b := line[i + 1]
		var bounds := Rect2(a, b - a).abs().grow(distance)
		if not area.intersects(bounds):
			continue
		var first := Vector2i((bounds.position / CLEARANCE_CELL).floor())
		var last := Vector2i((bounds.end / CLEARANCE_CELL).floor())
		var segment := [a, b, distance]
		for y in range(first.y, last.y + 1):
			for x in range(first.x, last.x + 1):
				var key := Vector2i(x, y)
				if not _corridor_cells.has(key):
					_corridor_cells[key] = []
				_corridor_cells[key].append(segment)


func _world_line(trace: Array) -> PackedVector2Array:
	var result := PackedVector2Array()
	for pixel: Vector2 in trace:
		result.append(world_point(pixel))
	return result


func _ribbon(points: PackedVector2Array, width: float, y: float, color: Color, offset := 0.0) -> void:
	var left := PackedVector2Array()
	var right := PackedVector2Array()
	for i in points.size():
		var incoming := (points[i] - points[maxi(i - 1, 0)]).normalized()
		var outgoing := (points[mini(i + 1, points.size() - 1)] - points[i]).normalized()
		var tangent := (incoming + outgoing).normalized()
		var normal := Vector2(-tangent.y, tangent.x)
		var miter := 1.0 / maxf(0.65, tangent.dot(outgoing if i < points.size() - 1 else incoming))
		left.append(points[i] + normal * (offset - width * 0.5) * miter)
		right.append(points[i] + normal * (offset + width * 0.5) * miter)
	for i in points.size() - 1:
		_quad(left[i], right[i], right[i + 1], left[i + 1], y, color)


func _dashes(points: PackedVector2Array, spacing: float, length: float, width: float, y: float, col: Color) -> void:
	var offset := spacing * 0.5
	for i in points.size() - 1:
		var delta := points[i + 1] - points[i]
		var segment_length := delta.length()
		var direction := delta.normalized()
		while offset + length * 0.5 < segment_length:
			var center := points[i] + direction * offset
			_rect(center, Vector2(length, width), -direction.angle(), y, col)
			offset += spacing
		offset = maxf(length * 0.5, offset - segment_length)


func _ellipse(center: Vector2, radii: Vector2, turn: float, y: float, color: Color) -> void:
	_polygon(_oval_points(center, radii, turn), y, color)


func _oval_points(center: Vector2, radii: Vector2, turn: float) -> PackedVector2Array:
	var points := PackedVector2Array()
	for i in 48:
		points.append(center + (Vector2.from_angle(TAU * float(i) / 48.0) * radii).rotated(turn))
	return points


func _corners(center: Vector2, size: Vector2, turn: float) -> PackedVector2Array:
	var result := PackedVector2Array()
	for unit: Vector2 in [Vector2(-0.5,-0.5), Vector2(0.5,-0.5), Vector2(0.5,0.5), Vector2(-0.5,0.5)]:
		result.append(center + (unit * size).rotated(turn))
	return result


func _rect(center: Vector2, size: Vector2, heading: float, y: float, color: Color) -> void:
	var shape := _corners(center, size, -heading)
	_quad(shape[0], shape[1], shape[2], shape[3], y, color)


func _quad(a: Vector2, b: Vector2, c: Vector2, d: Vector2, y: float, color: Color) -> void:
	_triangle(a, b, c, y, color)
	_triangle(a, c, d, y, color)


func _polygon(points: PackedVector2Array, y: float, color: Color) -> void:
	var triangles := Geometry2D.triangulate_polygon(points)
	for i in range(0, triangles.size(), 3):
		_triangle(points[triangles[i]], points[triangles[i + 1]], points[triangles[i + 2]], y, color)


func _triangle(a: Vector2, b: Vector2, c: Vector2, y: float, color: Color) -> void:
	if not _surfaces.has(y):
		var new_surface := SurfaceTool.new()
		new_surface.begin(Mesh.PRIMITIVE_TRIANGLES)
		_surfaces[y] = new_surface
	var surface := _surfaces[y]
	surface.set_color(color)
	surface.set_normal(Vector3.UP)
	surface.add_vertex(Vector3(a.x, y, a.y))
	if (b - a).cross(c - a) >= 0.0:
		surface.add_vertex(Vector3(b.x, y, b.y))
		surface.add_vertex(Vector3(c.x, y, c.y))
	else:
		surface.add_vertex(Vector3(c.x, y, c.y))
		surface.add_vertex(Vector3(b.x, y, b.y))


func _emit_surfaces(parent: Node3D) -> void:
	var material := StandardMaterial3D.new()
	material.vertex_color_use_as_albedo = true
	material.vertex_color_is_srgb = true
	material.roughness = 0.97
	var mesh := ArrayMesh.new()
	for layer in _surfaces:
		_surfaces[layer].commit(mesh)
	var map := MeshInstance3D.new()
	map.name = "StreetsAndLandmarks"
	map.mesh = mesh
	map.material_override = material
	map.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(map)
