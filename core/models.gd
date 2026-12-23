class_name RipperModels
extends RefCounted

class SourceImage:
	var path: String
	var name: String
	var img: Image
	var tex: ImageTexture
	var ripped_polys: Array[PackedVector2Array] = []

class AtlasPiece:
	var id: int
	var label: String
	var img: Image
	var tex: ImageTexture
	var corners: PackedVector2Array # 0=TL, 1=TR, 2=BR, 3=BL
	var flip_h := false
	var flip_v := false
	var inv_h: Array[float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
	var valid_h := true
	var bbox: Rect2i
	var filters: FilterStack = FilterStack.new()

	func duplicate_piece() -> AtlasPiece:
		var p := AtlasPiece.new()
		p.id = id
		p.label = label
		p.img = img
		p.tex = tex
		p.corners = corners.duplicate()
		p.flip_h = flip_h
		p.flip_v = flip_v
		p.inv_h = inv_h.duplicate()
		p.valid_h = valid_h
		p.bbox = bbox
		p.filters = filters.duplicate_stack()
		return p

	func init_rect(x: float, y: float, w: float, h: float) -> void:
		corners = PackedVector2Array([
			Vector2(x, y), Vector2(x + w, y), Vector2(x + w, y + h), Vector2(x, y + h)
		])
		update_cache()

	func update_cache() -> void:
		var min_x := corners[0].x
		var max_x := corners[0].x
		var min_y := corners[0].y
		var max_y := corners[0].y
		for i in range(1, 4):
			min_x = minf(min_x, corners[i].x)
			max_x = maxf(max_x, corners[i].x)
			min_y = minf(min_y, corners[i].y)
			max_y = maxf(max_y, corners[i].y)
		var ix0 := int(floor(min_x))
		var iy0 := int(floor(min_y))
		var ix1 := int(ceil(max_x))
		var iy1 := int(ceil(max_y))
		bbox = Rect2i(ix0, iy0, maxi(1, ix1 - ix0), maxi(1, iy1 - iy0))

		var uv_quad := PackedVector2Array([Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)])
		var res := GeometryMath.solve_homography(corners, uv_quad)
		valid_h = res["ok"]
		if valid_h:
			inv_h = res["H"]

	func center() -> Vector2:
		return (corners[0] + corners[1] + corners[2] + corners[3]) * 0.25

	func translate(delta: Vector2) -> void:
		for i in 4:
			corners[i] += delta
		update_cache()

	func clamp_non_negative() -> void:
		var min_x := corners[0].x
		var min_y := corners[0].y
		for i in range(1, 4):
			min_x = minf(min_x, corners[i].x)
			min_y = minf(min_y, corners[i].y)
		var dx := -min_x if min_x < 0.0 else 0.0
		var dy := -min_y if min_y < 0.0 else 0.0
		if dx != 0.0 or dy != 0.0:
			translate(Vector2(dx, dy))
		else:
			update_cache()

	func rotate_around_center(radians: float) -> void:
		var c := center()
		for i in 4:
			corners[i] = c + (corners[i] - c).rotated(radians)
		clamp_non_negative()

	func auto_rectify() -> void:
		var c := center()
		var rw := maxf(2.0, round((corners[0].distance_to(corners[1]) + corners[3].distance_to(corners[2])) * 0.5))
		var rh := maxf(2.0, round((corners[0].distance_to(corners[3]) + corners[1].distance_to(corners[2])) * 0.5))
		init_rect(maxf(0.0, round(c.x - rw * 0.5)), maxf(0.0, round(c.y - rh * 0.5)), rw, rh)
		clamp_non_negative()

	func reset_transform() -> void:
		var c := center()
		flip_h = false
		flip_v = false
		init_rect(
			maxf(0.0, round(c.x - img.get_width() * 0.5)),
			maxf(0.0, round(c.y - img.get_height() * 0.5)),
			img.get_width(),
			img.get_height()
		)

	func to_dict(image_entry: String) -> Dictionary:
		var corner_arr: Array = []
		for i in mini(4, corners.size()):
			corner_arr.append([corners[i].x, corners[i].y])
		return {
			"id": id,
			"label": label,
			"image": image_entry,
			"corners": corner_arr,
			"flip_h": flip_h,
			"flip_v": flip_v,
			"filters": filters.to_array() if filters != null else []
		}

	static func from_dict(d: Dictionary, p_img: Image) -> AtlasPiece:
		var p := AtlasPiece.new()
		p.id = int(d.get("id", 0))
		p.label = str(d.get("label", "piece_%d" % p.id))
		p.img = p_img
		p.tex = ImageTexture.create_from_image(p_img)
		p.flip_h = bool(d.get("flip_h", false))
		p.flip_v = bool(d.get("flip_v", false))

		var raw_filters = d.get("filters", [])
		if raw_filters is Array:
			p.filters = FilterStack.from_array(raw_filters)
		else:
			p.filters = FilterStack.new()

		var raw_corners = d.get("corners", [])
		var parsed_corners := PackedVector2Array()
		if raw_corners is Array and raw_corners.size() == 4:
			for c in raw_corners:
				if c is Array and c.size() >= 2:
					parsed_corners.append(Vector2(float(c[0]), float(c[1])))
		if parsed_corners.size() == 4:
			p.corners = parsed_corners
			p.update_cache()
		else:
			p.init_rect(0.0, 0.0, p_img.get_width(), p_img.get_height())
		return p
